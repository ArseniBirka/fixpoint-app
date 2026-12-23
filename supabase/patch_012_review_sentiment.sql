-- Патч 012: F06 «Новый отзыв → тональность ИИ». Безопасно запускать повторно.
-- Клиент оставляет отзыв → n8n отправляет его Gemini → ИИ определяет тональность, тему жалобы,
-- кратко пересказывает и готовит черновик ответа. Негативный отзыв сразу уходит директору в Telegram.

alter table reviews add column if not exists ai_topic   text;
alter table reviews add column if not exists ai_summary text;
alter table reviews add column if not exists ai_reply   text;
alter table reviews add column if not exists ai_status  text;
alter table reviews drop constraint if exists reviews_ai_sentiment_chk;
alter table reviews add constraint reviews_ai_sentiment_chk
  check (ai_sentiment is null or ai_sentiment in ('Позитивный','Нейтральный','Негативный'));

-- ---------- Шаг 1 в n8n: отзыв + подсказка ----------
create or replace function review_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', r.id,
    'prompt_json', json_escape(
      'Ты руководитель клиентского сервиса в сервисном центре FixPoint (ремонт смартфонов, ноутбуков, планшетов). '
      || 'Проанализируй отзыв клиента.' || E'\n'
      || 'Оценка: ' || r.rating || ' из 5' || E'\n'
      || 'Текст отзыва: ' || coalesce(nullif(trim(r.text), ''), '(без текста)') || E'\n'
      || 'Заказ: ' || o.id || ', ' || trim(coalesce(d.brand, '') || ' ' || d.model) || ', ' || coalesce(s.name, 'ремонт')
      || ', мастер ' || coalesce(e.full_name, '—') || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"sentiment": "одно из: Позитивный, Нейтральный, Негативный (учитывай и оценку, и текст)", '
      || '"topic": "одно из: Качество ремонта, Сроки, Цена, Вежливость, Курьер, Другое", '
      || '"summary": "суть отзыва одним предложением на русском", '
      || '"reply": "короткий вежливый ответ клиенту от имени FixPoint на русском (2–3 предложения), без обещаний скидок и компенсаций"}'
    )
  )
  from reviews r
  join orders o on o.id = r.order_id
  join devices d on d.id = o.device_id
  left join services s on s.id = o.service_id
  left join employees e on e.id = o.master_id
  where r.id = p_id
$$;

-- ---------- Шаг 2 в n8n: сохранить разбор; для негатива вернуть текст для Telegram ----------
create or replace function review_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id  text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-review-id';
  v_res jsonb; v_sent text; r record;
begin
  v_res := gemini_json($1);
  v_sent := v_res ->> 'sentiment';
  if v_sent not in ('Позитивный','Нейтральный','Негативный') then
    raise exception 'ИИ вернул неизвестную тональность: %', coalesce(v_sent, 'пусто');
  end if;
  update reviews set ai_sentiment = v_sent, ai_topic = left(v_res ->> 'topic', 50),
         ai_summary = left(v_res ->> 'summary', 500), ai_reply = left(v_res ->> 'reply', 1000), ai_status = 'Готово'
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F06', 'Успех', v_id, v_sent || ' · ' || coalesce(v_res ->> 'topic', '') || ': ' || coalesce(v_res ->> 'summary', ''));

  if v_sent <> 'Негативный' then
    return jsonb_build_object('alert', false, 'sentiment', v_sent);
  end if;
  select rv.rating, rv.text, o.id as order_id, c.full_name, c.phone, e.full_name as master into r
  from reviews rv join orders o on o.id = rv.order_id join clients c on c.id = o.client_id
  left join employees e on e.id = o.master_id where rv.id = v_id;
  return jsonb_build_object(
    'alert', true, 'sentiment', v_sent,
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'),
    'text', '⚠️ Негативный отзыв ' || v_id || ' · ' || repeat('★', r.rating) || repeat('☆', 5 - r.rating) || E'\n'
      || '👤 ' || r.full_name || coalesce(' · ' || r.phone, '') || ' · заказ ' || r.order_id || E'\n'
      || '🔧 Мастер: ' || coalesce(r.master, '—') || E'\n'
      || '💬 «' || coalesce(nullif(trim(r.text), ''), 'без текста') || '»' || E'\n'
      || '🤖 Тема: ' || coalesce(v_res ->> 'topic', '—') || '. ' || coalesce(v_res ->> 'summary', '') || E'\n'
      || '✍️ Черновик ответа клиенту: ' || coalesce(v_res ->> 'reply', '—'));
exception when others then
  update reviews set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F06', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('alert', false, 'error', sqlerrm);
end $$;

revoke execute on function review_context(text), review_save(text) from public, anon, authenticated;
grant execute on function review_context(text), review_save(text) to service_role;
