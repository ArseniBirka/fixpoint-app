-- Патч 030: статусы заказа для клиента.
-- 1) история смены статусов (лента в «Мои заказы»);
-- 2) привязка Telegram к клиенту приложения по коду из профиля;
-- 3) F04 срабатывает на каждую смену статуса, текст уведомления даёт status_notice().

-- 1. История статусов
create table if not exists order_status_history (
  id bigserial primary key,
  order_id text not null references orders(id) on delete cascade,
  status text not null,
  changed_at timestamptz not null default now()
);
create index if not exists order_status_history_order on order_status_history (order_id, changed_at);
alter table order_status_history enable row level security;
revoke all on order_status_history from anon, authenticated;

insert into order_status_history (order_id, status, changed_at)
select o.id, 'Принят', coalesce(o.created_at, o.received_at::timestamptz)
from orders o where not exists (select 1 from order_status_history h where h.order_id = o.id);
insert into order_status_history (order_id, status, changed_at)
select o.id, o.status, greatest(coalesce(o.ready_date::timestamptz, now()), coalesce(o.created_at, o.received_at::timestamptz))
from orders o where o.status <> 'Принят'
  and not exists (select 1 from order_status_history h where h.order_id = o.id and h.status = o.status);

create or replace function trg_orders_status_history() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    insert into order_status_history (order_id, status) values (new.id, new.status);
  end if;
  return null;
end $$;
drop trigger if exists orders_status_history on orders;
create trigger orders_status_history after insert or update of status on orders
for each row execute function trg_orders_status_history();

-- 2. Telegram клиента
alter table clients add column if not exists telegram_chat_id text;
alter table tg_link_codes add column if not exists client_id text references clients(id) on delete cascade;
alter table tg_link_codes alter column employee_id drop not null;

create or replace function client_tg_code(p_email text) returns text
language plpgsql security definer set search_path = public as $$
declare c clients; v_code text; i int := 0;
begin
  select * into c from clients where lower(email) = lower(trim(coalesce(p_email, ''))) limit 1;
  if not found then return 'Сначала заполните профиль клиента.'; end if;
  delete from tg_link_codes where client_id = c.id or expires_at < now();
  loop
    v_code := lpad((floor(random() * 1000000))::int::text, 6, '0');
    begin
      insert into tg_link_codes (code, client_id, expires_at) values (v_code, c.id, now() + interval '15 minutes');
      exit;
    exception when unique_violation then
      i := i + 1; if i > 5 then raise; end if;
    end;
  end loop;
  return 'Ваш код: ' || v_code || '. Откройте бота @birka_fix_point_bot и отправьте сообщение: /code ' || v_code
         || ' (код действует 15 минут).';
end $$;
revoke all on function client_tg_code(text) from public, anon, authenticated;

-- новые заказы клиента с подключённым Telegram сразу видны боту
create or replace function trg_orders_tg_default() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.tg_chat_id is null then
    select nullif(trim(telegram_chat_id), '')::bigint into new.tg_chat_id from clients where id = new.client_id;
  end if;
  return new;
end $$;
drop trigger if exists orders_tg_default on orders;
create trigger orders_tg_default before insert on orders
for each row execute function trg_orders_tg_default();

-- бот: команда /code понимает и клиентские коды
do $do$
declare d text;
begin
  d := pg_get_functiondef('tg_context_route'::regproc);
  if position('v_code.client_id' in d) = 0 then
    d := replace(d,
$a$    update employees set telegram_chat_id = null where trim(telegram_chat_id) = p_chat::text and id <> v_code.employee_id;$a$,
$b$    if v_code.client_id is not null then
      update clients set telegram_chat_id = null where trim(telegram_chat_id) = p_chat::text and id <> v_code.client_id;
      update clients set telegram_chat_id = p_chat::text where id = v_code.client_id returning full_name into v_first;
      update orders set tg_chat_id = p_chat where client_id = v_code.client_id and status <> 'Выдан' and tg_chat_id is null;
      delete from tg_link_codes where code = v_code.code;
      insert into tg_chats (chat_id, mode) values (p_chat, 'client') on conflict (chat_id) do update set mode = 'client', updated_at = now();
      insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_code.client_id, 'Telegram привязан к клиенту приложения');
      return jsonb_build_object('chat_id', p_chat, 'keyboard', 'none',
        'reply', '✅ Готово, ' || coalesce(v_first, 'спасибо') || '! Теперь сюда будут приходить статусы ваших заказов из приложения FixPoint. '
                 || 'Можете и спрашивать меня о ремонте.');
    end if;
    update employees set telegram_chat_id = null where trim(telegram_chat_id) = p_chat::text and id <> v_code.employee_id;$b$);
    d := replace(d,
$a$Получите новый в приложении: «Сотрудники» → «🔗 Код для Telegram».$a$,
$b$Получите новый в приложении: клиентам — «Профиль» → «Подключить Telegram», сотрудникам — «Сотрудники» → «🔗 Код для Telegram».$b$);
    execute d;
  end if;
end $do$;

-- 3. Уведомление о статусе (F04 для всех статусов, кроме «Готов», который пишет ИИ)
drop function if exists status_notice(text);
create or replace function status_notice(p_id text, p_status text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders; v_dev text; v_text text;
begin
  select * into o from orders where id = p_id;
  if not found then return jsonb_build_object('chat_id', null); end if;
  -- текст по статусу из события, а не по текущему (события обрабатываются с задержкой до минуты)
  o.status := coalesce(nullif(p_status, ''), o.status);
  select trim(coalesce(brand, '') || ' ' || model) into v_dev from devices where id = o.device_id;
  v_text := case o.status
    when 'Диагностика' then '🔍 Заказ ' || o.id || ': мастер начал диагностику (' || coalesce(v_dev, 'устройство')
         || '). Как только станут известны причина и стоимость, мы напишем.'
    when 'Ремонт' then '🔧 Заказ ' || o.id || ': устройство в ремонте.'
         || case when coalesce(o.total, 0) > 0 then ' Стоимость: ' || o.total::int || ' ₾.' else '' end
         || case when o.ai_accepted_at is not null and o.ai_ready_date is not null
                 then ' Ориентировочно будет готово ' || to_char(o.ai_ready_date, 'DD.MM') || '.' else '' end
    when 'Выдан' then '✅ Заказ ' || o.id || ' выдан. Спасибо, что выбрали FixPoint! '
         || 'Будем рады вашему отзыву: в приложении раздел «Отзыв», или просто напишите здесь.'
    else null end;
  if v_text is null then return jsonb_build_object('chat_id', null); end if;
  if o.tg_chat_id is null then
    insert into flow_log (flow, status, record_id, details)
    values ('F04', 'Успех', o.id, 'Статус «' || o.status || '»: Telegram у клиента не подключён, статус виден в приложении');
    return jsonb_build_object('chat_id', null);
  end if;
  insert into tg_messages (chat_id, role, text, mode) values (o.tg_chat_id, 'bot', v_text, 'client');
  insert into flow_log (flow, status, record_id, details)
  values ('F04', 'Успех', o.id, 'Клиенту отправлен статус «' || o.status || '»');
  return jsonb_build_object('chat_id', o.tg_chat_id::text, 'text', v_text);
end $$;
revoke all on function status_notice(text, text) from public, anon, authenticated;
grant execute on function status_notice(text, text) to service_role;

-- F04 теперь на любую смену статуса (кроме возврата в «Принят»)
create or replace function trg_orders_flows() returns trigger
language plpgsql security definer set search_path = public as $function$
begin
  if tg_op = 'INSERT' then
    perform fire_flow('F01', to_jsonb(new));
    if new.master_id is null then perform fire_flow('F03', to_jsonb(new)); end if;
  end if;
  if new.ai_diagnosis is null
     and (tg_op = 'INSERT' or (new.photo_path is not null and new.photo_path is distinct from old.photo_path)) then
    perform fire_flow('F02', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.status is distinct from old.status and new.status <> 'Принят' then
    perform fire_flow('F04', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.discount_status = 'На согласовании' and old.discount_status <> 'На согласовании' then
    perform fire_flow('F05', to_jsonb(new));
  end if;
  return null;
end $function$;
