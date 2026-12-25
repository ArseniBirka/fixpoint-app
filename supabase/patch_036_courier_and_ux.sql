-- Патч 036 (улучшения удобства, 25.12).
-- 1. Клиент выбрал «Заберу сам» после вызова курьера: курьер получает в Telegram отмену выезда.
--    Отмена идёт через тот же сценарий F09: событие в очереди несёт текст, visit_notice отдаёт его n8n один раз.
-- 2. courier_visits / visit_done — карточки выездов и кнопка «Выполнен» на телефоне курьера.
-- 3. my_employee — фильтр «Мои заказы» для мастера; my_reviews — отзывы клиента с ответом сервиса.
-- Функции вызываются только из запросов Budibase (роль postgres), для API Supabase закрыты.
-- Патч можно запускать повторно.

CREATE OR REPLACE FUNCTION public.client_delivery(p_email text, p_order text, p_choice text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o orders; c clients; v_date date; v visits; k employees;
begin
  select * into c from clients where lower(email) = lower(trim(coalesce(p_email, ''))) order by id limit 1;
  select * into o from orders where id = upper(trim(coalesce(p_order, ''))) and client_id = c.id;
  if c.id is null or o.id is null then return 'Заказ не найден.'; end if;
  if o.status <> 'Готов' then return 'Заказ ' || o.id || ' ещё не готов — выбрать способ получения можно, когда ремонт закончится.'; end if;
  if p_choice = 'Сам' then
    if o.delivery_choice is distinct from 'Сам' then
      update orders set delivery_choice = 'Сам' where id = o.id;
      -- курьеру, которому уже ушёл маршрут, отправляем отмену (через очередь F09)
      for v in select * from visits where order_id = o.id and kind = 'Доставить' and status = 'Запланирован' loop
        if v.notified_at is not null and v.courier_id is not null then
          select * into k from employees where id = v.courier_id;
          perform fire_flow('F09', jsonb_build_object('id', v.id, 'courier', k.full_name,
            'chat_id', coalesce(nullif(trim(k.telegram_chat_id), ''), (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id')),
            'cancel_text', '❌ ' || k.full_name || ', выезд ' || v.id || ' на ' || to_char(v.visit_date, 'DD.MM') || ' отменён.' || E'\n'
              || 'Клиент ' || c.full_name || ' заберёт заказ ' || o.id || ' сам.' || E'\n' || '📍 Адрес был: ' || v.address));
        end if;
      end loop;
      delete from visits where order_id = o.id and kind = 'Доставить' and status = 'Запланирован';
      insert into flow_log (flow, status, record_id, details) values ('F04', 'Успех', o.id, 'Клиент выбрал в приложении: заберу сам');
    end if;
    return '🏢 Ждём вас: пр. Руставели 25, пн–сб 10:00–20:00. Назовите номер заказа ' || o.id || '.';
  elsif p_choice = 'Курьер' then
    if nullif(trim(c.address), '') is null then
      return '📍 Укажите адрес доставки в разделе «Профиль» и нажмите кнопку ещё раз.';
    end if;
    update orders set delivery_choice = 'Курьер' where id = o.id;
    if not exists (select 1 from visits where order_id = o.id and kind = 'Доставить' and status <> 'Выполнен') then
      insert into visits (order_id, kind, address, visit_date) values (o.id, 'Доставить', c.address, tg_visit_date());
      insert into flow_log (flow, status, record_id, details) values ('F04', 'Успех', o.id, 'Клиент выбрал в приложении: доставка курьером');
    end if;
    select visit_date into v_date from visits where order_id = o.id and kind = 'Доставить' and status <> 'Выполнен' order by id desc limit 1;
    return '🚚 Курьер привезёт заказ ' || o.id || ' ' || to_char(v_date, 'DD.MM') || ' по адресу: ' || c.address
           || coalesce('. Оплата ' || coalesce(nullif(o.total, 0), o.price, o.ai_price) || ' ₾ при получении.', '. Сумму назовёт курьер.');
  end if;
  return 'Выберите способ получения.';
end $function$;

CREATE OR REPLACE FUNCTION public.visit_notice(p_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r record; v visits; o orders; c clients; d devices; k employees; v_n int; v_pay numeric; v_map text;
begin
  select * into v from visits where id = p_id for update;
  if not found then
    -- выезд удалён, потому что клиент выбрал «Заберу сам»: отдаём n8n текст отмены (один раз)
    select id, record into r from flow_queue
    where flow = 'F09' and record ->> 'id' = p_id and record ? 'cancel_text' and not record ? 'cancel_sent'
    order by id desc limit 1;
    if r.id is not null and nullif(r.record ->> 'chat_id', '') is not null then
      update flow_queue set record = record || '{"cancel_sent": true}' where id = r.id;
      return jsonb_build_object('send', true, 'courier', (r.record ->> 'courier') || ' (отмена выезда)',
                                'chat_id', r.record ->> 'chat_id', 'text', r.record ->> 'cancel_text');
    end if;
    return jsonb_build_object('send', false, 'reason', 'Выезд не найден');
  end if;
  if v.status <> 'Запланирован' then
    return jsonb_build_object('send', false, 'reason', 'Выезд уже не запланирован');
  end if;
  if v.courier_id is null then
    select e.id into v.courier_id
    from employees e left join visits x on x.courier_id = e.id and x.visit_date = v.visit_date and x.status <> 'Выполнен'
    where e.active and e.position = 'Курьер'
    group by e.id order by count(x.id), e.id limit 1;
    if v.courier_id is null then
      insert into flow_log (flow, status, record_id, details) values ('F09', 'Ошибка', p_id, 'Нет активных курьеров');
      return jsonb_build_object('send', false, 'reason', 'Нет активных курьеров');
    end if;
    perform set_config('fixpoint.visit_notice', '1', true);
    update visits set courier_id = v.courier_id where id = p_id;
  end if;
  update visits set notified_at = now() where id = p_id;

  select * into o from orders where id = v.order_id;
  select * into c from clients where id = o.client_id;
  select * into d from devices where id = o.device_id;
  select * into k from employees where id = v.courier_id;
  select count(*) into v_n from visits where courier_id = v.courier_id and visit_date = v.visit_date and status <> 'Выполнен';
  v_pay := case when v.kind = 'Доставить' and o.status <> 'Выдан' then coalesce(o.total, o.price) end;
  v_map := case when v.lat is not null
                then 'https://www.google.com/maps/dir/?api=1&destination=' || v.lat || ',' || v.lng
                else 'https://www.google.com/maps/search/?api=1&query=' || replace(v.address, ' ', '+') end;

  insert into flow_log (flow, status, record_id, details)
  values ('F09', 'Успех', p_id, 'Курьер ' || k.full_name || ', ' || to_char(v.visit_date, 'DD.MM') || ', ' || v.kind
          || ' · ' || v.address || ' (выездов у курьера в этот день: ' || v_n || ')');
  return jsonb_build_object(
    'send', true, 'courier', k.full_name,
    'chat_id', coalesce(nullif(trim(k.telegram_chat_id), ''),
                        (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id')),
    'text', '🚗 ' || k.full_name || ', новый выезд ' || v.id || ' на ' || to_char(v.visit_date, 'DD.MM.YYYY') || E'\n'
      || case v.kind when 'Забрать' then '📥 ЗАБРАТЬ у клиента: ' else '📤 ДОСТАВИТЬ клиенту: ' end
      || d.type || ' ' || trim(coalesce(d.brand, '') || ' ' || d.model) || ' (заказ ' || o.id || ')' || E'\n'
      || '📍 ' || v.address || E'\n'
      || '🗺 Маршрут: ' || v_map || E'\n'
      || '👤 ' || c.full_name || coalesce(' · ' || c.phone, '') || E'\n'
      || case when v_pay is not null then '💰 Взять оплату: ' || v_pay || ' ₾' || E'\n' else '' end
      || case when v.kind = 'Забрать' then '📝 Проблема: ' || o.description || E'\n' else '' end
      || '📋 Всего выездов у вас в этот день: ' || v_n || E'\n'
      || '✅ На месте отметьте «Готово» в разделе «Выезды» — приложение сохранит GPS.');
end $function$;

-- Ближайшие выезды для экрана «Маршрут»: курьер видит свои, остальные (приёмщик, директор) — все.
-- Кто может вызвать запрос, решает Budibase (роль «Курьер» и выше), поэтому не-курьер видит всё.
create or replace function public.courier_visits(p_email text)
returns table (id text, kind text, day_label text, address text, client text, phone text, tel text, device text,
               order_id text, pay text, map_url text, courier text, status text)
language sql stable security definer set search_path = public as $$
  with me as (select e.id, e.position from employees e where lower(e.email) = lower(trim(coalesce(p_email, ''))) and e.active limit 1)
  select v.id, v.kind,
         case when v.visit_date < fp_today() then '⚠️ Просрочен, ' || to_char(v.visit_date, 'DD.MM')
              when v.visit_date = fp_today() then 'Сегодня'
              when v.visit_date = fp_today() + 1 then 'Завтра'
              else to_char(v.visit_date, 'DD.MM') end,
         v.address, c.full_name, coalesce(c.phone, ''), regexp_replace(coalesce(c.phone, ''), '[^0-9+]', '', 'g'),
         trim(coalesce(d.brand, '') || ' ' || coalesce(d.model, '')), o.id,
         case when v.kind = 'Доставить' and o.status <> 'Выдан' then coalesce(nullif(o.total, 0), o.price)::text else '' end,
         case when v.lat is not null then 'https://www.google.com/maps/dir/?api=1&destination=' || v.lat || ',' || v.lng
              else 'https://www.google.com/maps/search/?api=1&query=' || replace(v.address, ' ', '+') end,
         coalesce(e.full_name, 'не назначен'), v.status
  from visits v
  left join me on true
  join orders o on o.id = v.order_id
  join clients c on c.id = o.client_id
  left join devices d on d.id = o.device_id
  left join employees e on e.id = v.courier_id
  where v.status <> 'Выполнен' and (coalesce(me.position, '') <> 'Курьер' or v.courier_id = me.id)
  order by v.visit_date, v.id
$$;

-- Кнопка «✅ Выполнен» на карточке выезда. Доставка готового заказа сразу переводит его в «Выдан».
-- Вызвать могут только курьер, приёмщик и директор (права запроса в Budibase); курьер — только свой выезд.
create or replace function public.visit_done(p_email text, p_visit text)
returns text language plpgsql security definer set search_path = public as $$
declare me employees; v visits;
begin
  select * into me from employees where lower(email) = lower(trim(coalesce(p_email, ''))) and active limit 1;
  select * into v from visits where id = upper(trim(coalesce(p_visit, ''))) for update;
  if not found then return 'Выезд не найден.'; end if;
  if me.position = 'Курьер' and v.courier_id is distinct from me.id then return 'Это выезд другого курьера.'; end if;
  if v.status = 'Выполнен' then return 'Выезд ' || v.id || ' уже отмечен выполненным.'; end if;
  update visits set status = 'Выполнен', done_at = now(),
         courier_id = coalesce(courier_id, case when me.position = 'Курьер' then me.id end)
  where id = v.id;
  if v.kind = 'Доставить' then
    update orders set status = 'Выдан' where id = v.order_id and status = 'Готов';
    return '✅ Выезд ' || v.id || ' выполнен: заказ ' || v.order_id || ' передан клиенту.';
  end if;
  return '✅ Выезд ' || v.id || ' выполнен: устройство по заказу ' || v.order_id || ' забрано — везите его в сервис.';
end $$;

-- Для экрана «Заказы»: мастер по умолчанию видит только свои заказы.
create or replace function public.my_employee(p_email text)
returns table (id text, role text, mine text)
language sql stable security definer set search_path = public as $$
  select e.id, e.position, case when e.position = 'Мастер' then e.id else '' end
  from employees e where lower(e.email) = lower(trim(coalesce(p_email, ''))) and e.active limit 1
$$;

-- Для экрана «Отзыв» в приложении клиента: свои отзывы и ответ сервиса.
create or replace function public.my_reviews(p_email text)
returns table (id text, order_id text, device text, stars text, text text, created text, reply text)
language sql stable security definer set search_path = public as $$
  select r.id, o.id, trim(coalesce(d.brand, '') || ' ' || coalesce(d.model, '')),
         repeat('★', r.rating) || repeat('☆', 5 - r.rating), coalesce(r.text, ''), to_char(r.created_at, 'DD.MM.YYYY'),
         coalesce(nullif(r.ai_reply, ''), 'Ответ появится в течение пары минут.')
  from reviews r join orders o on o.id = r.order_id join clients c on c.id = o.client_id left join devices d on d.id = o.device_id
  where lower(c.email) = lower(trim(coalesce(p_email, '')))
  order by r.created_at desc, r.id desc
$$;

revoke all on function public.courier_visits(text), public.visit_done(text, text), public.my_employee(text), public.my_reviews(text) from public, anon, authenticated;
