-- Патч 027: регистрация клиента с публичного экрана Budibase.
-- Вызывается после того, как Budibase создал учётку. Создаёт карточку клиента,
-- если карточки с такой почтой ещё нет. Телефон приводится к виду +995…
create or replace function client_register(p_name text, p_phone text, p_email text)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_name  text := left(trim(coalesce(p_name, '')), 120);
  v_phone text := regexp_replace(coalesce(p_phone, ''), '[^0-9+]', '', 'g');
  v_id    text;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then raise exception 'Некорректная почта'; end if;
  if v_name = '' then raise exception 'Укажите имя'; end if;
  if v_phone ~ '^5[0-9]{8}$' then v_phone := '+995' || v_phone;
  elsif v_phone ~ '^995[0-9]{9}$' then v_phone := '+' || v_phone; end if;
  if v_phone !~ '^\+[0-9]{9,15}$' then raise exception 'Некорректный телефон'; end if;

  select id into v_id from clients where lower(email) = v_email limit 1;
  if v_id is not null then return v_id; end if;

  insert into clients (full_name, phone, email, client_type)
  values (v_name, v_phone, v_email, 'Частный')
  returning id into v_id;
  return v_id;
end $$;

revoke all on function client_register(text, text, text) from public, anon, authenticated;
