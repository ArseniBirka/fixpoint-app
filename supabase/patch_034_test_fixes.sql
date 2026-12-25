-- Патч 034: исправления по итогам тестирования 25.12. Патч можно запускать повторно.

-- 1. Кнопка «Проверить невыданные» обещала ответ в Telegram, но если напоминать некому,
--    сценарий F13 молча завершался и сотрудник ничего не получал.
--    Теперь кандидаты проверяются сразу: если их нет — ответ приходит в приложении.
create or replace function pickup_request() returns text
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  n := jsonb_array_length(pickup_candidates());
  if n = 0 then
    return '✅ Заказов, которые не забирают 3 дня и дольше, нет — напоминать некому.';
  end if;
  perform fire_flow('F13', jsonb_build_object('id', to_char(now() at time zone 'Asia/Tbilisi', 'DD.MM.YYYY HH24:MI')));
  return '🔔 Не забирают заказов: ' || n || '. ИИ напишет клиентам напоминания в приложении, а список, кому позвонить, придёт в Telegram в течение минуты.';
end $$;
