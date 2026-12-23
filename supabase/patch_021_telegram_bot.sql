-- Патч 021: F10 «Telegram-бот ИИ-приёмщик». Безопасно запускать повторно.
-- Клиент пишет боту → Telegram сам присылает сообщение в базу (вебхук tg_webhook, защищён секретом) →
-- событие встаёт в очередь → n8n отдаёт переписку и прайс в Gemini → ИИ отвечает клиенту: вероятная причина,
-- услуга и цена по прайсу, статус его заказов; когда собраны имя, телефон, устройство и проблема —
-- база сама создаёт клиента, устройство и заказ (дальше автоматически срабатывают F01, F02, F03).

create table if not exists tg_messages (
  id         bigint generated always as identity primary key,
  chat_id    bigint not null,
  role       text not null check (role in ('client','bot')),
  text       text not null,
  created_at timestamptz not null default now()
);
create index if not exists tg_messages_chat on tg_messages(chat_id, id);
alter table tg_messages enable row level security;

alter table orders add column if not exists source     text not null default 'Приложение';
alter table orders add column if not exists tg_chat_id bigint;

-- секрет вебхука: генерирует сама база, нужен один раз для подключения бота
insert into app_settings (key, value, note)
values ('telegram_webhook_secret', md5(random()::text || clock_timestamp()::text) || md5(random()::text),
        'Секрет вебхука Telegram-бота (F10). Нужен один раз при подключении бота')
on conflict (key) do nothing;

-- ---------- Вебхук: Telegram присылает сюда каждое сообщение ----------
create or replace function tg_webhook(jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_secret text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-telegram-bot-api-secret-token';
  m jsonb := coalesce($1 -> 'message', $1 -> 'edited_message');
  v_chat bigint; v_text text;
begin
  if v_secret is null or v_secret <> (select value from app_settings where key = 'telegram_webhook_secret') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if m is null or (m -> 'chat' ->> 'type') <> 'private' then return jsonb_build_object('ok', true); end if;
  v_chat := (m -> 'chat' ->> 'id')::bigint;
  v_text := left(nullif(trim(coalesce(m ->> 'text', m ->> 'caption')), ''), 1000);
  insert into tg_messages (chat_id, role, text) values (v_chat, 'client', coalesce(v_text, '[фото/стикер/файл без текста]'));
  perform fire_flow('F10', jsonb_build_object('id', 'TG' || ($1 ->> 'update_id'), 'chat_id', v_chat,
                                              'name', m -> 'from' ->> 'first_name', 'has_text', v_text is not null));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Шаг 1 в n8n: переписка + прайс + заказы клиента → подсказка ----------
create or replace function tg_context(p_chat bigint, p_name text, p_has_text boolean) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_hist text; v_orders text; v_prices text;
begin
  if not p_has_text then
    return jsonb_build_object('chat_id', p_chat, 'reply',
      'Я пока понимаю только текст 🙂 Опишите, пожалуйста, словами: что за устройство и что с ним случилось.');
  end if;
  select string_agg(case role when 'client' then 'Клиент: ' else 'Бот: ' end || text, E'\n' order by id) into v_hist
  from (select * from tg_messages where chat_id = p_chat order by id desc limit 14) x;
  select string_agg(o.id || ' — ' || o.status || ' — ' || trim(coalesce(d.brand, '') || ' ' || d.model)
                    || coalesce(', к оплате ' || coalesce(o.total, o.price) || ' ₾', '')
                    || coalesce(', готов примерно ' || to_char(coalesce(o.ai_ready_date, o.ready_date), 'DD.MM'), ''), E'\n')
    into v_orders
  from orders o join devices d on d.id = o.device_id where o.tg_chat_id = p_chat;
  select string_agg(name || ' (' || device_type || ') — ' || price || ' ₾' || coalesce(', ~' || duration_hours || ' ч', ''), E'\n' order by device_type, price)
    into v_prices from services;

  return jsonb_build_object('chat_id', p_chat, 'reply', null, 'prompt_json', json_escape(
    'Ты вежливый ИИ-приёмщик сервисного центра FixPoint в Тбилиси (ремонт смартфонов, ноутбуков и планшетов) в Telegram. '
    || 'Адрес: Тбилиси, пр. Руставели 25. Часы работы: пн–сб 10:00–20:00. Есть курьер (забрать и привезти технику).' || E'\n'
    || 'Прайс-лист:' || E'\n' || v_prices || E'\n'
    || 'Заказы этого клиента: ' || coalesce(E'\n' || v_orders, 'нет') || E'\n'
    || 'Имя клиента в Telegram: ' || coalesce(p_name, 'неизвестно') || E'\n'
    || 'Переписка (последнее сообщение — внизу):' || E'\n' || v_hist || E'\n\n'
    || 'Правила: отвечай коротко (до 4 предложений) на языке клиента; по описанию назови вероятную причину и подходящую услугу '
    || 'с ценой строго из прайса («ориентировочно, точно — после диагностики»); не обещай скидок, подарков и бесплатных услуг; '
    || 'на вопросы о статусе отвечай только по списку заказов выше. '
    || 'Чтобы оформить заявку, нужны: имя, телефон, тип устройства (Смартфон/Ноутбук/Планшет), марка и модель, описание проблемы. '
    || 'Спрашивай недостающее по одному пункту. Когда всё собрано и клиент согласен оформить — action = create_order. '
    || 'Не создавай заявку повторно, если она уже создана в этой переписке.' || E'\n'
    || 'Ответь строго JSON-объектом без пояснений: {"reply": "текст ответа клиенту", "action": "none или create_order", '
    || '"order": {"name": "", "phone": "", "device_type": "Смартфон|Ноутбук|Планшет", "brand": "", "model": "", "problem": "", "urgent": false}}'
  ));
end $$;

-- ---------- Шаг 2 в n8n: сохранить ответ, при необходимости создать заказ ----------
create or replace function tg_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_chat bigint := (coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-chat-id')::bigint;
  v_res jsonb; o jsonb; v_reply text; v_client text; v_device text; v_order text; v_phone text;
begin
  begin
    v_res := gemini_json($1);
    v_reply := nullif(trim(v_res ->> 'reply'), '');
    if v_reply is null then raise exception 'ИИ вернул пустой ответ'; end if;
  exception when others then
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Ошибка', v_chat::text, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1000));
    return jsonb_build_object('chat_id', v_chat,
      'reply', 'Извините, я сейчас немного занят 🙏 Напишите ещё раз через минуту или позвоните нам: пн–сб 10:00–20:00.');
  end;

  if v_res ->> 'action' = 'create_order' then
    o := v_res -> 'order';
    v_phone := regexp_replace(coalesce(o ->> 'phone', ''), '[^0-9+]', '', 'g');
    if length(regexp_replace(v_phone, '\D', '', 'g')) < 9 then
      v_reply := v_reply || E'\n\nПодскажите, пожалуйста, номер телефона полностью — без него не смогу оформить заявку.';
    elsif coalesce(o ->> 'device_type', '') not in ('Смартфон','Ноутбук','Планшет')
          or nullif(trim(o ->> 'model'), '') is null or nullif(trim(o ->> 'problem'), '') is null then
      v_reply := v_reply || E'\n\nУточните, пожалуйста, устройство (смартфон, ноутбук или планшет), модель и что случилось.';
    elsif exists (select 1 from orders where tg_chat_id = v_chat and created_at > now() - interval '10 minutes') then
      null;  -- заявка из этой переписки уже создана только что
    else
      select id into v_client from clients where regexp_replace(coalesce(phone, ''), '[^0-9]', '', 'g') = regexp_replace(v_phone, '[^0-9]', '', 'g') limit 1;
      if v_client is null then
        insert into clients (full_name, phone, client_type) values (coalesce(nullif(trim(o ->> 'name'), ''), 'Клиент из Telegram'), v_phone, 'Частный')
        returning id into v_client;
      end if;
      insert into devices (client_id, type, brand, model) values (v_client, o ->> 'device_type', nullif(trim(o ->> 'brand'), ''), trim(o ->> 'model'))
      returning id into v_device;
      insert into orders (client_id, device_id, description, urgency, source, tg_chat_id)
      values (v_client, v_device, left(trim(o ->> 'problem'), 500),
              case when (o ->> 'urgent') = 'true' then 'Срочная' else 'Обычная' end, 'Telegram', v_chat)
      returning id into v_order;
      v_reply := v_reply || E'\n\n✅ Заявка ' || v_order || ' оформлена! Мастер посмотрит её в ближайшее время, '
                 || 'а статус можно спросить здесь в любой момент.';
      insert into flow_log (flow, status, record_id, details)
      values ('F10', 'Успех', v_order, 'Заявка из Telegram: ' || trim(coalesce(o ->> 'brand', '') || ' ' || (o ->> 'model')) || ' — ' || left(o ->> 'problem', 150));
    end if;
  end if;

  insert into tg_messages (chat_id, role, text) values (v_chat, 'bot', v_reply);
  insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_chat::text, 'Ответ бота: ' || left(v_reply, 200));
  return jsonb_build_object('chat_id', v_chat, 'reply', v_reply, 'order_id', v_order);
end $$;

revoke execute on function tg_webhook(jsonb), tg_context(bigint, text, boolean), tg_save(text) from public, anon, authenticated;
grant execute on function tg_webhook(jsonb) to anon;                       -- Telegram вызывает с публичным ключом, защита — секрет
grant execute on function tg_context(bigint, text, boolean), tg_save(text) to service_role;
update flow_hooks set title = 'Telegram-бот ИИ-приёмщик', enabled = true where flow = 'F10';
