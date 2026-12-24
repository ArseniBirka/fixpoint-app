-- Патч 029: ai_request проверяет, что заказ выбран и существует.
-- Раньше кнопка «Диагноз ИИ» без выбранного заказа ставила F02 в очередь с пустым номером,
-- и n8n отправлял в Gemini пустой запрос (ошибка «ИИ вернул пустой диагноз»).
create or replace function ai_request(p_id text)
returns text language plpgsql security definer set search_path = public as $function$
begin
  if nullif(trim(coalesce(p_id, '')), '') is null then
    return 'Сначала выберите заказ в таблице';
  end if;
  update orders set ai_status = 'В очереди', ai_diagnosis = null, ai_category = null, ai_service_id = null
  where id = p_id;
  if not found then return 'Заказ ' || p_id || ' не найден'; end if;
  perform fire_flow('F02', jsonb_build_object('id', p_id));
  return 'ok';
end $function$;

-- Защита на уровне очереди: событие без номера записи не ставится
create or replace function fire_flow(p_flow text, p_record jsonb)
returns void language plpgsql security definer set search_path = public as $function$
begin
  if not exists (select 1 from flow_hooks where flow = p_flow and enabled) then return; end if;
  if p_flow in ('F01','F02','F03','F04','F05','F06','F07','F08','F09')
     and nullif(p_record ->> 'id', '') is null then
    return;
  end if;
  insert into flow_queue (flow, record) values (p_flow, p_record);
  insert into flow_log (flow, status, record_id, details)
  values (p_flow, 'Запущен', p_record ->> 'id', 'Событие поставлено в очередь n8n');
end $function$;
