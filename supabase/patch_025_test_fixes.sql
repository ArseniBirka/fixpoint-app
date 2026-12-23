-- Патч 025: исправления по итогам полного тестирования. Безопасно запускать повторно.
-- 1. suppliers: включена защита строк (RLS), как у всех таблиц.
-- 2. Заказ нельзя создать/изменить с устройством другого клиента.
-- 3. «ИИ анализирует» в заказе ставится и при новой схеме очереди n8n (раньше требовался URL вебхука).
-- 4. Бот: готовые ответы (меню, /code, скидки) сохраняются в переписке и журнале; каждое событие F10 закрывается в журнале.
-- 5. Бот: если сотрудник просит действие, отвечает система (без противоречивого текста ИИ).

alter table suppliers enable row level security;

create or replace function trg_orders_biu() returns trigger
language plpgsql security definer set search_path = public as $$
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
    new.ready_date := current_date;
  end if;
  return new;
end $$;

-- обёртка над маршрутизацией бота: сохраняет готовые ответы и закрывает событие в журнале
do $r$ begin
  if not exists (select 1 from pg_proc where proname = 'tg_context_route') then
    alter function tg_context(bigint, text, boolean, text) rename to tg_context_route;
  end if;
end $r$;

create or replace function tg_context(p_chat bigint, p_name text, p_has_text boolean, p_event text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb := tg_context_route(p_chat, p_name, p_has_text, p_event); v_mode text := tg_mode(p_chat);
begin
  if (v ->> 'skip') = 'true' then
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', coalesce(p_event, p_chat::text), 'Объединено со следующим сообщением клиента — один общий ответ');
  elsif nullif(v ->> 'reply', '') is not null then
    insert into tg_messages (chat_id, role, text, mode) values (p_chat, 'bot', v ->> 'reply', v_mode);
    insert into flow_log (flow, status, record_id, details)
    values ('F10', 'Успех', coalesce(p_event, p_chat::text), 'Готовый ответ [' || coalesce(v ->> 'keyboard', 'none') || ']: ' || left(v ->> 'reply', 180));
  end if;
  return v;
end $$;

create or replace function tg_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_chat bigint := (coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-chat-id')::bigint;
  v_event text := coalesce(nullif(coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-event-id', ''), v_chat::text);
  v_mode text := tg_mode(v_chat); e employees := tg_employee(v_chat);
  v_res jsonb; o jsonb; v_reply text; v_kb text; v_client text; v_device text; v_order text; v_phone text;
  v_addr text; v_visit text; r orders; v_act text;
begin
  begin
    v_res := gemini_json($1);
    v_reply := nullif(trim(v_res ->> 'reply'), '');
    if v_reply is null then raise exception 'ИИ вернул пустой ответ'; end if;
  exception when others then
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Ошибка', v_event, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1000));
    return jsonb_build_object('chat_id', v_chat, 'keyboard', case when v_mode = 'staff' then 'staff_menu' else 'none' end,
      'reply', 'Извините, я сейчас немного занят 🙏 Напишите ещё раз через минуту.');
  end;

  -- ===== режим сотрудника =====
  if v_mode = 'staff' then
    v_act := tg_staff_action(e, v_res);
    if v_act is not null then v_reply := v_act; end if;   -- при действии отвечает система: без противоречий с текстом ИИ
    insert into tg_messages (chat_id, role, text, mode) values (v_chat, 'bot', v_reply, 'staff');
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_event, 'Ответ сотруднику ' || e.full_name || ': ' || left(v_reply, 180));
    return jsonb_build_object('chat_id', v_chat, 'reply', v_reply, 'keyboard', 'staff_menu');
  end if;

  -- ===== режим клиента =====
  v_kb := case when v_res ->> 'keyboard' in ('phone','device','delivery_in','confirm','delivery_out') then v_res ->> 'keyboard' else 'none' end;

  if v_res ->> 'action' = 'create_order' then
    o := v_res -> 'order';
    v_phone := regexp_replace(coalesce(o ->> 'phone', ''), '[^0-9+]', '', 'g');
    if v_phone ~ '^5\d{8}$' then v_phone := '+995' || v_phone;        -- грузинский мобильный без кода
    elsif v_phone ~ '^995\d{9}$' then v_phone := '+' || v_phone; end if;
    v_addr := nullif(trim(o ->> 'address'), '');
    if length(regexp_replace(v_phone, '\D', '', 'g')) < 9 then
      v_reply := v_reply || E'\n\nПодскажите, пожалуйста, номер телефона — без него не смогу оформить заявку.'; v_kb := 'phone';
    elsif coalesce(o ->> 'device_type', '') not in ('Смартфон','Ноутбук','Планшет')
          or nullif(trim(o ->> 'model'), '') is null or nullif(trim(o ->> 'problem'), '') is null then
      v_reply := v_reply || E'\n\nУточните, пожалуйста, устройство, модель и что случилось.'; v_kb := 'device';
    elsif o ->> 'delivery' = 'courier' and v_addr is null then
      v_reply := v_reply || E'\n\nНапишите, пожалуйста, адрес, куда приехать курьеру.'; v_kb := 'none';
    elsif exists (select 1 from orders where tg_chat_id = v_chat and created_at > now() - interval '10 minutes') then
      v_kb := 'none';
    else
      select id into v_client from clients
      where regexp_replace(coalesce(phone, ''), '[^0-9]', '', 'g') = regexp_replace(v_phone, '[^0-9]', '', 'g') limit 1;
      if v_client is null then
        insert into clients (full_name, phone, client_type, address)
        values (coalesce(nullif(trim(o ->> 'name'), ''), 'Клиент из Telegram'), v_phone, 'Частный', v_addr)
        returning id into v_client;
      elsif v_addr is not null then
        update clients set address = v_addr where id = v_client and nullif(trim(address), '') is null;
      end if;
      insert into devices (client_id, type, brand, model) values (v_client, o ->> 'device_type', nullif(trim(o ->> 'brand'), ''), trim(o ->> 'model'))
      returning id into v_device;
      insert into orders (client_id, device_id, description, urgency, source, tg_chat_id)
      values (v_client, v_device, left(trim(o ->> 'problem'), 500)
                || case when (o ->> 'model_ok') = 'false' then ' [модель уточнить при приёмке]' else '' end,
              case when (o ->> 'urgent') = 'true' then 'Срочная' else 'Обычная' end, 'Telegram', v_chat)
      returning id into v_order;
      v_reply := v_reply || E'\n\n✅ Заявка ' || v_order || ' оформлена!';
      if o ->> 'delivery' = 'courier' then
        insert into visits (order_id, kind, address, visit_date) values (v_order, 'Забрать', v_addr, tg_visit_date()) returning id into v_visit;
        v_reply := v_reply || ' 🚚 Курьер приедет за устройством ' || case when tg_visit_date() = current_date then 'сегодня' else 'завтра' end
                   || ' по адресу: ' || v_addr || '.';
      else
        v_reply := v_reply || ' Ждём вас на пр. Руставели 25, пн–сб 10:00–20:00.';
      end if;
      v_reply := v_reply || ' Статус можно спросить здесь в любой момент.';
      v_kb := 'none';
      insert into flow_log (flow, status, record_id, details)
      values ('F10', 'Успех', v_order, 'Заявка из Telegram: ' || trim(coalesce(o ->> 'brand', '') || ' ' || (o ->> 'model')) || ' — '
              || left(o ->> 'problem', 120) || case when v_visit is not null then ' · курьер ' || v_visit else ' · привезёт сам' end);
    end if;

  elsif v_res ->> 'action' in ('courier_return', 'self_pickup') then
    select * into r from orders where id = upper(trim(v_res ->> 'order_id')) and tg_chat_id = v_chat;
    if not found then
      select * into r from orders where tg_chat_id = v_chat and status = 'Готов' order by id desc limit 1;
    end if;
    if r.id is null or r.status <> 'Готов' then
      v_reply := v_reply || E'\n\nНе нашёл готового заказа в этой переписке — уточните номер заказа, пожалуйста.'; v_kb := 'none';
    elsif v_res ->> 'action' = 'self_pickup' then
      update orders set delivery_choice = 'Сам' where id = r.id;
      v_kb := 'none';
      insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', r.id, 'Клиент заберёт готовый заказ сам');
    else
      v_addr := coalesce(nullif(trim(v_res ->> 'address'), ''), (select nullif(trim(address), '') from clients where id = r.client_id));
      if v_addr is null then
        v_reply := v_reply || E'\n\nНапишите, пожалуйста, адрес доставки.'; v_kb := 'none';
      elsif exists (select 1 from visits where order_id = r.id and kind = 'Доставить' and status <> 'Выполнен') then
        v_kb := 'none';
      else
        update orders set delivery_choice = 'Курьер' where id = r.id;
        update clients set address = v_addr where id = r.client_id and nullif(trim(address), '') is null;
        insert into visits (order_id, kind, address, visit_date) values (r.id, 'Доставить', v_addr, tg_visit_date()) returning id into v_visit;
        v_reply := v_reply || E'\n\n🚚 Доставка оформлена: курьер привезёт заказ ' || r.id || ' '
                   || case when tg_visit_date() = current_date then 'сегодня' else 'завтра' end || ' по адресу ' || v_addr
                   || '. Оплата ' || coalesce(r.total, r.price) || ' ₾ — курьеру при получении.';
        v_kb := 'none';
        insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', r.id, 'Клиент выбрал доставку курьером: ' || v_visit);
      end if;
    end if;
  end if;

  insert into tg_messages (chat_id, role, text, mode) values (v_chat, 'bot', v_reply, 'client');
  insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_event, 'Ответ клиенту [' || v_kb || ']: ' || left(v_reply, 200));
  return jsonb_build_object('chat_id', v_chat, 'reply', v_reply, 'keyboard', v_kb, 'order_id', v_order);
end $$;

revoke execute on function tg_context(bigint, text, boolean, text), tg_context_route(bigint, text, boolean, text), tg_save(text) from public, anon, authenticated;
grant execute on function tg_context(bigint, text, boolean, text), tg_context_route(bigint, text, boolean, text), tg_save(text) to service_role;
