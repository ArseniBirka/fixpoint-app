-- Патч 002: функции для ИИ-flow в Make (F02 «Фото поломки → диагноз ИИ»).
-- Безопасно запускать повторно. Вызывает их только Make по секретному ключу (service_role / sb_secret).

-- Права для серверного ключа (новые проекты Supabase не выдают их автоматически)
grant usage on schema public to service_role;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- Экранирование текста для вставки внутрь JSON-строки
create or replace function json_escape(t text) returns text
language sql immutable as $$
  select substr(to_json(coalesce(t, ''))::text, 2, length(to_json(coalesce(t, ''))::text) - 2)
$$;

-- Шаг flow: данные заказа + готовая подсказка для Gemini (уже экранированная для JSON)
create or replace function ai_order_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'photo_path', o.photo_path,
    'prompt_json', json_escape(
      'Ты опытный мастер-диагност сервисного центра FixPoint (ремонт смартфонов, ноутбуков, планшетов). '
      || 'Посмотри на фото и описание клиента и определи вероятную неисправность.' || E'\n'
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

-- Шаг flow: принять ответ Gemini целиком (сырой текст), разобрать и записать в заказ.
-- Номер заказа приходит в заголовке x-order-id. Ошибки тоже пишутся в журнал.
create or replace function ai_save_diagnosis(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id   text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_txt  text;
  v_res  jsonb;
begin
  v_txt := ($1::jsonb) #>> '{candidates,0,content,parts,0,text}';
  v_txt := regexp_replace(trim(v_txt), '^```(json)?|```$', '', 'g');
  v_res := v_txt::jsonb;
  update orders set
    ai_diagnosis  = v_res ->> 'diagnosis',
    ai_category   = v_res ->> 'category',
    ai_service_id = (select id from services where id = v_res ->> 'service_id'),
    ai_status     = 'Готово'
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Успех', v_id, coalesce(v_res ->> 'category', '') || ': ' || left(coalesce(v_res ->> 'diagnosis', ''), 300));
  return v_res;
exception when others then
  update orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 300));
  return jsonb_build_object('error', sqlerrm);
end $$;

revoke execute on function ai_order_context(text) from public, anon, authenticated;
revoke execute on function ai_save_diagnosis(text) from public, anon, authenticated;
grant execute on function ai_order_context(text), ai_save_diagnosis(text), json_escape(text) to service_role;
