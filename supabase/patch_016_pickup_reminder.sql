-- Патч 016: F13 «Заказ не забран 3+ дня → напоминание». Безопасно запускать повторно.
-- Каждое утро n8n берёт из базы готовые заказы, которые лежат 3 дня и дольше → Gemini пишет каждому
-- клиенту вежливое напоминание (оно появляется в «Мои заказы» с 🔔) → приёмщику в Telegram уходит
-- список, кому стоит позвонить. Одному клиенту напоминаем не чаще раза в 3 дня.

alter table orders add column if not exists pickup_reminder    text;
alter table orders add column if not exists pickup_reminded_at timestamptz;
alter table orders add column if not exists pickup_reminders   int not null default 0;

-- Когда заказ выдан — напоминание больше не нужно
create or replace function trg_orders_pickup_clear() returns trigger
language plpgsql as $$
begin
  if new.status = 'Выдан' and old.status is distinct from 'Выдан' then
    new.pickup_reminder := null;
  end if;
  return new;
end $$;
drop trigger if exists orders_pickup_clear on orders;
create trigger orders_pickup_clear before update on orders for each row execute function trg_orders_pickup_clear();

-- ---------- Шаг 1 в n8n: кого напомнить + подсказка для каждого ----------
create or replace function pickup_candidates() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', o.id,
    'days', x.days,
    'prompt_json', json_escape(
      'Ты администратор сервисного центра FixPoint в Тбилиси. Клиент не забирает отремонтированное устройство. '
      || 'Напиши ему короткое вежливое напоминание на русском (2–3 предложения), обращаясь по имени.' || E'\n'
      || 'Клиент: ' || split_part(c.full_name, ' ', 1) || E'\n'
      || 'Устройство: ' || trim(coalesce(d.brand, '') || ' ' || d.model) || ', заказ ' || o.id || E'\n'
      || 'Готово уже ' || x.days || ' дн., это напоминание № ' || (o.pickup_reminders + 1) || E'\n'
      || 'К оплате: ' || coalesce(o.total, o.price, 0) || ' ₾. Забрать можно пн–сб 10:00–20:00.' || E'\n'
      || 'Без давления и угроз, без штрафов и обещаний скидок; если напоминание не первое — чуть настойчивее, '
      || 'предложи позвонить, если удобнее другое время.' || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: {"message": "текст напоминания"}'
    )) order by x.days desc), '[]'::jsonb)
  from orders o
  join clients c on c.id = o.client_id
  join devices d on d.id = o.device_id
  cross join lateral (select (current_date - coalesce((o.ready_message_at at time zone 'Asia/Tbilisi')::date, o.ready_date, o.received_at)) as days) x
  where o.status = 'Готов' and x.days >= 3
    and (o.pickup_reminded_at is null or o.pickup_reminded_at < now() - interval '3 days')
$$;

-- ---------- Шаг 2 в n8n: сохранить напоминание ----------
create or replace function pickup_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_msg text;
begin
  v_msg := nullif(trim(gemini_json($1) ->> 'message'), '');
  if v_msg is null then raise exception 'ИИ вернул пустое напоминание'; end if;
  update orders set pickup_reminder = left(v_msg, 1000), pickup_reminded_at = now(),
         pickup_reminders = pickup_reminders + 1
  where id = v_id;
  insert into flow_log (flow, status, record_id, details) values ('F13', 'Успех', v_id, 'Напоминание: ' || left(v_msg, 300));
  return jsonb_build_object('ok', true);
exception when others then
  insert into flow_log (flow, status, record_id, details)
  values ('F13', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('ok', false, 'error', sqlerrm);
end $$;

-- ---------- Шаг 3 в n8n: сводка приёмщику ----------
create or replace function pickup_digest() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'),
    'text', '📦 Не забрали технику — напоминания отправлены (' || count(*) || ')' || E'\n\n'
      || string_agg('• ' || o.id || ' · ' || c.full_name || coalesce(' · ' || c.phone, '') || E'\n   '
                    || trim(coalesce(d.brand, '') || ' ' || d.model) || ', ' || coalesce(o.total, o.price, 0) || ' ₾, '
                    || 'напоминание № ' || o.pickup_reminders
                    || case when o.pickup_reminders >= 2 then ' — ☎️ лучше позвонить' else '' end,
                    E'\n' order by o.pickup_reminders desc, o.id))
  from orders o join clients c on c.id = o.client_id join devices d on d.id = o.device_id
  where o.status = 'Готов' and o.pickup_reminded_at > now() - interval '1 hour'
  having count(*) > 0
$$;

-- ---------- Кнопка «Проверить невыданные сейчас» в Budibase ----------
create or replace function pickup_request() returns text
language plpgsql security definer set search_path = public as $$
begin
  perform fire_flow('F13', jsonb_build_object('id', to_char(now() at time zone 'Asia/Tbilisi', 'DD.MM.YYYY HH24:MI')));
  return 'Проверка запущена — результат придёт в Telegram в течение минуты';
end $$;

revoke execute on function pickup_candidates(), pickup_save(text), pickup_digest(), pickup_request() from public, anon, authenticated;
grant execute on function pickup_candidates(), pickup_save(text), pickup_digest(), pickup_request() to service_role;
