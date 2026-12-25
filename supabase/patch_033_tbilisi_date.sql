-- Патч 033: даты по времени Тбилиси (найдено при тестировании 25.12).
-- База работает в UTC, и с 00:00 до 04:00 по Тбилиси current_date давал вчерашнюю дату:
-- курьер «привезёт» вчера, заказ «принят» вчера, у курьера пустой список выездов на сегодня.
-- Все «сегодня» теперь считаются функцией fp_today() по часовому поясу Asia/Tbilisi. Патч можно запускать повторно.

create or replace function fp_today() returns date language sql stable as $$
  select (now() at time zone 'Asia/Tbilisi')::date
$$;
grant execute on function fp_today() to anon, authenticated, service_role;

alter table orders  alter column received_at   set default fp_today();
alter table clients alter column registered_at set default fp_today();
alter table reviews alter column created_at    set default fp_today();
alter table visits  alter column visit_date    set default fp_today();

-- trg_orders_biu(): заменено current_date → fp_today() (1)
CREATE OR REPLACE FUNCTION public.trg_orders_biu()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if tg_op = 'INSERT' and auth.uid() is not null and not is_staff() then
    new.client_id := my_client_id();
    new.status    := 'Принят';
    new.master_id := null;
    new.discount  := 0;
  end if;
  if new.device_id is not null and (tg_op = 'INSERT' or new.device_id is distinct from old.device_id or new.client_id is distinct from old.client_id)
     and not exists (select 1 from devices where id = new.device_id and client_id = new.client_id) then
    raise exception 'Устройство % не принадлежит клиенту %', new.device_id, new.client_id using errcode = '23514';
  end if;
  if new.service_id is not null and (tg_op = 'INSERT' or new.service_id is distinct from old.service_id) then
    new.price := (select price from services where id = new.service_id);
  end if;
  if new.ai_diagnosis is null
     and (tg_op = 'INSERT' or (new.photo_path is not null and new.photo_path is distinct from old.photo_path))
     and exists (select 1 from flow_hooks where flow = 'F02' and enabled) then
    new.ai_status := 'В очереди';
  end if;
  if new.status = 'Готов' and new.ready_date is null then
    new.ready_date := fp_today();
  end if;
  return new;
end $function$;

-- courier_request(text): заменено current_date → fp_today() (1)
CREATE OR REPLACE FUNCTION public.courier_request(p_id text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o orders; c clients; v_kind text; v_id text;
begin
  select * into o from orders where id = p_id;
  if not found then return 'Заказ не найден'; end if;
  if o.status = 'Выдан' then return 'Заказ уже выдан — курьер не нужен'; end if;
  select * into c from clients where id = o.client_id;
  if nullif(trim(c.address), '') is null then return 'У клиента не указан адрес — добавьте его в карточке клиента'; end if;
  v_kind := case when o.status = 'Готов' then 'Доставить' else 'Забрать' end;
  if exists (select 1 from visits where order_id = p_id and kind = v_kind and status <> 'Выполнен') then
    return 'Выезд «' || v_kind || '» по заказу ' || p_id || ' уже запланирован';
  end if;
  insert into visits (order_id, kind, address, visit_date)
  values (p_id, v_kind, c.address, fp_today() + case when extract(hour from now() at time zone 'Asia/Tbilisi') < 15 then 0 else 1 end)
  returning id into v_id;
  return 'Курьер вызван: выезд ' || v_id || ' (' || v_kind || '). Курьер получит маршрут в Telegram в течение минуты';
end $function$;

-- ai_plan(text): заменено current_date → fp_today() (2)
CREATE OR REPLACE FUNCTION public.ai_plan(p_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  o orders; d devices;
  v_price numeric; v_spec text; v_kw text;
  v_master text; v_part text; v_avail int; v_days int;
begin
  select * into o from orders where id = p_id;
  if not found then return; end if;
  select * into d from devices where id = o.device_id;
  select price into v_price from services where id = coalesce(o.ai_service_id, 'S08');

  -- мастер: уже назначенный (F03) или подобранный по специализации и загрузке
  v_master := coalesce(o.master_id, pick_master(p_id));

  -- запчасть по категории неисправности и модели
  v_kw := case o.ai_category
    when 'Экран' then 'Экран' when 'Аккумулятор' then 'Аккумулятор'
    when 'Разъём/зарядка' then 'Разъём' when 'Корпус/стекло' then 'Стекло'
    when 'Перегрев' then 'Термопаста' when 'Память/SSD' then 'SSD' end;
  if v_kw is not null then
    select p.id, p.qty - p.reserved into v_part, v_avail
    from parts p
    where p.name ilike '%' || v_kw || '%'
      and (p.for_model = d.model or (d.type = 'Ноутбук' and p.for_model = 'Ноутбуки'))
    order by p.qty - p.reserved desc
    limit 1;
  end if;

  -- срок: нет запчасти — 3 дня на закупку, срочно — сегодня, иначе завтра
  v_days := case when v_part is not null and v_avail <= 0 then 3
                 when o.ai_urgency = 'Срочная' then 0 else 1 end;

  update orders set
    ai_master_id      = v_master,
    ai_part_id        = v_part,
    ai_part_available = (v_part is null or v_avail > 0),
    ai_price          = v_price,
    ai_ready_date     = fp_today() + v_days
  where id = p_id;

  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Предложение', p_id,
          'Мастер ' || coalesce(v_master, '—') || ', запчасть ' || coalesce(v_part, 'не нужна')
          || case when v_part is not null and v_avail <= 0 then ' (нет на складе)' else '' end
          || ', ' || coalesce(v_price::text, '?') || ' ₾, готово ' || to_char(fp_today() + v_days, 'DD.MM'));
end $function$;

-- pickup_candidates(): заменено current_date → fp_today() (1)
CREATE OR REPLACE FUNCTION public.pickup_candidates()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', o.id,
    'days', x.days,
    'prompt_json', json_escape(
      'Ты администратор сервисного центра FixPoint в Тбилиси. Клиент не забирает отремонтированное устройство. '
      || 'Напиши ему короткое вежливое напоминание на русском (2–3 предложения), обращаясь по имени. '
      || 'Напоминание клиент увидит в приложении FixPoint в разделе «Мои заказы».' || E'\n'
      || 'Клиент: ' || split_part(c.full_name, ' ', 1) || E'\n'
      || 'Устройство: ' || trim(coalesce(d.brand, '') || ' ' || d.model) || ', заказ ' || o.id || E'\n'
      || 'Готово уже ' || x.days || ' дн., это напоминание № ' || (o.pickup_reminders + 1) || E'\n'
      || 'К оплате: ' || coalesce(coalesce(nullif(o.total, 0), o.price, o.ai_price)::text || ' ₾', 'сумму назовёт мастер') || '. Забрать можно пн–сб 10:00–20:00 (пр. Руставели 25) '
      || 'или заказать доставку курьером кнопкой в «Моих заказах».' || E'\n'
      || 'Без давления и угроз, без штрафов и обещаний скидок; если напоминание не первое — чуть настойчивее.' || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: {"message": "текст напоминания"}'
    )) order by x.days desc), '[]'::jsonb)
  from orders o
  join clients c on c.id = o.client_id
  join devices d on d.id = o.device_id
  cross join lateral (select (fp_today() - coalesce((o.ready_message_at at time zone 'Asia/Tbilisi')::date, o.ready_date, o.received_at)) as days) x
  where o.status = 'Готов' and x.days >= 3 and o.delivery_choice is distinct from 'Курьер'
    and (o.pickup_reminded_at is null or o.pickup_reminded_at < now() - interval '3 days')
$function$;

-- tg_visit_date(): заменено current_date → fp_today() (1)
CREATE OR REPLACE FUNCTION public.tg_visit_date()
 RETURNS date
 LANGUAGE sql
 STABLE
AS $function$
  select fp_today() + case when extract(hour from now() at time zone 'Asia/Tbilisi') < 15 then 0 else 1 end
$function$;

-- tg_staff_orders(employees): заменено current_date → fp_today() (1)
CREATE OR REPLACE FUNCTION public.tg_staff_orders(e employees)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select case
    when e.position = 'Курьер' then
      '🚗 Ваши выезды на сегодня:' || coalesce((select string_agg(E'\n• ' || v.id || ' · ' || v.kind || ' · ' || v.address || ' · заказ ' || v.order_id
                                                            || ' · ' || v.status, '' order by v.id)
                                                 from visits v where v.courier_id = e.id and v.visit_date = fp_today() and v.status <> 'Выполнен'), E'\nнет')
    else
      '🆕 Новых заказов сегодня: ' || (select count(*) from orders where (coalesce(created_at, received_at::timestamptz) at time zone 'Asia/Tbilisi')::date
                                                                    = (now() at time zone 'Asia/Tbilisi')::date) || E'\n'
      || case when e.position = 'Мастер' then '🔧 Ваши заказы в работе:' else '🔧 Заказы в работе:' end
      || coalesce((select string_agg(E'\n• ' || o.id || ' · ' || o.status || case when o.urgency = 'Срочная' then ' ⚡' else '' end
                                     || ' · ' || trim(coalesce(d.brand, '') || ' ' || d.model) || ' · ' || left(o.description, 40)
                                     || case when e.position <> 'Мастер' then ' · ' || coalesce(m.full_name, 'мастер не назначен') else '' end,
                                     '' order by (o.urgency = 'Срочная') desc, o.id)
                   from orders o join devices d on d.id = o.device_id left join employees m on m.id = o.master_id
                   where o.status not in ('Готов','Выдан') and (e.position <> 'Мастер' or o.master_id = e.id)), E'\nнет')
      || E'\n📦 Готовы, ждут выдачи: ' || (select count(*) from orders where status = 'Готов' and (e.position <> 'Мастер' or master_id = e.id))
  end
$function$;

