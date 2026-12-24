-- Патч 032: Telegram — только для сотрудников, клиенты работают только в приложении. Безопасно запускать повторно.
-- • Бот: клиентский режим (ИИ-приёмщик, запись через бота, «режим клиента» у сотрудников) удалён.
--   Незнакомому человеку бот отвечает, что он рабочий, и даёт ссылку на приложение.
-- • Клиентам больше ничего не уходит в Telegram: статусы видны в «Моих заказах», сообщение ИИ «заказ готов» (F04)
--   и напоминание забрать заказ (F13) показываются там же. Привязка Telegram в «Профиле» удалена.
-- • Выбор «заберу сам / доставка курьером» перенесён из бота в приложение: client_delivery().
-- • Клиент сам меняет телефон и адрес в «Профиле»: client_update_profile().

-- ---------- 1. Данные клиентского Telegram ----------
do $$ begin
  if exists (select 1 from information_schema.columns where table_name = 'tg_link_codes' and column_name = 'client_id') then
    delete from tg_link_codes where client_id is not null;
  end if;
end $$;
delete from tg_messages where mode = 'client';
delete from tg_chats where chat_id::text not in (select trim(telegram_chat_id) from employees where telegram_chat_id is not null);
update tg_chats set mode = 'staff', updated_at = now() where mode <> 'staff';

drop trigger if exists orders_tg_default on orders;
drop function if exists trg_orders_tg_default();
drop function if exists client_tg_code(text);
drop function if exists status_notice(text, text);

insert into app_settings (key, value, note) values
  ('client_app_url', 'http://MacBook-Air--ArseniBirukovich.local:10000/app/default%20workspace/client',
   'Ссылка на приложение для клиентов (бот отправляет её всем, кто не сотрудник)')
on conflict (key) do nothing;

-- ---------- 2. Бот: только сотрудники ----------
create or replace function tg_mode(p_chat bigint) returns text
language sql stable security definer set search_path = public as $$
  select case when (tg_employee(p_chat)).id is not null then 'staff' else 'client' end
$$;

create or replace function tg_context_route(p_chat bigint, p_name text, p_has_text boolean, p_event text default null) returns jsonb
language plpgsql security definer set search_path = public as $function$
declare
  e employees := tg_employee(p_chat);
  v_text text; v_hist text; v_code record; v_m text[]; v_res text; v_first text;
  menu constant text := E'\n\nМеню — кнопками внизу 👇';
begin
  -- несколько сообщений подряд: отвечаем один раз, на последнее
  if p_event is not null and exists (
       select 1 from tg_messages n where n.chat_id = p_chat and n.role = 'client'
         and n.id > coalesce((select id from tg_messages where event_id = p_event), 0)) then
    return jsonb_build_object('chat_id', p_chat, 'skip', true);
  end if;
  select text into v_text from tg_messages where chat_id = p_chat and role = 'client' order by id desc limit 1;
  v_text := trim(coalesce(v_text, ''));

  -- привязка сотрудника: /code 123456
  if v_text ~* '^/code\s+\d{6}$' then
    select * into v_code from tg_link_codes where code = substring(v_text from '\d{6}') and expires_at > now() and employee_id is not null;
    if not found then
      return jsonb_build_object('chat_id', p_chat, 'keyboard', 'none', 'reply',
        'Код не найден или истёк. Получите новый в приложении: «Сотрудники» → «🔗 Код для Telegram».');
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

  -- не сотрудник: бот рабочий, клиентов отправляем в приложение
  if e.id is null then
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'none', 'reply',
      '👋 Это рабочий бот сервисного центра FixPoint — только для сотрудников.' || E'\n\n'
      || 'Клиенты записываются на ремонт и следят за заказами в приложении FixPoint'
      || coalesce(': ' || (select nullif(trim(value), '') from app_settings where key = 'client_app_url'), '') || E'\n\n'
      || 'Вы сотрудник? Получите код в приложении («Сотрудники» → «🔗 Код для Telegram») и отправьте его сюда: /code 123456');
  end if;

  if v_text in ('/staff', '/start', '👤 Режим клиента', '/client') then
    insert into tg_chats (chat_id, mode) values (p_chat, 'staff') on conflict (chat_id) do update set mode = 'staff', updated_at = now();
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu',
      'reply', '🧑‍🔧 Рабочий режим, ' || split_part(e.full_name, ' ', 1) || ' (' || e.position || ').' || menu);
  end if;

  if not p_has_text then
    return jsonb_build_object('chat_id', p_chat, 'keyboard', 'staff_menu',
      'reply', 'Я пока понимаю только текст 🙂 Напишите, пожалуйста, словами.');
  end if;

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

  -- свободный вопрос → ИИ-помощник с живыми данными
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
end $function$;

-- ---------- 3. F04 только для «Готов»: сообщение ИИ показывается в приложении ----------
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
  if tg_op = 'UPDATE' and new.status = 'Готов' and old.status is distinct from 'Готов' then
    perform fire_flow('F04', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.discount_status = 'На согласовании' and old.discount_status <> 'На согласовании' then
    perform fire_flow('F05', to_jsonb(new));
  end if;
  return null;
end $function$;

create or replace function ready_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'prompt_json', json_escape(
      'Ты администратор сервисного центра FixPoint (Тбилиси). Напиши клиенту короткое тёплое сообщение на русском языке '
      || '(3–4 предложения), что ремонт закончен. Сообщение клиент увидит в приложении FixPoint в разделе «Мои заказы».' || E'\n'
      || 'Факты заказа (используй только их):' || E'\n'
      || '- Клиент: ' || c.full_name || E'\n'
      || '- Номер заказа: ' || o.id || E'\n'
      || '- Устройство: ' || trim(coalesce(d.brand, '') || ' ' || d.model) || E'\n'
      || '- С чем обращался: ' || o.description || E'\n'
      || '- Что сделано: ' || coalesce(s.name, 'ремонт по заявке') || E'\n'
      || '- Мастер: ' || coalesce(e.full_name, 'мастер FixPoint') || E'\n'
      || '- К оплате: ' || coalesce(coalesce(nullif(o.total, 0), o.price, o.ai_price, s.price)::text || ' ₾', 'сумму назовёт мастер при выдаче')
      || case when o.discount > 0 then ' (с учётом скидки ' || o.discount || '%)' else '' end || E'\n'
      || '- Получить: забрать в сервисном центре FixPoint (пр. Руставели 25, пн–сб 10:00–20:00) или выбрать доставку курьером '
      || 'кнопкой прямо здесь, в «Моих заказах»' || E'\n'
      || 'Обратись по имени. Не придумывай гарантии, подарки, скидки, адреса и телефоны, которых нет в фактах.' || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: {"message": "текст сообщения"}'
    )
  )
  from orders o
  join clients c on c.id = o.client_id
  join devices d on d.id = o.device_id
  left join services s on s.id = o.service_id
  left join employees e on e.id = o.master_id
  where o.id = p_id
$$;

create or replace function ready_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id  text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_res jsonb;
begin
  v_res := gemini_json($1);
  if coalesce(v_res ->> 'message', '') = '' then raise exception 'ИИ вернул пустое сообщение'; end if;
  update orders set ready_message = left(v_res ->> 'message', 1000), ready_message_at = now(), client_notified = true where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F04', 'Успех', v_id, 'Сообщение показано клиенту в приложении: ' || left(v_res ->> 'message', 300));
  return v_res;
exception when others then
  insert into flow_log (flow, status, record_id, details) values ('F04', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;
revoke execute on function ready_context(text), ready_save(text) from public, anon, authenticated;
grant execute on function ready_context(text), ready_save(text) to service_role;

-- ---------- 4. F13: напоминание показывается в приложении ----------
create or replace function pickup_candidates() returns jsonb
language sql stable security definer set search_path = public as $$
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
  cross join lateral (select (current_date - coalesce((o.ready_message_at at time zone 'Asia/Tbilisi')::date, o.ready_date, o.received_at)) as days) x
  where o.status = 'Готов' and x.days >= 3 and o.delivery_choice is distinct from 'Курьер'
    and (o.pickup_reminded_at is null or o.pickup_reminded_at < now() - interval '3 days')
$$;

create or replace function pickup_digest() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'),
    'text', '📦 Не забрали технику — клиентам показано напоминание в приложении (' || count(*) || ')' || E'\n\n'
      || string_agg('• ' || o.id || ' · ' || c.full_name || coalesce(' · ' || c.phone, '') || E'\n   '
                    || trim(coalesce(d.brand, '') || ' ' || d.model) || ', ' || coalesce(o.total, o.price, 0) || ' ₾, '
                    || 'напоминание № ' || o.pickup_reminders
                    || case when o.pickup_reminders >= 2 then ' — ☎️ лучше позвонить' else '' end,
                    E'\n' order by o.pickup_reminders desc, o.id))
  from orders o join clients c on c.id = o.client_id join devices d on d.id = o.device_id
  where o.status = 'Готов' and o.pickup_reminded_at > now() - interval '1 hour'
  having count(*) > 0
$$;

-- ---------- 5. Приложение клиента: способ получения и профиль ----------
create or replace function client_delivery(p_email text, p_order text, p_choice text) returns text
language plpgsql security definer set search_path = public as $$
declare o orders; c clients; v_date date;
begin
  select * into c from clients where lower(email) = lower(trim(coalesce(p_email, ''))) order by id limit 1;
  select * into o from orders where id = upper(trim(coalesce(p_order, ''))) and client_id = c.id;
  if c.id is null or o.id is null then return 'Заказ не найден.'; end if;
  if o.status <> 'Готов' then return 'Заказ ' || o.id || ' ещё не готов — выбрать способ получения можно, когда ремонт закончится.'; end if;
  if p_choice = 'Сам' then
    if o.delivery_choice is distinct from 'Сам' then
      update orders set delivery_choice = 'Сам' where id = o.id;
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
end $$;

create or replace function client_update_profile(p_email text, p_phone text, p_address text) returns text
language plpgsql security definer set search_path = public as $$
declare v_id text; v_digits text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'); v_phone text;
begin
  select id into v_id from clients where lower(email) = lower(trim(coalesce(p_email, ''))) order by id limit 1;
  if v_id is null then return 'Сначала зарегистрируйтесь.'; end if;
  if v_digits = '' then v_phone := null;
  elsif v_digits ~ '^9955\d{8}$' then v_phone := '+995 ' || substr(v_digits, 4, 3) || ' ' || substr(v_digits, 7, 3) || ' ' || substr(v_digits, 10, 3);
  elsif v_digits ~ '^5\d{8}$' then v_phone := '+995 ' || substr(v_digits, 1, 3) || ' ' || substr(v_digits, 4, 3) || ' ' || substr(v_digits, 7, 3);
  else return '⚠️ Телефон в формате +995 5XX XXX XXX.';
  end if;
  update clients set phone = coalesce(v_phone, phone), address = coalesce(nullif(trim(coalesce(p_address, '')), ''), address) where id = v_id;
  return '✅ Данные сохранены.';
end $$;

revoke execute on function client_delivery(text, text, text), client_update_profile(text, text, text) from public, anon, authenticated;

-- ---------- 6. Ответ ИИ в боте: только режим сотрудника ----------
create or replace function tg_save(text) returns jsonb
language plpgsql security definer set search_path = public as $function$
declare
  v_chat bigint := (coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-chat-id')::bigint;
  v_event text := coalesce(nullif(coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-event-id', ''), v_chat::text);
  e employees := tg_employee(v_chat);
  v_res jsonb; v_reply text; v_act text;
begin
  if e.id is null then
    return jsonb_build_object('chat_id', v_chat, 'keyboard', 'none', 'reply', 'Этот бот — только для сотрудников FixPoint.');
  end if;
  begin
    v_res := gemini_json($1);
    v_reply := nullif(trim(v_res ->> 'reply'), '');
    if v_reply is null then raise exception 'ИИ вернул пустой ответ'; end if;
  exception when others then
    insert into flow_log (flow, status, record_id, details) values ('F10', 'Ошибка', v_event, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1000));
    return jsonb_build_object('chat_id', v_chat, 'keyboard', 'staff_menu', 'reply', 'Извините, я сейчас немного занят 🙏 Напишите ещё раз через минуту.');
  end;
  v_act := tg_staff_action(e, v_res);
  if v_act is not null then v_reply := v_act; end if;   -- при действии отвечает система: без противоречий с текстом ИИ
  insert into tg_messages (chat_id, role, text, mode) values (v_chat, 'bot', v_reply, 'staff');
  insert into flow_log (flow, status, record_id, details) values ('F10', 'Успех', v_event, 'Ответ сотруднику ' || e.full_name || ': ' || left(v_reply, 180));
  return jsonb_build_object('chat_id', v_chat, 'reply', v_reply, 'keyboard', 'staff_menu');
end $function$;

-- ---------- 7. Колонки клиентского Telegram больше не нужны ----------
alter table clients drop column if exists telegram_chat_id;
alter table orders drop column if exists tg_chat_id;
alter table tg_link_codes drop column if exists client_id;
delete from tg_link_codes where employee_id is null;

update flow_hooks set title = 'Заказ готов → сообщение клиенту в приложении (ИИ)' where flow = 'F04';
update flow_hooks set title = 'Telegram-бот для сотрудников (ИИ-помощник)' where flow = 'F10';
