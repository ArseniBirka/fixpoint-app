-- Патч 011: F01 «Новый заказ → уведомление приёмщику в Telegram». Безопасно запускать повторно.
-- База собирает текст уведомления, n8n отправляет его ботом в чат приёмщика.
-- Номер чата хранится в таблице app_settings (ключ telegram_chat_id), токен бота — в n8n.

create table if not exists app_settings (
  key   text primary key,
  value text,
  note  text
);
alter table app_settings enable row level security;
insert into app_settings (key, value, note) values
  ('telegram_chat_id', null, 'Чат приёмщика для уведомлений о новых заказах (F01)')
on conflict (key) do nothing;

-- ---------- Шаг 1 в n8n: текст уведомления ----------
create or replace function order_notice(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'),
    'text',
      '🆕 Новый заказ ' || o.id || case when o.urgency = 'Срочная' then '  ⚡ СРОЧНО' else '' end || E'\n'
      || '👤 ' || c.full_name || coalesce(' · ' || c.phone, '') || E'\n'
      || '📱 ' || d.type || ' ' || trim(coalesce(d.brand, '') || ' ' || d.model) || E'\n'
      || '📝 ' || o.description || E'\n'
      || case when o.photo_path is not null then '📷 Клиент приложил фото поломки' || E'\n' else '' end
      || '🕒 ' || to_char(coalesce(o.created_at, now()) at time zone 'Asia/Tbilisi', 'DD.MM HH24:MI') || E'\n'
      || '🤖 Предложение ИИ (мастер, запчасть, цена, срок) появится в карточке заказа примерно через минуту.'
  )
  from orders o
  join clients c on c.id = o.client_id
  join devices d on d.id = o.device_id
  where o.id = p_id
$$;

-- ---------- Общая запись результата в журнал (для flow без ИИ) ----------
create or replace function flow_report(p_flow text, p_record_id text, p_status text, p_details text) returns void
language sql security definer set search_path = public as $$
  insert into flow_log (flow, status, record_id, details)
  values (p_flow, case when p_status in ('Успех','Ошибка') then p_status else 'Ошибка' end, p_record_id, left(p_details, 1500));
$$;

revoke execute on function order_notice(text), flow_report(text, text, text, text) from public, anon, authenticated;
grant execute on function order_notice(text), flow_report(text, text, text, text) to service_role;
grant select on app_settings to service_role;
