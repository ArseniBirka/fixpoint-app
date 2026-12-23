-- Патч 010: единый разбор ответа Gemini для всех flow. Безопасно запускать повторно.
-- n8n повторяет запрос к Gemini до 4 раз (Google иногда отвечает «перегружен»),
-- а если все попытки неудачны, передаёт текст ошибки — база пишет его в журнал.
create or replace function gemini_json(p_body text) returns jsonb
language plpgsql immutable set search_path = public as $$
declare v_body jsonb := p_body::jsonb; v_txt text; v_res jsonb;
begin
  if v_body ? 'data' and not v_body ? 'candidates' then v_body := v_body -> 'data'; end if;
  if v_body ? 'error' then
    if jsonb_typeof(v_body -> 'error') = 'object' then
      raise exception 'Gemini: % %', v_body #>> '{error,code}', v_body #>> '{error,message}';
    end if;
    raise exception 'Gemini: %', left(v_body ->> 'error', 400);
  end if;
  select string_agg(p ->> 'text', '' order by ord) into v_txt
  from jsonb_array_elements(v_body #> '{candidates,0,content,parts}') with ordinality as t(p, ord)
  where coalesce((p ->> 'thought')::boolean, false) = false and p ? 'text';
  v_res := regexp_replace(trim(v_txt), '^```(json)?|```$', '', 'g')::jsonb;
  if jsonb_typeof(v_res) = 'array' then v_res := v_res -> 0; end if;
  return v_res;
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
  perform ai_plan(v_id);
  return v_res;
exception when others then
  update orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;

revoke execute on function gemini_json(text), ai_save_diagnosis(text) from public, anon, authenticated;
grant execute on function gemini_json(text), ai_save_diagnosis(text) to service_role;
