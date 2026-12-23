-- Патч 024: Telegram-бот — точнее приём заявок. Безопасно запускать повторно.
-- • Несколько сообщений подряд → один ответ на все (раньше бот отвечал на каждое и мог перепутать услугу).
-- • Услуга выбирается по явным правилам «проблема + тип устройства».
-- • Несуществующая модель (Samsung S51 Ultra) → бот переспрашивает и предлагает реальные; если клиент не знает — пометка «уточнить при приёмке».
-- • Бот не выдумывает номер заявки; грузинский номер без кода приводится к +995.

alter table tg_messages add column if not exists event_id text;
create index if not exists tg_messages_chat_idx on tg_messages (chat_id, id);
drop function if exists tg_context(bigint, text, boolean);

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
  insert into tg_messages (chat_id, role, text, mode, event_id) values (v_chat, 'client', coalesce(v_text, '[фото/стикер/файл без текста]'), tg_mode(v_chat), 'TG' || ($1 ->> 'update_id'));
  perform fire_flow('F10', jsonb_build_object('id', 'TG' || ($1 ->> 'update_id'), 'chat_id', v_chat,
                                              'name', m -> 'from' ->> 'first_name', 'has_text', v_text is not null));
  return jsonb_build_object('ok', true);
end $$;

create or replace function tg_context(p_chat bigint, p_name text, p_has_text boolean, p_event text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  e employees := tg_employee(p_chat);
  v_mode text := tg_mode(p_chat);
  v_text text; v_hist text; v_orders text; v_prices text; v_addr text; v_code record; v_m text[]; v_res text; v_first text;
  menu constant text := E'\n\nМеню — кнопками внизу 👇';
begin
  -- клиент прислал несколько сообщений подряд: отвечаем один раз, на последнее (с учётом всех предыдущих)
  if p_event is not null and exists (
       select 1 from tg_messages n where n.chat_id = p_chat and n.role = 'client'
         and n.id > coalesce((select id from tg_messages where event_id = p_event), 0)) then
    return jsonb_build_object('chat_id', p_chat, 'skip', true);
  end if;
  select text into v_text from tg_messages where chat_id = p_chat and role = 'client' order by id desc limit 1;
  v_text := trim(coalesce(v_text, ''));

  -- привязка сотрудника: /code 123456
  if v_text ~* '^/code\s+\d{6}$' then
    select * into v_code from tg_link_codes where code = substring(v_text from '\d{6}') and expires_at > now();
    if not found then
      return jsonb_build_object('chat_id', p_chat, 'keyboard', 'none', 'reply', 'Код не найден или истёк. Получите новый в приложении: «Сотрудники» → «🔗 Код для Telegram».');
    end if;
    update employees set telegram_chat_id = null where trim(telegram_chat_id) = p_chat::text and id <> v_code.employee_id;
    update employees set telegram_chat_id = p_chat::text where id = v_code.employee_id returning * into e;
    delete from tg_link_codes where code = v_code.code;
    insert into tg_chats (chat_id, mode) values (p_chat, 'staff') on conflict (chat_id) do update set mode = 'staff', updated_at = now();
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', e.id, 'Telegram привязан к сотруднику ' || e.full_name);
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu',
      'reply', '✅ Готово, ' || e.full_name || ' (' || e.position || ')! Теперь этот чат — рабочий: сюда будут приходить ваши уведомления, '
               || 'а меня можно спрашивать о заказах, складе и скидках.' || menu);
  end if;

  -- переключение режимов (только для сотрудников)
  if e.id is not null and v_text in ('/staff', '/start') and (v_text = '/staff' or v_mode = 'staff') then
    insert into tg_chats (chat_id, mode) values (p_chat, 'staff') on conflict (chat_id) do update set mode = 'staff', updated_at = now();
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu',
      'reply', '🧑‍🔧 Рабочий режим, ' || split_part(e.full_name, ' ', 1) || ' (' || e.position || ').' || menu);
  end if;
  if e.id is not null and v_mode = 'staff' and v_text in ('👤 Режим клиента', '/client') then
    insert into tg_chats (chat_id, mode) values (p_chat, 'client') on conflict (chat_id) do update set mode = 'client', updated_at = now();
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'none',
      'reply', '👤 Включён режим клиента — я отвечаю так, как ответил бы клиенту. Вернуться в рабочий режим: /staff');
  end if;

  if not p_has_text then
    return jsonb_build_object('chat_id', p_chat, 'keyboard', case when v_mode = 'staff' then 'staff_menu' else 'none' end,
      'reply', 'Я пока понимаю только текст 🙂 Напишите, пожалуйста, словами.');
  end if;

  -- ===================== РЕЖИМ СОТРУДНИКА =====================
  if v_mode = 'staff' then
    if v_text in ('📋 Заказы сегодня', '⬅️ Меню') then
      return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu', 'reply', tg_staff_orders(e));
    elsif v_text = '💸 Скидки на согласовании' then
      select string_agg(E'\n\n• ' || o.id || ' · ' || c.full_name || ' · скидка ' || o.discount || '% (' || coalesce(o.price, 0) || ' → '
                        || round(coalesce(o.price, 0) * (1 - o.discount / 100.0), 2) || ' ₾)' || E'\n  🤖 ' || coalesce(o.discount_ai_advice, 'рекомендация готовится'),
                        '' order by o.discount_requested_at), min(o.id)
        into v_res, v_first
      from orders o join clients c on c.id = o.client_id where o.discount_status = 'На согласовании';
      if v_res is null then
        return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu', 'reply', '✅ Скидок на согласовании нет.');
      end if;
      return jsonb_build_object('chat_id', p_chat, 'reply', '💸 Скидки на согласовании:' || v_res
          || case when e.position = 'Директор' then E'\n\nРешение по ' || v_first || ' — кнопками ниже.' else E'\n\nРешает директор.' end,
        'keyboard', case when e.position = 'Директор' then 'discount' else 'staff_menu' end, 'kb_order', v_first);
    elsif v_text = '📦 Склад' then
      return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu', 'reply',
        '📦 Мало на складе:' || coalesce((select string_agg(E'\n• ' || name || coalesce(' (' || for_model || ')', '') || ': ' || qty || ' шт. при минимуме ' || min_qty, '' order by name)
                                          from parts where qty < min_qty), E'\nвсё в норме')
        || E'\n\n📨 Открытые заявки поставщикам:' || coalesce((select string_agg(E'\n• ' || z.id || ' · ' || p.name || ' · ' || z.qty || ' шт. · ' || z.status, '' order by z.id)
                                                            from purchase_orders z join parts p on p.id = z.part_id where z.status in ('Новая','Отправлена')), E'\nнет'));
    elsif v_text = '📊 Отчёт за день' then
      return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu', 'reply', '📊 ' || daily_report_request() || '.');
    end if;

    -- кнопки решения по скидке: «✅ Одобрить R007» / «✖ Отклонить R007»
    v_m := regexp_match(v_text, '^(✅ Одобрить|✖ Отклонить)\s+(R\d+)$');
    if v_m is not null then
      if e.position <> 'Директор' then
        return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu', 'reply', '⛔ Решения по скидкам принимает только директор.');
      end if;
      v_res := discount_decide(v_m[2], case when v_m[1] like '✅%' then 'Одобрено' else 'Отклонено' end);
      select min(id) into v_first from orders where discount_status = 'На согласовании';
      return jsonb_build_object('chat_id', p_chat, 'reply', '👌 ' || v_res
          || case when v_first is not null then E'\n\nЕщё ждёт решения: ' || v_first || ' — кнопки ниже.' else '' end,
        'keyboard', case when v_first is not null then 'discount' else 'staff_menu' end, 'kb_order', v_first);
    end if;

    -- свободный вопрос → ИИ с живыми данными
    select string_agg(case role when 'client' then 'Сотрудник: ' else 'Бот: ' end || text, E'\n' order by id) into v_hist
    from (select * from tg_messages where chat_id = p_chat and mode = 'staff' order by id desc limit 12) x;
    return jsonb_build_object('chat_id', p_chat, 'reply', null, 'prompt_json', json_escape(
      'Ты рабочий ИИ-помощник сотрудников сервисного центра FixPoint. Пишет: ' || e.full_name || ', должность ' || e.position
      || coalesce(', специализация ' || nullif(e.specialization, '—'), '') || '.' || E'\n'
      || 'Данные на сейчас:' || E'\n' || tg_staff_orders(e) || E'\n'
      || 'Все незакрытые заказы: ' || coalesce((select string_agg(o.id || ' ' || o.status || ' ' || trim(coalesce(d.brand,'') || ' ' || d.model) || ' мастер ' || coalesce(o.master_id, '—')
                                                     || coalesce(' клиент ' || c.full_name, '') || coalesce(' ' || coalesce(o.total, o.price) || '₾', ''), '; ' order by o.id)
                                     from orders o join devices d on d.id = o.device_id join clients c on c.id = o.client_id where o.status <> 'Выдан'), 'нет') || E'\n'
      || 'Мастера: ' || (select string_agg(id || ' ' || full_name || ' (' || coalesce(specialization, '') || ')', '; ') from employees where position = 'Мастер' and active) || E'\n'
      || 'Склад (мало): ' || coalesce((select string_agg(id || ' ' || name || ' ' || qty || ' шт.', '; ') from parts where qty < min_qty), 'всё в норме') || E'\n'
      || 'Заявки поставщикам: ' || coalesce((select string_agg(id || ' ' || status || ' ' || qty || ' шт.', '; ') from purchase_orders where status in ('Новая','Отправлена')), 'нет') || E'\n'
      || 'Скидки на согласовании: ' || coalesce((select string_agg(id || ' ' || discount || '%', '; ') from orders where discount_status = 'На согласовании'), 'нет') || E'\n'
      || 'Переписка:' || E'\n' || coalesce(v_hist, '') || E'\n\n'
      || 'Отвечай коротко и по делу, только по этим данным. Если сотрудник просит действие — верни его в action: '
      || 'set_status (сменить статус заказа: Диагностика, Ремонт, Готов или Выдан), po_sent / po_received (заявка поставщику отправлена / получена), '
      || 'discount_approve / discount_reject (решение по скидке). Права проверит система. '
      || 'Ответь строго JSON-объектом без пояснений: {"reply": "ответ", "action": "none|set_status|po_sent|po_received|discount_approve|discount_reject", '
      || '"order_id": "R…", "status": "…", "po_id": "Z…"}'));
  end if;

  -- ===================== РЕЖИМ КЛИЕНТА =====================
  select string_agg(case role when 'client' then 'Клиент: ' else 'Бот: ' end || text, E'\n' order by id) into v_hist
  from (select * from tg_messages where chat_id = p_chat and mode = 'client' order by id desc limit 14) x;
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
    || 'Адрес: Тбилиси, пр. Руставели 25. Часы работы: пн–сб 10:00–20:00. Есть курьер: может забрать и привезти технику.' || E'\n'
    || 'Прайс-лист:' || E'\n' || v_prices || E'\n'
    || 'Незакрытые заказы этого клиента: ' || coalesce(E'\n' || v_orders, 'нет') || E'\n'
    || 'Известный адрес клиента: ' || coalesce(v_addr, 'нет') || E'\n'
    || 'Имя клиента в Telegram: ' || coalesce(p_name, 'неизвестно') || E'\n'
    || 'Переписка (последнее сообщение — внизу):' || E'\n' || coalesce(v_hist, '') || E'\n\n'
    || 'Правила: отвечай коротко (до 4 предложений) на языке клиента. Если клиент прислал несколько сообщений подряд — ответь на все одним ответом. '
    || 'Услугу выбирай строго по сути проблемы И типу устройства: разбит/не работает экран, дисплей, стекло телефона → «Замена экрана (Смартфон)»; '
    || 'стекло планшета → «Замена стекла (Планшет)»; не заряжается/разъём → «Замена разъёма зарядки»; быстро садится/вздулась батарея → «Замена аккумулятора»; '
    || 'греется/шумит ноутбук → «Чистка и замена термопасты»; клавиши → «Замена клавиатуры»; тормозит/мало места → «Установка SSD»; '
    || 'если не подходит ничего — «Диагностика». Цену бери только из прайса («ориентировочно, точно — после диагностики»). '
    || 'Модель проверяй по своим знаниям: если такой модели не существует или в названии явная опечатка (например «Samsung S51 Ultra», '
    || '«iPhone 19», «sink pad» вместо ThinkPad) — вежливо переспроси и предложи 2–3 похожие реальные модели (например Galaxy S21 Ultra, S24 Ultra, S25 Ultra); '
    || 'если клиент не знает или настаивает — прими как есть и поставь model_ok = false (мастер уточнит при приёмке). '
    || 'Никогда не называй номер заявки сам — его сообщит система после оформления. '
    || 'Не обещай скидок, подарков и бесплатных услуг; о статусе — только по списку заказов. '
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
    || '"delivery": "self|courier", "address": "", "model_ok": true}, "order_id": "номер готового заказа для courier_return/self_pickup", "address": "адрес для courier_return"}'
  ));
end $$;

create or replace function tg_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_chat bigint := (coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-chat-id')::bigint;
  v_mode text := tg_mode(v_chat); e employees := tg_employee(v_chat);
  v_res jsonb; o jsonb; v_reply text; v_kb text; v_client text; v_device text; v_order text; v_phone text;
  v_addr text; v_visit text; r orders; v_act text;
begin
  begin
    v_res := gemini_json($1);
    v_reply := nullif(trim(v_res ->> 'reply'), '');
    if v_reply is null then raise exception 'ИИ вернул пустой ответ'; end if;
  exception when others then
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Ошибка', v_chat::text, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1000));
    return jsonb_build_object('chat_id', v_chat, 'keyboard', case when v_mode = 'staff' then 'staff_menu' else 'none' end,
      'reply', 'Извините, я сейчас немного занят 🙏 Напишите ещё раз через минуту.');
  end;

  -- ===== режим сотрудника =====
  if v_mode = 'staff' then
    v_act := tg_staff_action(e, v_res);
    if v_act is not null then v_reply := v_reply || E'\n\n' || v_act; end if;
    insert into tg_messages (chat_id, role, text, mode) values (v_chat, 'bot', v_reply, 'staff');
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_chat::text, 'Ответ сотруднику ' || e.full_name || ': ' || left(v_reply, 180));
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
  insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_chat::text, 'Ответ клиенту [' || v_kb || ']: ' || left(v_reply, 200));
  return jsonb_build_object('chat_id', v_chat, 'reply', v_reply, 'keyboard', v_kb, 'order_id', v_order);
end $$;

revoke execute on function tg_context(bigint, text, boolean, text), tg_save(text) from public, anon, authenticated;
grant execute on function tg_webhook(jsonb) to anon;
grant execute on function tg_context(bigint, text, boolean, text), tg_save(text) to service_role;

-- исправляем R011: номер с кодом страны и пометка про модель
update clients set phone = '+995' || phone where id = 'C011' and phone ~ '^5\d{8}$';
update orders set description = description || ' [модель уточнить при приёмке]' where id = 'R011' and description not like '%уточнить%';
