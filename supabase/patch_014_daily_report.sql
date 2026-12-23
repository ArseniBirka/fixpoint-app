-- Патч 014: F12 «Ежедневный отчёт директору». Безопасно запускать повторно.
-- Каждый вечер (и по кнопке «Отчёт сейчас») n8n берёт показатели дня из базы, Gemini пишет
-- короткие выводы и советы, отчёт сохраняется в daily_reports и уходит директору в Telegram.

create table if not exists daily_reports (
  id          bigint generated always as identity primary key,
  report_date date not null,
  stats       jsonb not null,
  ai_summary  text,
  text        text,
  created_at  timestamptz not null default now()
);
alter table daily_reports enable row level security;

-- ---------- Показатели дня (по времени Тбилиси) ----------
create or replace function daily_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_day date := (now() at time zone 'Asia/Tbilisi')::date; s jsonb;
begin
  select jsonb_build_object(
    'date', to_char(v_day, 'DD.MM.YYYY'),
    'new_orders', (select count(*) from orders where (coalesce(created_at, received_at::timestamptz) at time zone 'Asia/Tbilisi')::date = v_day),
    'urgent_new', (select count(*) from orders where (coalesce(created_at, received_at::timestamptz) at time zone 'Asia/Tbilisi')::date = v_day and urgency = 'Срочная'),
    'ready_today', (select count(*) from orders where (ready_message_at at time zone 'Asia/Tbilisi')::date = v_day),
    'ready_today_sum', (select coalesce(sum(coalesce(total, price)), 0) from orders where (ready_message_at at time zone 'Asia/Tbilisi')::date = v_day),
    'open_by_status', (select coalesce(jsonb_object_agg(status, n), '{}'::jsonb) from
                        (select status, count(*) n from orders where status not in ('Выдан') group by status) x),
    'waiting_pickup', (select count(*) from orders where status = 'Готов'),
    'masters_load', (select coalesce(jsonb_object_agg(full_name, n), '{}'::jsonb) from
                      (select e.full_name, count(o.id) n from employees e
                       left join orders o on o.master_id = e.id and o.status not in ('Готов','Выдан')
                       where e.position = 'Мастер' and e.active group by e.full_name) x),
    'ai_diagnoses_today', (select count(*) from flow_log where flow = 'F02' and status = 'Успех'
                           and (created_at at time zone 'Asia/Tbilisi')::date = v_day),
    'ai_accuracy_pct', (select accuracy_pct from v_ai_kpi),
    'reviews_today', (select count(*) from reviews where created_at = v_day),
    'avg_rating_today', (select round(avg(rating), 1) from reviews where created_at = v_day),
    'negative_reviews_today', (select count(*) from reviews where created_at = v_day and ai_sentiment = 'Негативный'),
    'low_stock', (select coalesce(jsonb_agg(name || ' (' || qty || ' шт.)'), '[]'::jsonb) from parts where qty < min_qty),
    'open_purchase_orders', (select count(*) from purchase_orders where status in ('Новая','Отправлена')),
    'flow_errors_today', (select count(*) from flow_log where status = 'Ошибка' and (created_at at time zone 'Asia/Tbilisi')::date = v_day)
  ) into s;
  return s;
end $$;

-- ---------- Шаг 1 в n8n: показатели + подсказка ----------
create or replace function daily_context() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'stats', daily_stats(),
    'prompt_json', json_escape(
      'Ты аналитик сервисного центра FixPoint (Тбилиси, ремонт смартфонов, ноутбуков и планшетов). '
      || 'Вот показатели за сегодня в JSON:' || E'\n' || daily_stats()::text || E'\n'
      || 'Напиши директору короткие выводы на русском: что хорошо, что тревожит, и 1–2 конкретных совета на завтра '
      || '(например, перераспределить заказы между мастерами, дозаказать запчасти, позвонить клиентам, которые не забрали технику). '
      || 'Опирайся только на эти цифры, ничего не выдумывай. '
      || 'Ответь строго JSON-объектом без пояснений: {"summary": "2–3 предложения", "advice": ["совет 1", "совет 2"]}'
    )
  )
$$;

-- ---------- Шаг 2 в n8n: сохранить отчёт и вернуть текст для Telegram ----------
create or replace function daily_report_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s jsonb := daily_stats(); v_res jsonb; v_ai text; v_text text; v_adv text;
begin
  begin
    v_res := gemini_json($1);
    select string_agg('• ' || a, E'\n') into v_adv from jsonb_array_elements_text(coalesce(v_res -> 'advice', '[]'::jsonb)) a;
    v_ai := coalesce(v_res ->> 'summary', '') || coalesce(E'\n' || v_adv, '');
  exception when others then
    v_ai := 'Выводы ИИ сегодня недоступны (' || left(sqlerrm, 120) || ').';
    insert into flow_log (flow, status, record_id, details) values ('F12', 'Ошибка', s ->> 'date', sqlerrm);
  end;

  v_text := '📊 Отчёт FixPoint за ' || (s ->> 'date') || E'\n\n'
    || '🆕 Новых заказов: ' || (s ->> 'new_orders') || case when (s ->> 'urgent_new')::int > 0 then ' (срочных: ' || (s ->> 'urgent_new') || ')' else '' end || E'\n'
    || '✅ Готово сегодня: ' || (s ->> 'ready_today') || ' на ' || (s ->> 'ready_today_sum') || ' ₾' || E'\n'
    || '📦 Ждут выдачи: ' || (s ->> 'waiting_pickup') || E'\n'
    || '🔧 В работе: ' || coalesce((select string_agg(key || ' ' || value, ', ') from jsonb_each_text(s -> 'open_by_status') where key <> 'Готов'), '—') || E'\n'
    || '👷 Загрузка мастеров: ' || coalesce((select string_agg(key || ' — ' || value, ', ') from jsonb_each_text(s -> 'masters_load')), '—') || E'\n'
    || '🤖 Диагнозов ИИ: ' || (s ->> 'ai_diagnoses_today') || coalesce(', точность ' || (s ->> 'ai_accuracy_pct') || '%', '') || E'\n'
    || '⭐ Отзывов: ' || (s ->> 'reviews_today') || coalesce(', средняя ' || (s ->> 'avg_rating_today'), '')
    || case when (s ->> 'negative_reviews_today')::int > 0 then ', негативных: ' || (s ->> 'negative_reviews_today') else '' end || E'\n'
    || '🧰 Мало на складе: ' || coalesce((select string_agg(x, ', ') from jsonb_array_elements_text(s -> 'low_stock') x), 'всё в норме')
    || case when (s ->> 'open_purchase_orders')::int > 0 then ' (открытых заявок поставщикам: ' || (s ->> 'open_purchase_orders') || ')' else '' end || E'\n'
    || case when (s ->> 'flow_errors_today')::int > 0 then '⚠️ Ошибок автоматизаций: ' || (s ->> 'flow_errors_today') || E'\n' else '' end
    || E'\n🧠 Выводы ИИ:\n' || v_ai;

  insert into daily_reports (report_date, stats, ai_summary, text)
  values ((now() at time zone 'Asia/Tbilisi')::date, s, v_ai, v_text);
  insert into flow_log (flow, status, record_id, details) values ('F12', 'Успех', s ->> 'date', 'Отчёт за день сформирован');
  return jsonb_build_object('text', v_text,
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'));
end $$;

-- ---------- Кнопка «📊 Отчёт сейчас» в Budibase ----------
create or replace function daily_report_request() returns text
language plpgsql security definer set search_path = public as $$
begin
  perform fire_flow('F12', jsonb_build_object('id', to_char((now() at time zone 'Asia/Tbilisi')::date, 'DD.MM.YYYY')));
  return 'Отчёт формируется — придёт в Telegram в течение минуты';
end $$;

revoke execute on function daily_stats(), daily_context(), daily_report_save(text), daily_report_request() from public, anon, authenticated;
grant execute on function daily_stats(), daily_context(), daily_report_save(text), daily_report_request() to service_role;
grant select on daily_reports to service_role;
