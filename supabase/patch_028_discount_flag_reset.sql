-- Патч 028: discount_decide сбрасывает флаг «решение директора» сразу после своего UPDATE,
-- чтобы следующие изменения скидки в той же транзакции снова проходили через триггер согласования.
create or replace function discount_decide(p_id text, p_decision text)
returns text language plpgsql security definer set search_path = public as $function$
declare o orders;
begin
  select * into o from orders where id = p_id;
  if not found then return 'Заказ не найден'; end if;
  if o.discount_status <> 'На согласовании' then return 'Скидка по заказу ' || p_id || ' не ждёт согласования'; end if;
  if p_decision not in ('Одобрено', 'Отклонено') then return 'Неизвестное решение'; end if;
  perform set_config('fixpoint.discount_decision', p_decision, true);
  if p_decision = 'Одобрено' then
    update orders set discount_status = 'Одобрено', discount_decided_at = now() where id = p_id;
  else
    update orders set discount_status = 'Отклонено', discount = 10, discount_decided_at = now() where id = p_id;
  end if;
  perform set_config('fixpoint.discount_decision', '', true);
  insert into flow_log (flow, status, record_id, details)
  values ('F05', 'Успех', p_id, 'Директор: ' || p_decision
          || case when p_decision = 'Отклонено' then ' (скидка снижена до 10%)' else ' (скидка ' || o.discount || '%)' end);
  return case when p_decision = 'Одобрено' then 'Скидка ' || o.discount || '% по заказу ' || p_id || ' одобрена'
              else 'Скидка по заказу ' || p_id || ' отклонена, оставлено 10%' end;
end $function$;
