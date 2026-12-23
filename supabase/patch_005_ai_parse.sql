-- Патч 005: надёжный разбор ответа Gemini. Безопасно запускать повторно.
-- Берёт текст из всех частей ответа (кроме «мыслей» модели), понимает ответ-массив,
-- а пустой ответ считает ошибкой и пишет его начало в журнал, чтобы было видно, что пришло.
create or replace function ai_save_diagnosis(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id   text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_body jsonb;
  v_txt  text;
  v_res  jsonb;
begin
  v_body := $1::jsonb;
  if v_body ? 'data' and not v_body ? 'candidates' then v_body := v_body -> 'data'; end if;
  if v_body ? 'error' then
    raise exception 'Gemini: % %', v_body #>> '{error,code}', v_body #>> '{error,message}';
  end if;
  select string_agg(p ->> 'text', '' order by ord) into v_txt
  from jsonb_array_elements(v_body #> '{candidates,0,content,parts}') with ordinality as t(p, ord)
  where coalesce((p ->> 'thought')::boolean, false) = false and p ? 'text';
  v_txt := regexp_replace(trim(v_txt), '^```(json)?|```$', '', 'g');
  v_res := v_txt::jsonb;
  if jsonb_typeof(v_res) = 'array' then v_res := v_res -> 0; end if;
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
  perform ai_plan(v_id);
  return v_res;
exception when others then
  update orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;

revoke execute on function ai_save_diagnosis(text) from public, anon, authenticated;
grant execute on function ai_save_diagnosis(text) to service_role;
