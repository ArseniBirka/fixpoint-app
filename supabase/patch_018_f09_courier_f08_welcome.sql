-- Патч 018: перенос курьерского flow на номер F09 (по исходному плану) и F08 «Новый клиент → приветствие ИИ».
-- Безопасно запускать повторно.

-- ================= F09 «Вызвать курьера» =================
-- Кнопка «🚚 Вызвать курьера» в заказе создаёт выезд (забрать — если техника ещё у клиента,
-- доставить — если заказ готов). Создание выезда запускает F09: база назначает свободного курьера,
-- курьер получает в Telegram адрес, маршрут, телефон клиента и сумму к оплате.

alter table visits add column if not exists notified_at timestamptz;

create or replace function trg_visits_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- курьера назначила сама visit_notice — повторно не уведомляем
  if coalesce(current_setting('fixpoint.visit_notice', true), '') <> '' then return null; end if;
  if tg_op = 'INSERT' and new.status = 'Запланирован'
     or tg_op = 'UPDATE' and new.status = 'Запланирован'
        and (new.courier_id is distinct from old.courier_id or new.visit_date is distinct from old.visit_date
             or new.address is distinct from old.address) then
    perform fire_flow('F09', to_jsonb(new));
  end if;
  return null;
end $$;
drop trigger if exists visits_flows on visits;
create trigger visits_flows after insert or update on visits for each row execute function trg_visits_flows();

create or replace function visit_notice(p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v visits; o orders; c clients; d devices; k employees; v_n int; v_pay numeric; v_map text;
begin
  select * into v from visits where id = p_id for update;
  if not found or v.status <> 'Запланирован' then
    return jsonb_build_object('send', false, 'reason', 'Выезд не найден или уже не запланирован');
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
end $$;


create or replace function courier_request(p_id text) returns text
language plpgsql security definer set search_path = public as $$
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
  values (p_id, v_kind, c.address, current_date + case when extract(hour from now() at time zone 'Asia/Tbilisi') < 15 then 0 else 1 end)
  returning id into v_id;
  return 'Курьер вызван: выезд ' || v_id || ' (' || v_kind || '). Курьер получит маршрут в Telegram в течение минуты';
end $$;

-- выезд V005 и его записи журнала относятся к этому flow
update flow_log set flow = 'F09' where flow = 'F08' and record_id like 'V%';
update flow_hooks set title = 'Вызов курьера → маршрут курьеру', enabled = true where flow = 'F09';

revoke execute on function visit_notice(text), courier_request(text) from public, anon, authenticated;
grant execute on function visit_notice(text), courier_request(text) to service_role;

-- ================= F08 «Новый клиент → приветствие ИИ» =================
-- Клиент зарегистрировался (или его добавил приёмщик) → Gemini пишет персональное приветствие,
-- оно появляется у клиента в приложении → приёмщику в Telegram уходит «новый клиент».

alter table clients add column if not exists welcome_message text;
alter table clients add column if not exists welcomed_at timestamptz;

create or replace function trg_clients_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin perform fire_flow('F08', to_jsonb(new)); return null; end $$;

create or replace function welcome_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', c.id,
    'prompt_json', json_escape(
      'Ты администратор сервисного центра FixPoint в Тбилиси (ремонт смартфонов, ноутбуков и планшетов). '
      || 'Напиши новому клиенту короткое тёплое приветствие на русском (2–3 предложения), обращаясь по имени.' || E'\n'
      || 'Имя: ' || split_part(c.full_name, ' ', 1) || E'\n'
      || 'Тип клиента: ' || c.client_type || coalesce(', компания ' || c.company, '') || E'\n'
      || 'Что умеет приложение: записаться на ремонт с фото поломки (ИИ сразу подскажет диагноз и примерную цену), '
      || 'следить за статусом заказа, вызвать курьера, оставить отзыв.' || E'\n'
      || 'Для корпоративного клиента упомяни, что можно оформлять несколько устройств сразу. '
      || 'Не обещай скидок, подарков и бесплатных услуг. '
      || 'Ответь строго JSON-объектом без пояснений: {"message": "текст приветствия"}'
    )
  )
  from clients c where c.id = p_id
$$;

create or replace function welcome_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-client-id';
  v_msg text; c clients;
begin
  begin
    v_msg := nullif(trim(gemini_json($1) ->> 'message'), '');
    if v_msg is null then raise exception 'ИИ вернул пустое приветствие'; end if;
    update clients set welcome_message = left(v_msg, 1000), welcomed_at = now() where id = v_id;
    insert into flow_log (flow, status, record_id, details) values ('F08', 'Успех', v_id, 'Приветствие: ' || left(v_msg, 300));
  exception when others then
    insert into flow_log (flow, status, record_id, details)
    values ('F08', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  end;
  select * into c from clients where id = v_id;
  return jsonb_build_object(
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'),
    'text', '👋 Новый клиент ' || c.id || ': ' || c.full_name || ' (' || c.client_type || coalesce(', ' || c.company, '') || ')' || E'\n'
      || coalesce('📞 ' || c.phone || E'\n', '') || coalesce('✉️ ' || c.email || E'\n', '')
      || coalesce('📍 ' || c.address || E'\n', '')
      || case when c.welcome_message is not null then '🤖 Приветствие отправлено в приложение' else '⚠️ Приветствие ИИ не получилось — см. журнал' end);
end $$;

revoke execute on function welcome_context(text), welcome_save(text) from public, anon, authenticated;
grant execute on function welcome_context(text), welcome_save(text) to service_role;
update flow_hooks set enabled = true where flow = 'F08';
