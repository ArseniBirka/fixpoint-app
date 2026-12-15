-- Патч 001: заказ с фото сразу получает статус ИИ «В очереди».
-- Нужен, только если schema.sql был запущен до этого исправления. Безопасно запускать повторно.
create or replace function trg_orders_biu() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' and auth.uid() is not null and not is_staff() then
    new.client_id := my_client_id();
    new.status    := 'Принят';
    new.master_id := null;
    new.discount  := 0;
  end if;
  if new.service_id is not null and (tg_op = 'INSERT' or new.service_id is distinct from old.service_id) then
    new.price := (select price from services where id = new.service_id);
  end if;
  if new.photo_path is not null and new.ai_diagnosis is null
     and (tg_op = 'INSERT' or new.photo_path is distinct from old.photo_path)
     and exists (select 1 from flow_hooks where flow = 'F02' and enabled and url is not null) then
    new.ai_status := 'В очереди';
  end if;
  if new.status = 'Готов' and new.ready_date is null then
    new.ready_date := current_date;
  end if;
  return new;
end $$;
