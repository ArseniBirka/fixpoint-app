-- Патч 026: в прайсе не было замены экрана ноутбука (найдено при тестировании, заявка R010).
insert into services (id, name, device_type, price, duration_hours)
select 'S09', 'Замена матрицы', 'Ноутбук', 220, 3 where not exists (select 1 from services where id = 'S09');

-- правило выбора услуги для бота
do $p$ declare d text;
begin
  d := pg_get_functiondef('tg_context_route'::regproc);
  if position('матрица ноутбука' in d) = 0 then
    d := replace(d, 'стекло планшета → «Замена стекла (Планшет)»; ',
                    'разбит экран/матрица ноутбука → «Замена матрицы (Ноутбук)»; стекло планшета → «Замена стекла (Планшет)»; ');
    execute d;
  end if;
end $p$;
