-- Патч 035 (тестирование 25.12): согласование скидки нельзя обойти.
-- 1. Статус «Согласование скидки» меняет только директор через discount_decide (экран «Скидки» или Telegram).
--    Если сотрудник поменяет его вручную в форме заказа, триггер вернёт прежнее значение.
-- 2. Пока скидка на согласовании, в «Итого» входит не больше 10 % — клиент не видит неутверждённую сумму.
-- Патч можно запускать повторно.

CREATE OR REPLACE FUNCTION public.trg_orders_discount()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  -- решение директора (discount_decide) ставит статус само — триггер его не трогает
  if coalesce(current_setting('fixpoint.discount_decision', true), '') <> '' then
    return new;
  end if;
  if tg_op = 'INSERT' or new.discount is distinct from old.discount then
    if new.discount > 10 then
      new.discount_status := 'На согласовании';
      new.discount_requested_at := now();
      new.discount_ai_advice := null;
    elsif new.discount <= 10 then
      new.discount_status := 'Не требуется';
    end if;
  elsif new.discount_status is distinct from old.discount_status then
    -- решение по скидке принимает только директор (discount_decide): ручная правка статуса не сохраняется
    new.discount_status := old.discount_status;
  end if;
  return new;
end $function$;

alter table orders alter column total set expression as
  (round(price * (1 - (case when discount_status = 'На согласовании' then least(discount, 10) else discount end)::numeric / 100.0), 2));
