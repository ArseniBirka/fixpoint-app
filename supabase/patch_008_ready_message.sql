-- Патч 008: F04 «Заказ готов → сообщение клиенту от ИИ». Безопасно запускать повторно.
-- Мастер ставит статус «Готов» → база отправляет событие в Make → Gemini пишет личное сообщение
-- по фактам заказа (что сделано, итоговая цена, когда и где забрать) → сообщение видно клиенту в «Мои заказы».

alter table orders add column if not exists ready_message    text;
alter table orders add column if not exists ready_message_at timestamptz;

-- ---------- Шаг 1 в Make: факты заказа + подсказка для ИИ ----------
create or replace function ready_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'client_email', c.email,
    'prompt_json', json_escape(
      'Ты администратор сервисного центра FixPoint (Тбилиси). Напиши клиенту короткое тёплое сообщение на русском языке '
      || '(3–4 предложения), что ремонт закончен и устройство можно забрать.' || E'\n'
      || 'Факты заказа (используй только их):' || E'\n'
      || '- Клиент: ' || c.full_name || E'\n'
      || '- Номер заказа: ' || o.id || E'\n'
      || '- Устройство: ' || trim(coalesce(d.brand, '') || ' ' || d.model) || E'\n'
      || '- С чем обращался: ' || o.description || E'\n'
      || '- Что сделано: ' || coalesce(s.name, 'ремонт по заявке') || E'\n'
      || '- Мастер: ' || coalesce(e.full_name, 'мастер FixPoint') || E'\n'
      || '- К оплате: ' || coalesce(o.total, o.price, s.price, 0) || ' ₾'
      || case when o.discount > 0 then ' (с учётом скидки ' || o.discount || '%)' else '' end || E'\n'
      || '- Забрать: сервисный центр FixPoint, пн–сб 10:00–20:00, с собой номер заказа' || E'\n'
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

-- ---------- Шаг 2 в Make: сохранить сообщение ----------
create or replace function ready_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id  text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_res jsonb;
begin
  v_res := gemini_json($1);
  if coalesce(v_res ->> 'message', '') = '' then
    raise exception 'ИИ вернул пустое сообщение';
  end if;
  update orders set ready_message = left(v_res ->> 'message', 1000), ready_message_at = now(), client_notified = true
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F04', 'Успех', v_id, 'Клиент уведомлён: ' || left(v_res ->> 'message', 300));
  return v_res;
exception when others then
  insert into flow_log (flow, status, record_id, details)
  values ('F04', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;

revoke execute on function ready_context(text), ready_save(text) from public, anon, authenticated;
grant execute on function ready_context(text), ready_save(text) to service_role;
