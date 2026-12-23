-- Патч 019: F14 «Еженедельные выводы ИИ». Безопасно запускать повторно.
-- Каждый понедельник (и по кнопке в «Аналитике») n8n берёт показатели за 7 дней и за предыдущие 7 дней,
-- Gemini сравнивает их, находит тренды и даёт директору 3 совета на неделю. Отчёт сохраняется
-- в weekly_reports и уходит в Telegram.

create table if not exists weekly_reports (
  id         bigint generated always as identity primary key,
  week_from  date not null,
  week_to    date not null,
  stats      jsonb not null,
  ai_summary text,
  text       text,
  created_at timestamptz not null default now()
);
alter table weekly_reports enable row level security;

-- ---------- Показатели за период [p_from, p_to] ----------
create or replace function period_stats(p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public as $$
  with o as (
    select o.*, (coalesce(o.created_at, o.received_at::timestamptz) at time zone 'Asia/Tbilisi')::date as d_in,
           (o.ready_message_at at time zone 'Asia/Tbilisi')::date as d_ready
    from orders o
  )
  select jsonb_build_object(
    'from', to_char(p_from, 'DD.MM'), 'to', to_char(p_to, 'DD.MM'),
    'new_orders', (select count(*) from o where d_in between p_from and p_to),
    'urgent_share_pct', (select round(100.0 * count(*) filter (where urgency = 'Срочная') / nullif(count(*), 0)) from o where d_in between p_from and p_to),
    'completed', (select count(*) from o where d_ready between p_from and p_to),
    'revenue', (select coalesce(sum(coalesce(total, price)), 0) from o where d_ready between p_from and p_to),
    'avg_repair_days', (select round(avg(d_ready - d_in), 1) from o where d_ready between p_from and p_to),
    'top_problems', (select coalesce(jsonb_object_agg(cat, n), '{}'::jsonb) from
                      (select coalesce(ai_category, 'не определено') cat, count(*) n from o where d_in between p_from and p_to
                       group by 1 order by 2 desc limit 4) x),
    'by_device', (select coalesce(jsonb_object_agg(type, n), '{}'::jsonb) from
                   (select d.type, count(*) n from o join devices d on d.id = o.device_id where d_in between p_from and p_to group by 1) x),
    'masters_completed', (select coalesce(jsonb_object_agg(full_name, n), '{}'::jsonb) from
                           (select e.full_name, count(o.id) n from employees e left join o on o.master_id = e.id and d_ready between p_from and p_to
                            where e.position = 'Мастер' and e.active group by 1) x),
    'ai_verdicts', (select jsonb_build_object('верно', count(*) filter (where ai_verdict = 'Верно'), 'ошибся', count(*) filter (where ai_verdict = 'Ошибся'))
                    from o where d_in between p_from and p_to),
    'reviews', (select count(*) from reviews where created_at between p_from and p_to),
    'avg_rating', (select round(avg(rating), 1) from reviews where created_at between p_from and p_to),
    'negative_topics', (select coalesce(jsonb_agg(coalesce(ai_topic, '—') || ': ' || coalesce(ai_summary, left(text, 80))), '[]'::jsonb)
                        from reviews where created_at between p_from and p_to and ai_sentiment = 'Негативный'),
    'discounts_requested', (select count(*) from orders where (discount_requested_at at time zone 'Asia/Tbilisi')::date between p_from and p_to),
    'discounts_approved', (select count(*) from orders where (discount_decided_at at time zone 'Asia/Tbilisi')::date between p_from and p_to and discount_status = 'Одобрено'),
    'purchase_orders', (select count(*) from purchase_orders where (created_at at time zone 'Asia/Tbilisi')::date between p_from and p_to),
    'visits_done', (select count(*) from visits where (done_at at time zone 'Asia/Tbilisi')::date between p_from and p_to),
    'not_picked_up_3d', (select count(*) from orders where status = 'Готов' and pickup_reminders > 0),
    'flow_errors', (select count(*) from flow_log where status = 'Ошибка' and (created_at at time zone 'Asia/Tbilisi')::date between p_from and p_to),
    'new_clients', (select count(*) from clients where registered_at between p_from and p_to)
  )
$$;

-- ---------- Шаг 1 в n8n: показатели двух недель + подсказка ----------
create or replace function weekly_context() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_to date := (now() at time zone 'Asia/Tbilisi')::date; cur jsonb; prev jsonb;  -- последние 7 дней, включая сегодня cur jsonb; prev jsonb;
begin
  cur := period_stats(v_to - 6, v_to);
  prev := period_stats(v_to - 13, v_to - 7);
  return jsonb_build_object('current', cur, 'previous', prev,
    'prompt_json', json_escape(
      'Ты бизнес-аналитик сервисного центра FixPoint (Тбилиси, ремонт смартфонов, ноутбуков и планшетов). '
      || 'Сравни показатели прошедшей недели с предыдущей и напиши директору выводы на русском.' || E'\n'
      || 'Прошедшая неделя: ' || cur::text || E'\n'
      || 'Предыдущая неделя: ' || prev::text || E'\n'
      || 'Опирайся только на эти цифры, ничего не выдумывай; если данных мало — так и скажи. '
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"summary": "главное за неделю, 2–3 предложения", '
      || '"trends": ["тренд с цифрами: рост или падение по сравнению с прошлой неделей", "..."], '
      || '"risks": ["что тревожит", "..."], '
      || '"advice": ["конкретный совет на следующую неделю", "...", "..."]}'
    ));
end $$;

-- ---------- Шаг 2 в n8n: сохранить отчёт и вернуть текст для Telegram ----------
create or replace function weekly_report_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_to date := (now() at time zone 'Asia/Tbilisi')::date;  -- последние 7 дней, включая сегодня
  cur jsonb := period_stats(v_to - 6, v_to); prev jsonb := period_stats(v_to - 13, v_to - 7);
  v_res jsonb; v_ai text; v_text text;
begin
  begin
    v_res := gemini_json($1);
    v_ai := coalesce(v_res ->> 'summary', '')
      || coalesce(E'\n\n📈 Тренды:\n' || (select string_agg('• ' || x, E'\n') from jsonb_array_elements_text(v_res -> 'trends') x), '')
      || coalesce(E'\n\n⚠️ Риски:\n' || (select string_agg('• ' || x, E'\n') from jsonb_array_elements_text(v_res -> 'risks') x), '')
      || coalesce(E'\n\n✅ Советы на неделю:\n' || (select string_agg('• ' || x, E'\n') from jsonb_array_elements_text(v_res -> 'advice') x), '');
  exception when others then
    v_ai := 'Выводы ИИ сейчас недоступны (' || left(sqlerrm, 120) || ').';
    insert into flow_log (flow, status, record_id, details) values ('F14', 'Ошибка', cur ->> 'from', sqlerrm);
  end;

  v_text := '🗓 Итоги недели FixPoint ' || (cur ->> 'from') || '–' || (cur ->> 'to') || E'\n'
    || '(в скобках — прошлая неделя)' || E'\n\n'
    || '🆕 Заказов: ' || (cur ->> 'new_orders') || ' (' || (prev ->> 'new_orders') || ')' || E'\n'
    || '✅ Выполнено: ' || (cur ->> 'completed') || ' на ' || (cur ->> 'revenue') || ' ₾ (' || (prev ->> 'completed') || ' на ' || (prev ->> 'revenue') || ' ₾)' || E'\n'
    || '⏱ Средний срок ремонта: ' || coalesce(cur ->> 'avg_repair_days', '—') || ' дн. (' || coalesce(prev ->> 'avg_repair_days', '—') || ')' || E'\n'
    || '⭐ Отзывов: ' || (cur ->> 'reviews') || coalesce(', средняя ' || (cur ->> 'avg_rating'), '') || E'\n'
    || '👥 Новых клиентов: ' || (cur ->> 'new_clients') || ' (' || (prev ->> 'new_clients') || ')' || E'\n'
    || '🚗 Выездов выполнено: ' || (cur ->> 'visits_done') || E'\n'
    || '💸 Скидок запрошено/одобрено: ' || (cur ->> 'discounts_requested') || '/' || (cur ->> 'discounts_approved') || E'\n\n'
    || '🧠 Выводы ИИ:' || E'\n' || v_ai;

  insert into weekly_reports (week_from, week_to, stats, ai_summary, text)
  values (v_to - 6, v_to, jsonb_build_object('current', cur, 'previous', prev), v_ai, v_text);
  insert into flow_log (flow, status, record_id, details)
  values ('F14', 'Успех', (cur ->> 'from') || '–' || (cur ->> 'to'), 'Итоги недели сформированы');
  return jsonb_build_object('text', v_text,
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'));
end $$;

-- ---------- Кнопка «🗓 Итоги недели» в Budibase ----------
create or replace function weekly_report_request() returns text
language plpgsql security definer set search_path = public as $$
begin
  perform fire_flow('F14', jsonb_build_object('id', to_char((now() at time zone 'Asia/Tbilisi')::date, 'DD.MM.YYYY')));
  return 'Итоги недели формируются — придут в Telegram в течение минуты';
end $$;

revoke execute on function period_stats(date, date), weekly_context(), weekly_report_save(text), weekly_report_request() from public, anon, authenticated;
grant execute on function period_stats(date, date), weekly_context(), weekly_report_save(text), weekly_report_request() to service_role;
grant select on weekly_reports to service_role;
update flow_hooks set enabled = true where flow = 'F14';
