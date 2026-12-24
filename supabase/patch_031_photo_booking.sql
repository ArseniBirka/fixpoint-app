-- Патч 031: запись на ремонт одной формой с фото; ИИ уточняет модель устройства. Безопасно запускать повторно.
-- • client_book(): клиент в «Моих устройствах» указывает устройство, фото и проблему — создаются устройство (или берётся
--   уже существующее) и заказ. Фото хранится в Budibase, в базу пишется ссылка на него (только вида /files/signed/…).
-- • F02: по описанию и фото ИИ не только ставит диагноз, но и определяет бренд и модель; если клиент написал
--   модель с ошибкой или по-русски («айфон 13»), название устройства исправляется (при уверенности ИИ от 70%).

alter table devices add column if not exists ai_model_note text;

create or replace function photo_mime(p text) returns text
language sql immutable as $$
  select case
    when lower(split_part(coalesce(p, ''), '?', 1)) ~ '\.png$'  then 'image/png'
    when lower(split_part(coalesce(p, ''), '?', 1)) ~ '\.webp$' then 'image/webp'
    when lower(split_part(coalesce(p, ''), '?', 1)) ~ '\.hei[cf]$' then 'image/heic'
    else 'image/jpeg' end
$$;

create or replace function ai_order_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'photo_path', o.photo_path,
    'photo_mime', photo_mime(o.photo_path),
    'prompt_json', json_escape(
      'Ты опытный мастер-диагност сервисного центра FixPoint (ремонт смартфонов, ноутбуков, планшетов). '
      || 'По описанию клиента' || case when o.photo_path is not null then ' и фотографии' else '' end
      || ' определи вероятную неисправность.' || E'\n'
      || 'Устройство со слов клиента: ' || d.type || ' ' || coalesce(d.brand, '') || ' ' || d.model || E'\n'
      || 'Клиент мог написать бренд или модель с ошибкой, по-русски или неполно (например «айфон 13», «самсунг а52»). '
      || case when o.photo_path is not null
              then 'По фотографии определи, какое устройство на ней (тип, бренд, модель); если модель на фото не видна — опирайся на слова клиента. '
              else 'Приведи название к официальному виду производителя. ' end
      || 'Не выдумывай несуществующие модели.' || E'\n'
      || 'Описание клиента: ' || o.description || E'\n'
      || 'Прайс (id — услуга — тип техники — цена в лари):' || E'\n'
      || (select string_agg(s.id || ' — ' || s.name || ' — ' || s.device_type || ' — ' || s.price, E'\n' order by s.id) from services s) || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"diagnosis": "2–3 предложения на русском языке для мастера: что, вероятно, сломано и что нужно сделать", '
      || '"category": "одно из: Экран, Аккумулятор, Разъём/зарядка, Перегрев, Клавиатура, Память/SSD, Корпус/стекло, Другое", '
      || '"service_id": "id подходящей услуги из прайса (например S01) или null", '
      || '"urgency": "Срочная, если устройство не включается, залито жидкостью или клиент просит срочно, иначе Обычная", '
      || '"device_type": "Смартфон, Ноутбук или Планшет", '
      || '"device_brand": "официальное название бренда латиницей (Apple, Samsung, Xiaomi, Lenovo …)", '
      || '"device_model": "официальное название модели без бренда, как пишет производитель (например iPhone 13, Galaxy A52)", '
      || '"model_confidence": "число от 0 до 1 — насколько ты уверен в бренде и модели", '
      || '"message": "короткое вежливое сообщение клиенту на русском (1–2 предложения): что, вероятно, случилось. '
      || 'Не называй цены и сроки, не обещай скидок, подарков, гарантий и бесплатных услуг (диагностика платная по прайсу), '
      || 'не приглашай прийти — клиент уже оставил заявку"}'
    )
  )
  from orders o join devices d on d.id = o.device_id
  where o.id = p_id
$$;

-- Исправление названия устройства по ответу ИИ
create or replace function ai_fix_device(p_order text, v_res jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  d devices;
  nb text := nullif(trim(v_res ->> 'device_brand'), '');
  nm text := nullif(trim(v_res ->> 'device_model'), '');
  nt text := nullif(trim(v_res ->> 'device_type'), '');
  conf numeric := case when (v_res ->> 'model_confidence') ~ '^[0-9]+([.,][0-9]+)?$'
                       then replace(v_res ->> 'model_confidence', ',', '.')::numeric else 0 end;
  v_old text; v_new text;
begin
  if conf > 1 then conf := conf / 100; end if;
  select dv.* into d from devices dv join orders o on o.device_id = dv.id where o.id = p_order;
  if d.id is null or nm is null or conf < 0.7 then return; end if;
  if nb is not null and lower(nm) like lower(nb) || ' %' then nm := trim(substr(nm, length(nb) + 1)); end if;
  if nt not in ('Смартфон', 'Ноутбук', 'Планшет') then nt := d.type; end if;
  v_old := trim(coalesce(d.brand, '') || ' ' || d.model);
  v_new := trim(coalesce(nb, d.brand, '') || ' ' || nm);
  if lower(v_old) = lower(v_new) and nt = d.type then return; end if;
  update devices set brand = coalesce(nb, brand), model = nm, type = nt,
         ai_model_note = 'По фото: «' || v_old || '» → «' || v_new || '» (уверенность ' || round(conf * 100) || '%)'
   where id = d.id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Успех', d.id, 'Модель уточнена ИИ: «' || v_old || '» → «' || v_new || '»');
exception when others then
  insert into flow_log (flow, status, record_id, details) values ('F02', 'Ошибка', p_order, 'Уточнение модели: ' || sqlerrm);
end $$;

create or replace function ai_save_diagnosis(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id  text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_res jsonb;
begin
  v_res := gemini_json($1);
  if coalesce(v_res ->> 'diagnosis', '') = '' then
    raise exception 'ИИ вернул пустой диагноз';
  end if;
  update orders set
    ai_diagnosis   = v_res ->> 'diagnosis',
    ai_category    = v_res ->> 'category',
    ai_service_id  = (select id from services where id = v_res ->> 'service_id'),
    ai_urgency     = case when v_res ->> 'urgency' in ('Обычная','Срочная') then v_res ->> 'urgency' else 'Обычная' end,
    ai_message     = left(v_res ->> 'message', 500),
    ai_status      = 'Готово',
    ai_accepted_at = null,
    ai_verdict     = null
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Успех', v_id, coalesce(v_res ->> 'category', '') || ': ' || left(v_res ->> 'diagnosis', 300));
  perform ai_fix_device(v_id, v_res);
  perform ai_plan(v_id);
  return v_res;
exception when others then
  update orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;

-- Запись на ремонт из «Моих устройств»: устройство + заказ одним действием
create or replace function client_book(p_email text, p_type text, p_brand text, p_model text,
                                       p_serial text, p_desc text, p_photo text) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_client text; v_dev text; v_order text;
  v_brand  text := nullif(trim(coalesce(p_brand, '')), '');
  v_model  text := nullif(trim(coalesce(p_model, '')), '');
  v_serial text := nullif(trim(coalesce(p_serial, '')), '');
  v_photo  text := case when p_photo ~ '^/files/signed/' then left(p_photo, 2000) end;
begin
  select id into v_client from clients where lower(email) = lower(trim(p_email)) order by id limit 1;
  if v_client is null then raise exception 'Профиль клиента не найден'; end if;
  if p_type not in ('Смартфон', 'Ноутбук', 'Планшет') then raise exception 'Выберите тип устройства'; end if;
  if v_model is null then raise exception 'Укажите модель устройства'; end if;
  if coalesce(trim(p_desc), '') = '' then raise exception 'Опишите проблему'; end if;

  select id into v_dev from devices
   where client_id = v_client
     and ((v_serial is not null and serial_imei = v_serial)
          or (type = p_type and lower(coalesce(brand, '')) = lower(coalesce(v_brand, '')) and lower(model) = lower(v_model)))
   order by id limit 1;
  if v_dev is null then
    insert into devices (client_id, type, brand, model, serial_imei, photo_path)
    values (v_client, p_type, v_brand, v_model, v_serial, v_photo) returning id into v_dev;
  elsif v_photo is not null then
    update devices set photo_path = v_photo where id = v_dev;
  end if;

  insert into orders (client_id, device_id, description, photo_path)
  values (v_client, v_dev, left(trim(p_desc), 2000), v_photo) returning id into v_order;
  return v_order;
end $$;

revoke execute on function client_book(text, text, text, text, text, text, text), ai_fix_device(text, jsonb) from public, anon, authenticated;
revoke execute on function ai_save_diagnosis(text) from public, anon, authenticated;
grant execute on function ai_save_diagnosis(text) to service_role;
