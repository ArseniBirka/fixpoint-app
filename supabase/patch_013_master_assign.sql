-- Патч 013: F03 «Автоназначение мастера». Безопасно запускать повторно.
-- Новый заказ без мастера → n8n вызывает базу → база подбирает мастера (нужная специализация,
-- меньше всего заказов в работе) и назначает его → мастер получает уведомление в Telegram.
-- Предложение ИИ (F02) теперь берёт уже назначенного мастера, чтобы не было расхождений.

alter table employees add column if not exists telegram_chat_id text;

create or replace function pick_master(p_id text) returns text
language sql stable security definer set search_path = public as $$
  select e.id
  from employees e
  left join orders x on x.master_id = e.id and x.status not in ('Готов','Выдан') and x.id <> p_id
  where e.active and e.position = 'Мастер'
  group by e.id, e.specialization
  order by (e.specialization = (
             select case d.type when 'Смартфон' then 'Смартфоны' when 'Ноутбук' then 'Ноутбуки' when 'Планшет' then 'Планшеты' end
             from orders o join devices d on d.id = o.device_id where o.id = p_id)) desc,
           count(x.id), e.id
  limit 1
$$;

create or replace function master_assign(p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o orders; v_master text; m employees; d devices; v_load int;
begin
  select * into o from orders where id = p_id for update;
  if not found then return jsonb_build_object('assigned', false, 'reason', 'Заказ не найден'); end if;
  if o.master_id is not null then
    insert into flow_log (flow, status, record_id, details)
    values ('F03', 'Успех', p_id, 'Мастер уже назначен вручную, автоназначение не нужно');
    return jsonb_build_object('assigned', false, 'reason', 'Мастер уже назначен');
  end if;
  v_master := pick_master(p_id);
  if v_master is null then
    insert into flow_log (flow, status, record_id, details) values ('F03', 'Ошибка', p_id, 'Нет активных мастеров');
    return jsonb_build_object('assigned', false, 'reason', 'Нет активных мастеров');
  end if;
  update orders set master_id = v_master where id = p_id;
  select * into m from employees where id = v_master;
  select * into d from devices where id = o.device_id;
  select count(*) into v_load from orders where master_id = v_master and status not in ('Готов','Выдан');
  insert into flow_log (flow, status, record_id, details)
  values ('F03', 'Успех', p_id, 'Назначен мастер ' || m.full_name || ' (' || coalesce(m.specialization, '—')
          || '), заказов в работе: ' || v_load);
  return jsonb_build_object(
    'assigned', true, 'master', m.full_name,
    'chat_id', coalesce(nullif(trim(m.telegram_chat_id), ''),
                        (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id')),
    'text', '🔧 ' || m.full_name || ', вам назначен заказ ' || o.id
      || case when o.urgency = 'Срочная' then '  ⚡ СРОЧНО' else '' end || E'\n'
      || '📱 ' || d.type || ' ' || trim(coalesce(d.brand, '') || ' ' || d.model) || E'\n'
      || '📝 ' || o.description || E'\n'
      || '📋 Заказов у вас в работе: ' || v_load || E'\n'
      || '🤖 Диагноз и нужная запчасть — в карточке заказа (предложение ИИ).');
end $$;

create or replace function ai_plan(p_id text) returns void
language plpgsql security definer set search_path = public as $$
declare
  o orders; d devices;
  v_price numeric; v_spec text; v_kw text;
  v_master text; v_part text; v_avail int; v_days int;
begin
  select * into o from orders where id = p_id;
  if not found then return; end if;
  select * into d from devices where id = o.device_id;
  select price into v_price from services where id = coalesce(o.ai_service_id, 'S08');

  -- мастер: уже назначенный (F03) или подобранный по специализации и загрузке
  v_master := coalesce(o.master_id, pick_master(p_id));

  -- запчасть по категории неисправности и модели
  v_kw := case o.ai_category
    when 'Экран' then 'Экран' when 'Аккумулятор' then 'Аккумулятор'
    when 'Разъём/зарядка' then 'Разъём' when 'Корпус/стекло' then 'Стекло'
    when 'Перегрев' then 'Термопаста' when 'Память/SSD' then 'SSD' end;
  if v_kw is not null then
    select p.id, p.qty - p.reserved into v_part, v_avail
    from parts p
    where p.name ilike '%' || v_kw || '%'
      and (p.for_model = d.model or (d.type = 'Ноутбук' and p.for_model = 'Ноутбуки'))
    order by p.qty - p.reserved desc
    limit 1;
  end if;

  -- срок: нет запчасти — 3 дня на закупку, срочно — сегодня, иначе завтра
  v_days := case when v_part is not null and v_avail <= 0 then 3
                 when o.ai_urgency = 'Срочная' then 0 else 1 end;

  update orders set
    ai_master_id      = v_master,
    ai_part_id        = v_part,
    ai_part_available = (v_part is null or v_avail > 0),
    ai_price          = v_price,
    ai_ready_date     = current_date + v_days
  where id = p_id;

  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Предложение', p_id,
          'Мастер ' || coalesce(v_master, '—') || ', запчасть ' || coalesce(v_part, 'не нужна')
          || case when v_part is not null and v_avail <= 0 then ' (нет на складе)' else '' end
          || ', ' || coalesce(v_price::text, '?') || ' ₾, готово ' || to_char(current_date + v_days, 'DD.MM'));
end $$;

revoke execute on function pick_master(text), master_assign(text) from public, anon, authenticated;
grant execute on function pick_master(text), master_assign(text) to service_role;
