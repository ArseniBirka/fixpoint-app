-- Патч 028: discount_decide сбрасывает флаг «решение директора» сразу после своего UPDATE,
-- чтобы следующие изменения скидки в той же транзакции снова проходили через триггер согласования.
do $p$ declare d text;
begin
  d := pg_get_functiondef('discount_decide'::regproc);
  if position('fixpoint.discount_decision'', '''', true)' in d) = 0 then
    d := regexp_replace(d, '(update orders[^;]*;)', E'\\1\n  perform set_config(''fixpoint.discount_decision'', '''', true);');
    execute d;
  end if;
end $p$;
