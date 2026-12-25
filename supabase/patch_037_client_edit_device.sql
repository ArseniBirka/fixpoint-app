-- Патч 037: клиент может исправить данные своего устройства в приложении
-- (экран «Мои устройства» → кнопка «✏️ Изменить» на карточке).
-- • Меняются тип, бренд, модель и серийный номер / IMEI.
-- • Изменить можно только своё устройство: оно ищется по почте вошедшего клиента.
-- • Если новое название совпадает с другим устройством клиента, сохранение не выполняется.
-- • Если клиент поменял бренд или модель, старая пометка ИИ о модели убирается.
-- Повторный запуск безопасен.

create or replace function client_update_device(p_email text, p_id text, p_type text,
                                                p_brand text, p_model text, p_serial text) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_client text;
  v_brand  text := nullif(trim(coalesce(p_brand, '')), '');
  v_model  text := nullif(trim(coalesce(p_model, '')), '');
  v_serial text := nullif(trim(coalesce(p_serial, '')), '');
begin
  select id into v_client from clients where lower(email) = lower(trim(coalesce(p_email, ''))) order by id limit 1;
  if v_client is null then return '⚠️ Сначала зарегистрируйтесь.'; end if;
  if not exists (select 1 from devices where id = p_id and client_id = v_client) then
    return '⚠️ Устройство не найдено.';
  end if;
  if coalesce(p_type, '') not in ('Смартфон', 'Ноутбук', 'Планшет') then return '⚠️ Выберите тип устройства.'; end if;
  if v_model is null then return '⚠️ Укажите модель устройства.'; end if;
  if exists (select 1 from devices
              where client_id = v_client and id <> p_id
                and ((v_serial is not null and serial_imei = v_serial)
                     or (type = p_type and lower(coalesce(brand, '')) = lower(coalesce(v_brand, ''))
                         and lower(model) = lower(v_model)))) then
    return '⚠️ Такое устройство уже есть в вашем списке.';
  end if;

  update devices
     set type = p_type,
         brand = left(v_brand, 100),
         model = left(v_model, 200),
         serial_imei = left(v_serial, 100),
         -- в SET справа стоят старые значения строки: пометку ИИ оставляем, только если название не менялось
         ai_model_note = case when lower(coalesce(brand, '')) = lower(coalesce(v_brand, ''))
                               and lower(model) = lower(v_model) then ai_model_note end
   where id = p_id and client_id = v_client;
  return '✅ Устройство сохранено.';
end $$;

revoke execute on function client_update_device(text, text, text, text, text, text) from public, anon, authenticated;
