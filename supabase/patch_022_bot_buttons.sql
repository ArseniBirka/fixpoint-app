-- Патч 022: кнопки в Telegram-боте (F10) и выбор доставки готового устройства (F04 → F10 → F09).
-- Безопасно запускать повторно.
-- • ИИ выбирает, какие кнопки показать клиенту: «📞 Отправить номер», тип устройства,
--   «🏢 Привезу сам / 🚚 Нужен курьер», «✅ Оформить / ✏️ Исправить», «🏢 Заберу сам / 🚚 Доставьте курьером».
-- • Если при оформлении выбран курьер — база создаёт выезд «Забрать» (курьер получает маршрут через F09).
-- • Когда заказ из Telegram готов (F04), бот сам пишет клиенту и предлагает: забрать самому или курьер.
--   Выбор курьера создаёт выезд «Доставить» (F09).

alter table orders add column if not exists delivery_choice text;   -- Сам / Курьер (как клиент вернёт себе устройство)

-- ---------- Вебхук: теперь понимает и кнопку «📞 Отправить номер» (контакт) ----------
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
  v_text := left(nullif(trim(coalesce(m ->> 'text', m ->> 'caption',
              case when m ? 'contact' then 'Мой телефон: ' || (m -> 'contact' ->> 'phone_number') end)), ''), 1000);
  insert into tg_messages (chat_id, role, text) values (v_chat, 'client', coalesce(v_text, '[фото/стикер/файл без текста]'));
  perform fire_flow('F10', jsonb_build_object('id', 'TG' || ($1 ->> 'update_id'), 'chat_id', v_chat,
                                              'name', m -> 'from' ->> 'first_name', 'has_text', v_text is not null));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Подсказка для ИИ: + кнопки и доставка ----------
create or replace function tg_context(p_chat bigint, p_name text, p_has_text boolean) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_hist text; v_orders text; v_prices text; v_addr text;
begin
  if not p_has_text then
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'none', 'reply',
      'Я пока понимаю только текст 🙂 Опишите, пожалуйста, словами: что за устройство и что с ним случилось.');
  end if;
  select string_agg(case role when 'client' then 'Клиент: ' else 'Бот: ' end || text, E'\n' order by id) into v_hist
  from (select * from tg_messages where chat_id = p_chat order by id desc limit 14) x;
  select string_agg(o.id || ' — ' || o.status || ' — ' || trim(coalesce(d.brand, '') || ' ' || d.model)
                    || coalesce(', к оплате ' || coalesce(o.total, o.price) || ' ₾', '')
                    || case when o.status = 'Готов' then
                         case when exists (select 1 from visits v where v.order_id = o.id and v.kind = 'Доставить' and v.status <> 'Выполнен')
                              then ', доставка курьером уже запланирована'
                              when o.delivery_choice = 'Сам' then ', клиент заберёт сам'
                              else ', ГОТОВ — клиент ещё не выбрал: заберёт сам или курьер' end
                       else coalesce(', готов примерно ' || to_char(coalesce(o.ai_ready_date, o.ready_date), 'DD.MM'), '') end
                    || case when exists (select 1 from visits v where v.order_id = o.id and v.kind = 'Забрать' and v.status <> 'Выполнен')
                            then ', курьер едет забрать устройство' else '' end, E'\n')
    into v_orders
  from orders o join devices d on d.id = o.device_id where o.tg_chat_id = p_chat and o.status <> 'Выдан';
  select c.address into v_addr from orders o join clients c on c.id = o.client_id
  where o.tg_chat_id = p_chat and nullif(trim(c.address), '') is not null order by o.id desc limit 1;
  select string_agg(name || ' (' || device_type || ') — ' || price || ' ₾' || coalesce(', ~' || duration_hours || ' ч', ''), E'\n' order by device_type, price)
    into v_prices from services;

  return jsonb_build_object('chat_id', p_chat, 'reply', null, 'prompt_json', json_escape(
    'Ты вежливый ИИ-приёмщик сервисного центра FixPoint в Тбилиси (ремонт смартфонов, ноутбуков и планшетов) в Telegram. '
    || 'Адрес: Тбилиси, пр. Руставели 25. Часы работы: пн–сб 10:00–20:00. Курьер бесплатно не возит — стоимость по прайсу, если есть, иначе не называй цену.' || E'\n'
    || 'Прайс-лист:' || E'\n' || v_prices || E'\n'
    || 'Незакрытые заказы этого клиента: ' || coalesce(E'\n' || v_orders, 'нет') || E'\n'
    || 'Известный адрес клиента: ' || coalesce(v_addr, 'нет') || E'\n'
    || 'Имя клиента в Telegram: ' || coalesce(p_name, 'неизвестно') || E'\n'
    || 'Переписка (последнее сообщение — внизу):' || E'\n' || v_hist || E'\n\n'
    || 'Правила: отвечай коротко (до 4 предложений) на языке клиента; по описанию назови вероятную причину и услугу с ценой строго '
    || 'из прайса («ориентировочно, точно — после диагностики»); не обещай скидок, подарков и бесплатных услуг; о статусе — только по списку заказов. '
    || 'Для заявки нужны: имя, телефон, тип устройства, марка и модель, проблема и способ сдачи: привезёт сам или нужен курьер '
    || '(для курьера — адрес). Спрашивай недостающее по одному пункту. Перед оформлением коротко перечисли данные и спроси подтверждение. '
    || 'Когда клиент подтвердил — action = create_order. Не создавай заявку повторно. '
    || 'Если заказ ГОТОВ и клиент выбирает доставку курьером — уточни адрес (можно предложить известный) и верни action = courier_return; '
    || 'если заберёт сам — action = self_pickup. '
    || 'Кнопки (keyboard) — покажи, когда ждёшь от клиента выбор: phone — когда спрашиваешь телефон; device — тип устройства; '
    || 'delivery_in — привезёт сам или курьер при оформлении; confirm — подтверждение заявки; delivery_out — готовый заказ: заберёт сам или курьер; '
    || 'иначе none.' || E'\n'
    || 'Ответь строго JSON-объектом без пояснений: {"reply": "текст ответа", "keyboard": "none|phone|device|delivery_in|confirm|delivery_out", '
    || '"action": "none|create_order|courier_return|self_pickup", '
    || '"order": {"name": "", "phone": "", "device_type": "Смартфон|Ноутбук|Планшет", "brand": "", "model": "", "problem": "", "urgent": false, '
    || '"delivery": "self|courier", "address": ""}, "order_id": "номер готового заказа для courier_return/self_pickup", "address": "адрес для courier_return"}'
  ));
end $$;

-- ---------- Ответ ИИ: заявка, курьер, выбор доставки ----------
create or replace function tg_visit_date() returns date
language sql stable as $$
  select current_date + case when extract(hour from now() at time zone 'Asia/Tbilisi') < 15 then 0 else 1 end
$$;

create or replace function tg_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_chat bigint := (coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-chat-id')::bigint;
  v_res jsonb; o jsonb; v_reply text; v_kb text; v_client text; v_device text; v_order text; v_phone text;
  v_addr text; v_visit text; r orders;
begin
  begin
    v_res := gemini_json($1);
    v_reply := nullif(trim(v_res ->> 'reply'), '');
    if v_reply is null then raise exception 'ИИ вернул пустой ответ'; end if;
  exception when others then
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Ошибка', v_chat::text, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1000));
    return jsonb_build_object('chat_id', v_chat, 'keyboard', 'none',
      'reply', 'Извините, я сейчас немного занят 🙏 Напишите ещё раз через минуту или позвоните нам: пн–сб 10:00–20:00.');
  end;
  v_kb := case when v_res ->> 'keyboard' in ('phone','device','delivery_in','confirm','delivery_out') then v_res ->> 'keyboard' else 'none' end;

  -- ===== новая заявка =====
  if v_res ->> 'action' = 'create_order' then
    o := v_res -> 'order';
    v_phone := regexp_replace(coalesce(o ->> 'phone', ''), '[^0-9+]', '', 'g');
    v_addr := nullif(trim(o ->> 'address'), '');
    if length(regexp_replace(v_phone, '\D', '', 'g')) < 9 then
      v_reply := v_reply || E'\n\nПодскажите, пожалуйста, номер телефона — без него не смогу оформить заявку.'; v_kb := 'phone';
    elsif coalesce(o ->> 'device_type', '') not in ('Смартфон','Ноутбук','Планшет')
          or nullif(trim(o ->> 'model'), '') is null or nullif(trim(o ->> 'problem'), '') is null then
      v_reply := v_reply || E'\n\nУточните, пожалуйста, устройство, модель и что случилось.'; v_kb := 'device';
    elsif o ->> 'delivery' = 'courier' and v_addr is null then
      v_reply := v_reply || E'\n\nНапишите, пожалуйста, адрес, куда приехать курьеру.'; v_kb := 'none';
    elsif exists (select 1 from orders where tg_chat_id = v_chat and created_at > now() - interval '10 minutes') then
      v_kb := 'none';  -- заявка из этой переписки уже создана только что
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
      values (v_client, v_device, left(trim(o ->> 'problem'), 500),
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

  -- ===== готовый заказ: доставка курьером или самовывоз =====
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

  insert into tg_messages (chat_id, role, text) values (v_chat, 'bot', v_reply);
  insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_chat::text, 'Ответ бота [' || v_kb || ']: ' || left(v_reply, 200));
  return jsonb_build_object('chat_id', v_chat, 'reply', v_reply, 'keyboard', v_kb, 'order_id', v_order);
end $$;

-- ---------- F04: заказ из Telegram готов → бот сам пишет клиенту и предлагает доставку ----------
create or replace function ready_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id  text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_res jsonb; r orders; v_tg text;
begin
  v_res := gemini_json($1);
  if coalesce(v_res ->> 'message', '') = '' then
    raise exception 'ИИ вернул пустое сообщение';
  end if;
  update orders set ready_message = left(v_res ->> 'message', 1000), ready_message_at = now(), client_notified = true
  where id = v_id returning * into r;
  insert into flow_log (flow, status, record_id, details)
  values ('F04', 'Успех', v_id, 'Клиент уведомлён: ' || left(v_res ->> 'message', 300));
  if r.tg_chat_id is not null then
    v_tg := '🎉 ' || (v_res ->> 'message') || E'\n\n'
         || 'Как вам удобнее получить устройство: заберёте сами (пр. Руставели 25, пн–сб 10:00–20:00) или привезти курьером?';
    insert into tg_messages (chat_id, role, text) values (r.tg_chat_id, 'bot', v_tg);
  end if;
  return v_res || jsonb_build_object('tg_chat_id', r.tg_chat_id, 'tg_text', v_tg);
exception when others then
  insert into flow_log (flow, status, record_id, details)
  values ('F04', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;

revoke execute on function tg_context(bigint, text, boolean), tg_save(text), ready_save(text), tg_visit_date() from public, anon, authenticated;
grant execute on function tg_webhook(jsonb) to anon;
grant execute on function tg_context(bigint, text, boolean), tg_save(text), ready_save(text), tg_visit_date() to service_role;
