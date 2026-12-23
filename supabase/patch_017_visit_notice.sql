-- Патч 017: F08 «Новый выезд → курьеру маршрут». Безопасно запускать повторно.
-- Создан выезд (или поменяли дату, адрес, курьера) → n8n вызывает базу → если курьер не выбран, база
-- назначает свободного (меньше всего выездов в этот день) → курьер получает в Telegram адрес,
-- ссылку на маршрут, телефон клиента, что забрать или отдать и сколько взять оплаты.

alter table visits add column if not exists notified_at timestamptz;

create or replace function trg_visits_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- курьера назначила сама visit_notice — повторно не уведомляем
  if coalesce(current_setting('fixpoint.visit_notice', true), '') <> '' then return null; end if;
  if tg_op = 'INSERT' and new.status = 'Запланирован'
     or tg_op = 'UPDATE' and new.status = 'Запланирован'
        and (new.courier_id is distinct from old.courier_id or new.visit_date is distinct from old.visit_date
             or new.address is distinct from old.address) then
    perform fire_flow('F08', to_jsonb(new));
  end if;
  return null;
end $$;
drop trigger if exists visits_flows on visits;
create trigger visits_flows after insert or update on visits for each row execute function trg_visits_flows();

create or replace function visit_notice(p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v visits; o orders; c clients; d devices; k employees; v_n int; v_pay numeric; v_map text;
begin
  select * into v from visits where id = p_id for update;
  if not found or v.status <> 'Запланирован' then
    return jsonb_build_object('send', false, 'reason', 'Выезд не найден или уже не запланирован');
  end if;
  if v.courier_id is null then
    select e.id into v.courier_id
    from employees e left join visits x on x.courier_id = e.id and x.visit_date = v.visit_date and x.status <> 'Выполнен'
    where e.active and e.position = 'Курьер'
    group by e.id order by count(x.id), e.id limit 1;
    if v.courier_id is null then
      insert into flow_log (flow, status, record_id, details) values ('F08', 'Ошибка', p_id, 'Нет активных курьеров');
      return jsonb_build_object('send', false, 'reason', 'Нет активных курьеров');
    end if;
    perform set_config('fixpoint.visit_notice', '1', true);
    update visits set courier_id = v.courier_id where id = p_id;
  end if;
  update visits set notified_at = now() where id = p_id;

  select * into o from orders where id = v.order_id;
  select * into c from clients where id = o.client_id;
  select * into d from devices where id = o.device_id;
  select * into k from employees where id = v.courier_id;
  select count(*) into v_n from visits where courier_id = v.courier_id and visit_date = v.visit_date and status <> 'Выполнен';
  v_pay := case when v.kind = 'Доставить' and o.status <> 'Выдан' then coalesce(o.total, o.price) end;
  v_map := case when v.lat is not null
                then 'https://www.google.com/maps/dir/?api=1&destination=' || v.lat || ',' || v.lng
                else 'https://www.google.com/maps/search/?api=1&query=' || replace(v.address, ' ', '+') end;

  insert into flow_log (flow, status, record_id, details)
  values ('F08', 'Успех', p_id, 'Курьер ' || k.full_name || ', ' || to_char(v.visit_date, 'DD.MM') || ', ' || v.kind
          || ' · ' || v.address || ' (выездов у курьера в этот день: ' || v_n || ')');
  return jsonb_build_object(
    'send', true, 'courier', k.full_name,
    'chat_id', coalesce(nullif(trim(k.telegram_chat_id), ''),
                        (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id')),
    'text', '🚗 ' || k.full_name || ', новый выезд ' || v.id || ' на ' || to_char(v.visit_date, 'DD.MM.YYYY') || E'\n'
      || case v.kind when 'Забрать' then '📥 ЗАБРАТЬ у клиента: ' else '📤 ДОСТАВИТЬ клиенту: ' end
      || d.type || ' ' || trim(coalesce(d.brand, '') || ' ' || d.model) || ' (заказ ' || o.id || ')' || E'\n'
      || '📍 ' || v.address || E'\n'
      || '🗺 Маршрут: ' || v_map || E'\n'
      || '👤 ' || c.full_name || coalesce(' · ' || c.phone, '') || E'\n'
      || case when v_pay is not null then '💰 Взять оплату: ' || v_pay || ' ₾' || E'\n' else '' end
      || case when v.kind = 'Забрать' then '📝 Проблема: ' || o.description || E'\n' else '' end
      || '📋 Всего выездов у вас в этот день: ' || v_n || E'\n'
      || '✅ На месте отметьте «Готово» в разделе «Выезды» — приложение сохранит GPS.');
end $$;

revoke execute on function visit_notice(text) from public, anon, authenticated;
grant execute on function visit_notice(text) to service_role;
