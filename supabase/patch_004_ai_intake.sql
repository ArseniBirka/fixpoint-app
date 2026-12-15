-- Патч 004: бизнес-процесс «Приём заказа с ИИ». Безопасно запускать повторно.
-- ИИ (F02) ставит диагноз, а база сразу готовит предложение для приёмщика:
-- услуга и цена, мастер с нужной специализацией и наименьшей загрузкой, запчасть со склада,
-- срочность и срок готовности. Приёмщик подтверждает его одной кнопкой, мастер оценивает точность ИИ.

-- ---------- Новые поля ----------
alter table orders add column if not exists created_at        timestamptz default now();
alter table orders add column if not exists ai_urgency        text;
alter table orders add column if not exists ai_master_id      text references employees(id);
alter table orders add column if not exists ai_part_id        text references parts(id);
alter table orders add column if not exists ai_part_available boolean;
alter table orders add column if not exists ai_price          numeric(10,2);
alter table orders add column if not exists ai_ready_date     date;
alter table orders add column if not exists ai_accepted_at    timestamptz;
alter table orders add column if not exists ai_verdict        text;
alter table orders add column if not exists part_reserved     boolean not null default false;
alter table parts  add column if not exists reserved          int not null default 0;

-- журнал: новые шаги процесса
alter table flow_log drop constraint if exists flow_log_status_check;
alter table flow_log add constraint flow_log_status_check
  check (status in ('Запущен','Успех','Ошибка','Предложение','Подтверждено'));

do $$ begin
  alter table orders add constraint orders_ai_urgency_chk check (ai_urgency in ('Обычная','Срочная'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table orders add constraint orders_ai_verdict_chk check (ai_verdict in ('Верно','Неверно'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table parts add constraint parts_reserved_chk check (reserved >= 0 and reserved <= qty);
exception when duplicate_object then null; end $$;

-- ---------- Подсказка для Gemini: + срочность и сообщение клиенту ----------
create or replace function ai_order_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'photo_path', o.photo_path,
    'prompt_json', json_escape(
      'Ты опытный мастер-диагност сервисного центра FixPoint (ремонт смартфонов, ноутбуков, планшетов). '
      || 'По описанию клиента' || case when o.photo_path is not null then ' и фотографии' else '' end
      || ' определи вероятную неисправность.' || E'\n'
      || 'Устройство: ' || d.type || ' ' || coalesce(d.brand, '') || ' ' || d.model || E'\n'
      || 'Описание клиента: ' || o.description || E'\n'
      || 'Прайс (id — услуга — тип техники — цена в лари):' || E'\n'
      || (select string_agg(s.id || ' — ' || s.name || ' — ' || s.device_type || ' — ' || s.price, E'\n' order by s.id) from services s) || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"diagnosis": "2–3 предложения на русском языке для мастера: что, вероятно, сломано и что нужно сделать", '
      || '"category": "одно из: Экран, Аккумулятор, Разъём/зарядка, Перегрев, Клавиатура, Память/SSD, Корпус/стекло, Другое", '
      || '"service_id": "id подходящей услуги из прайса (например S01) или null", '
      || '"urgency": "Срочная, если устройство не включается, залито жидкостью или клиент просит срочно, иначе Обычная", '
      || '"message": "короткое вежливое сообщение клиенту на русском (1–2 предложения): что, вероятно, случилось; без цены и сроков"}'
    )
  )
  from orders o join devices d on d.id = o.device_id
  where o.id = p_id
$$;

-- ---------- Предложение для приёмщика ----------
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

  -- мастер: сначала нужная специализация, потом наименьшее число незакрытых заказов
  v_spec := case d.type when 'Смартфон' then 'Смартфоны' when 'Ноутбук' then 'Ноутбуки' when 'Планшет' then 'Планшеты' end;
  select e.id into v_master
  from employees e
  left join orders x on x.master_id = e.id and x.status not in ('Готов','Выдан')
  where e.active and e.position = 'Мастер'
  group by e.id, e.specialization
  order by (e.specialization = v_spec) desc, count(x.id), e.id
  limit 1;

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

-- ---------- Ответ Gemini: сохранить и сразу построить предложение ----------
create or replace function ai_save_diagnosis(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id   text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_txt  text;
  v_res  jsonb;
begin
  v_txt := ($1::jsonb) #>> '{candidates,0,content,parts,0,text}';
  v_txt := regexp_replace(trim(v_txt), '^```(json)?|```$', '', 'g');
  v_res := v_txt::jsonb;
  update orders set
    ai_diagnosis  = v_res ->> 'diagnosis',
    ai_category   = v_res ->> 'category',
    ai_service_id = (select id from services where id = v_res ->> 'service_id'),
    ai_urgency    = case when v_res ->> 'urgency' in ('Обычная','Срочная') then v_res ->> 'urgency' else 'Обычная' end,
    ai_message    = left(v_res ->> 'message', 500),
    ai_status     = 'Готово',
    ai_accepted_at = null,
    ai_verdict    = null
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Успех', v_id, coalesce(v_res ->> 'category', '') || ': ' || left(coalesce(v_res ->> 'diagnosis', ''), 300));
  perform ai_plan(v_id);
  return v_res;
exception when others then
  update orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 300));
  return jsonb_build_object('error', sqlerrm);
end $$;

-- ---------- Кнопка «✅ Подтвердить предложение ИИ» ----------
create or replace function ai_accept(p_id text) returns text
language plpgsql security definer set search_path = public as $$
declare o orders; v_part parts;
begin
  update orders set
    service_id     = coalesce(ai_service_id, service_id),
    master_id      = coalesce(ai_master_id, master_id),
    urgency        = coalesce(ai_urgency, urgency),
    status         = case when status = 'Принят' then 'Диагностика' else status end,
    ai_accepted_at = now()
  where id = p_id and ai_status = 'Готово' and ai_accepted_at is null
  returning * into o;
  if not found then
    return 'Нет нового предложения ИИ для этого заказа';
  end if;

  if o.ai_part_id is not null then
    update parts set reserved = reserved + 1
    where id = o.ai_part_id and qty - reserved > 0
    returning * into v_part;
    if found then
      update orders set part_reserved = true where id = p_id;
    else
      select * into v_part from parts where id = o.ai_part_id;
      perform fire_flow('F07', to_jsonb(v_part));
    end if;
  end if;

  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Подтверждено', p_id,
          'Приёмщик подтвердил за ' || greatest(1, round(extract(epoch from (now() - coalesce(o.created_at, now()))) / 60))::text || ' мин'
          || case when o.ai_part_id is null then ''
                  when v_part.id is not null and o.ai_part_id = v_part.id and v_part.reserved > 0 then ', запчасть в резерве'
                  else ', запчасть заказана' end);
  return 'Предложение ИИ подтверждено';
end $$;

-- ---------- Оценка мастера: «ИИ прав / ИИ ошибся» ----------
create or replace function ai_set_verdict(p_id text, p_verdict text) returns text
language plpgsql security definer set search_path = public as $$
begin
  if p_verdict not in ('Верно','Неверно') then
    return 'Оценка должна быть «Верно» или «Неверно»';
  end if;
  update orders set ai_verdict = p_verdict where id = p_id and ai_status = 'Готово';
  if not found then return 'У заказа нет диагноза ИИ'; end if;
  return 'Оценка сохранена';
end $$;

-- ---------- Выдача заказа: списать зарезервированную запчасть ----------
create or replace function trg_orders_part_release() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'Выдан' and old.status <> 'Выдан' and new.part_reserved and new.ai_part_id is not null then
    update parts set qty = qty - 1, reserved = reserved - 1 where id = new.ai_part_id and reserved > 0;
    update orders set part_reserved = false where id = new.id;
  end if;
  return null;
end $$;
drop trigger if exists orders_part_release on orders;
create trigger orders_part_release after update of status on orders
  for each row execute function trg_orders_part_release();

-- ---------- Показатели процесса для «Аналитики» ----------
create or replace view v_ai_accuracy as
select coalesce(ai_verdict, 'Не оценено') as verdict, count(*)::int as orders
from orders where ai_status = 'Готово'
group by 1;

create or replace view v_ai_kpi as
select
  count(*) filter (where ai_status = 'Готово')::int                          as ai_orders,
  count(*) filter (where ai_accepted_at is not null)::int                    as accepted,
  round(avg(extract(epoch from (ai_accepted_at - created_at)) / 60)
        filter (where ai_accepted_at is not null and created_at is not null), 1) as avg_intake_min,
  round(100.0 * count(*) filter (where ai_verdict = 'Верно')
        / nullif(count(*) filter (where ai_verdict is not null), 0), 0)       as accuracy_pct
from orders;

-- ---------- Права ----------
revoke execute on function ai_plan(text), ai_accept(text), ai_set_verdict(text, text) from public, anon, authenticated;
grant execute on function ai_plan(text), ai_accept(text), ai_set_verdict(text, text), ai_order_context(text), ai_save_diagnosis(text) to service_role;
revoke all on v_ai_accuracy, v_ai_kpi from anon, authenticated;
grant select on v_ai_accuracy, v_ai_kpi to service_role;
