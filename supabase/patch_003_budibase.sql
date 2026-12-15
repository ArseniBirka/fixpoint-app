-- Патч 003: поддержка приложения Budibase. Безопасно запускать повторно.
-- 1) ИИ-диагноз (F02) запускается для каждой новой заявки: по описанию, а при наличии фото — и по фото.
-- 2) Функции-кнопки для Budibase: «Диагноз ИИ» и «Вызвать курьера».

create or replace function trg_orders_biu() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' and auth.uid() is not null and not is_staff() then
    new.client_id := my_client_id();
    new.status    := 'Принят';
    new.master_id := null;
    new.discount  := 0;
  end if;
  if new.service_id is not null and (tg_op = 'INSERT' or new.service_id is distinct from old.service_id) then
    new.price := (select price from services where id = new.service_id);
  end if;
  if new.ai_diagnosis is null
     and (tg_op = 'INSERT' or (new.photo_path is not null and new.photo_path is distinct from old.photo_path))
     and exists (select 1 from flow_hooks where flow = 'F02' and enabled and url is not null) then
    new.ai_status := 'В очереди';
  end if;
  if new.status = 'Готов' and new.ready_date is null then
    new.ready_date := current_date;
  end if;
  return new;
end $$;

create or replace function trg_orders_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform fire_flow('F01', to_jsonb(new));
    if new.master_id is null then perform fire_flow('F03', to_jsonb(new)); end if;
  end if;
  if new.ai_diagnosis is null
     and (tg_op = 'INSERT' or (new.photo_path is not null and new.photo_path is distinct from old.photo_path)) then
    perform fire_flow('F02', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.status = 'Готов' and old.status <> 'Готов' then
    perform fire_flow('F04', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.discount_status = 'На согласовании' and old.discount_status <> 'На согласовании' then
    perform fire_flow('F05', to_jsonb(new));
  end if;
  return null;
end $$;

-- Подсказка для ИИ: работает и с фото, и без него
create or replace function ai_order_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'photo_path', o.photo_path,
    'prompt_json', json_escape(
      'Ты опытный мастер-диагност сервисного центра FixPoint (ремонт смартфонов, ноутбуков, планшетов). '
      || 'По описанию клиента' || case when o.photo_path is not null then ' и фотографии' else '' end
      || ' определи вероятную неисправность.' || E'\n'
      || 'Устройство: ' || d.type || ' ' || coalesce(d.brand, '') || ' ' || d.model || E'\n'
      || 'Описание клиента: ' || o.description || E'\n'
      || 'Прайс (id — услуга — тип техники — цена в лари):' || E'\n'
      || (select string_agg(s.id || ' — ' || s.name || ' — ' || s.device_type || ' — ' || s.price, E'\n' order by s.id) from services s) || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"diagnosis": "2–3 предложения на русском языке для клиента: что, вероятно, сломано и что нужно сделать", '
      || '"category": "одно из: Экран, Аккумулятор, Разъём/зарядка, Перегрев, Клавиатура, Память/SSD, Корпус/стекло, Другое", '
      || '"service_id": "id подходящей услуги из прайса (например S01) или null"}'
    )
  )
  from orders o join devices d on d.id = o.device_id
  where o.id = p_id
$$;

-- Кнопка «🤖 Диагноз ИИ» в Budibase
create or replace function ai_request(p_id text) returns text
language plpgsql security definer set search_path = public as $$
begin
  update orders set ai_status = 'В очереди', ai_diagnosis = null, ai_category = null, ai_service_id = null where id = p_id;
  perform fire_flow('F02', jsonb_build_object('id', p_id));
  return 'ok';
end $$;

-- Кнопка «🚚 Вызвать курьера» в Budibase
create or replace function courier_request(p_id text) returns text
language plpgsql security definer set search_path = public as $$
begin
  perform fire_flow('F09', jsonb_build_object('id', p_id));
  return 'ok';
end $$;

revoke execute on function ai_request(text), courier_request(text) from public, anon, authenticated;
grant execute on function ai_order_context(text) to service_role;
