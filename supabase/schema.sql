-- ============================================================
--  FixPoint — база данных сервисного центра (Supabase / PostgreSQL)
--  Запуск: Supabase → SQL Editor → New query → вставить весь файл → Run
-- ============================================================

-- ---------- Последовательности для красивых номеров ----------
create sequence if not exists client_seq start 7;
create sequence if not exists device_seq start 7;
create sequence if not exists order_seq  start 7;
create sequence if not exists part_seq   start 7;
create sequence if not exists visit_seq  start 5;
create sequence if not exists review_seq start 3;

-- ---------- Таблицы ----------
create table employees (
  id             text primary key,
  full_name      text not null,
  position       text not null check (position in ('Директор','Приёмщик','Мастер','Курьер')),
  specialization text,
  phone          text,
  email          text unique,
  hourly_rate    numeric(8,2) check (hourly_rate >= 0),
  active         boolean not null default true
);

create table services (
  id             text primary key,
  name           text not null,
  device_type    text not null check (device_type in ('Смартфон','Ноутбук','Планшет','Любая')),
  price          numeric(10,2) not null check (price > 0),
  duration_hours int check (duration_hours > 0)
);

create table clients (
  id            text primary key default 'C' || lpad(nextval('client_seq')::text, 3, '0'),
  user_id       uuid unique references auth.users(id) on delete set null,
  full_name     text not null,
  phone         text,
  email         text,
  address       text,
  client_type   text not null default 'Частный' check (client_type in ('Частный','Корпоративный')),
  company       text,
  registered_at date not null default current_date
);

create table devices (
  id          text primary key default 'D' || lpad(nextval('device_seq')::text, 3, '0'),
  client_id   text not null references clients(id) on delete cascade,
  type        text not null check (type in ('Смартфон','Ноутбук','Планшет')),
  brand       text,
  model       text not null,
  serial_imei text,
  color       text,
  photo_path  text
);

create table orders (
  id              text primary key default 'R' || lpad(nextval('order_seq')::text, 3, '0'),
  received_at     date not null default current_date,
  client_id       text not null references clients(id),
  device_id       text not null references devices(id),
  service_id      text references services(id),
  description     text not null,
  master_id       text references employees(id),
  status          text not null default 'Принят'
                  check (status in ('Принят','Диагностика','Ремонт','Готов','Выдан')),
  urgency         text not null default 'Обычная' check (urgency in ('Обычная','Срочная')),
  price           numeric(10,2),
  discount        int not null default 0 check (discount between 0 and 100),
  discount_status text not null default 'Не требуется'
                  check (discount_status in ('Не требуется','На согласовании','Одобрено','Отклонено')),
  total           numeric(10,2) generated always as (round(price * (1 - discount / 100.0), 2)) stored,
  ready_date      date,
  client_notified boolean not null default false,
  photo_path      text,
  ai_status       text check (ai_status in ('В очереди','Готово','Ошибка')),
  ai_diagnosis    text,
  ai_category     text,
  ai_service_id   text references services(id),
  ai_message      text
);

create table parts (
  id             text primary key default 'P' || lpad(nextval('part_seq')::text, 3, '0'),
  name           text not null,
  for_model      text,
  qty            int not null default 0 check (qty >= 0),
  min_qty        int not null default 1 check (min_qty >= 0),
  purchase_price numeric(10,2) check (purchase_price >= 0),
  need_order     boolean generated always as (qty < min_qty) stored
);

create table visits (
  id         text primary key default 'V' || lpad(nextval('visit_seq')::text, 3, '0'),
  order_id   text not null references orders(id) on delete cascade,
  kind       text not null check (kind in ('Забрать','Доставить')),
  address    text not null,
  lat        numeric(9,6),
  lng        numeric(9,6),
  visit_date date not null default current_date,
  courier_id text references employees(id),
  status     text not null default 'Запланирован' check (status in ('Запланирован','В пути','Выполнен')),
  gps_lat    numeric(9,6),
  gps_lng    numeric(9,6),
  done_at    timestamptz
);

create table reviews (
  id           text primary key default 'F' || lpad(nextval('review_seq')::text, 3, '0'),
  order_id     text not null references orders(id) on delete cascade,
  rating       int not null check (rating between 1 and 5),
  text         text,
  ai_sentiment text,
  created_at   date not null default current_date
);

create index on devices(client_id);
create index on orders(client_id);
create index on orders(status);
create index on visits(order_id);
create index on reviews(order_id);

-- ---------- Роли: кто вошёл ----------
create or replace function current_email() returns text
language sql stable as $$ select lower(coalesce(auth.jwt() ->> 'email', '')) $$;

create or replace function staff_position() returns text
language sql stable security definer set search_path = public as $$
  select position from employees where lower(email) = current_email() and active limit 1
$$;

create or replace function is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select staff_position() is not null
$$;

create or replace function my_client_id() returns text
language sql stable security definer set search_path = public as $$
  select id from clients where user_id = auth.uid() limit 1
$$;

-- Для приложения: 'Директор' / 'Приёмщик' / 'Мастер' / 'Курьер' / 'Клиент' / 'Новый'
create or replace function my_role() returns text
language sql stable security definer set search_path = public as $$
  select coalesce(staff_position(),
                  case when my_client_id() is not null then 'Клиент' else 'Новый' end)
$$;

-- ---------- Автоматика (триггеры) ----------
-- Клиент регистрируется сам: профиль привязывается к его аккаунту и почте
create or replace function trg_clients_bi() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not is_staff() then
    new.user_id := auth.uid();
    new.email   := current_email();
  end if;
  return new;
end $$;
create trigger clients_bi before insert on clients for each row execute function trg_clients_bi();

-- Клиент добавляет устройство только себе
create or replace function trg_devices_bi() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not is_staff() then new.client_id := my_client_id(); end if;
  return new;
end $$;
create trigger devices_bi before insert on devices for each row execute function trg_devices_bi();

-- Заказ: цена из прайса, дата готовности, ограничения для клиента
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
create trigger orders_biu before insert or update on orders for each row execute function trg_orders_biu();

-- ---------- Защита на уровне строк (RLS) ----------
alter table employees enable row level security;
alter table services  enable row level security;
alter table clients   enable row level security;
alter table devices   enable row level security;
alter table orders    enable row level security;
alter table parts     enable row level security;
alter table visits    enable row level security;
alter table reviews   enable row level security;

-- Прайс видят все (даже без входа), меняют сотрудники
create policy services_read  on services for select using (true);
create policy services_write on services for all to authenticated using (is_staff()) with check (is_staff());

-- Сотрудники: видят только сотрудники, меняет директор
create policy employees_read  on employees for select to authenticated using (is_staff());
create policy employees_write on employees for all to authenticated
  using (staff_position() = 'Директор') with check (staff_position() = 'Директор');

-- Клиенты: сотрудник — всех, клиент — только себя
create policy clients_read   on clients for select to authenticated using (is_staff() or user_id = auth.uid());
create policy clients_insert on clients for insert to authenticated
  with check (is_staff() or (user_id = auth.uid() and my_client_id() is null));
create policy clients_update on clients for update to authenticated
  using (is_staff() or user_id = auth.uid()) with check (is_staff() or user_id = auth.uid());
create policy clients_delete on clients for delete to authenticated using (is_staff());

-- Устройства
create policy devices_read   on devices for select to authenticated using (is_staff() or client_id = my_client_id());
create policy devices_insert on devices for insert to authenticated with check (is_staff() or client_id = my_client_id());
create policy devices_update on devices for update to authenticated
  using (is_staff() or client_id = my_client_id()) with check (is_staff() or client_id = my_client_id());
create policy devices_delete on devices for delete to authenticated using (is_staff());

-- Заказы: клиент видит и создаёт только свои, меняют сотрудники
create policy orders_read   on orders for select to authenticated using (is_staff() or client_id = my_client_id());
create policy orders_insert on orders for insert to authenticated with check (is_staff() or client_id = my_client_id());
create policy orders_update on orders for update to authenticated using (is_staff()) with check (is_staff());
create policy orders_delete on orders for delete to authenticated using (is_staff());

-- Склад и выезды — только сотрудники
create policy parts_all  on parts  for all to authenticated using (is_staff()) with check (is_staff());
create policy visits_all on visits for all to authenticated using (is_staff()) with check (is_staff());

-- Отзывы: клиент — на свои выданные заказы
create policy reviews_read on reviews for select to authenticated
  using (is_staff() or exists (select 1 from orders o where o.id = order_id and o.client_id = my_client_id()));
create policy reviews_insert on reviews for insert to authenticated
  with check (is_staff() or exists (select 1 from orders o
              where o.id = order_id and o.client_id = my_client_id() and o.status = 'Выдан'));
create policy reviews_change on reviews for update to authenticated using (is_staff()) with check (is_staff());
create policy reviews_delete on reviews for delete to authenticated using (is_staff());

-- ---------- Хранилище фото ----------
insert into storage.buckets (id, name, public) values ('photos', 'photos', false)
on conflict (id) do nothing;

create policy photos_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'photos' and (storage.foldername(name))[1] = auth.uid()::text);
create policy photos_read on storage.objects for select to authenticated
  using (bucket_id = 'photos' and (is_staff() or (storage.foldername(name))[1] = auth.uid()::text));

-- ---------- Автоматизации (flow в Make): события и журнал ----------
create extension if not exists pg_net;

-- Адреса webhook-ов Make для каждого flow (заполняются после импорта сценариев)
create table flow_hooks (
  flow    text primary key,
  title   text not null,
  url     text,
  enabled boolean not null default true
);

-- Общий журнал: каждый flow пишет сюда результат
create table flow_log (
  id         bigint generated always as identity primary key,
  flow       text not null,
  status     text not null check (status in ('Запущен','Успех','Ошибка')),
  record_id  text,
  details    text,
  created_at timestamptz not null default now()
);

alter table flow_hooks enable row level security;
alter table flow_log   enable row level security;
create policy flow_hooks_director on flow_hooks for all to authenticated
  using (staff_position() = 'Директор') with check (staff_position() = 'Директор');
create policy flow_log_read on flow_log for select to authenticated using (is_staff());

insert into flow_hooks (flow, title) values
  ('F01','Новый заказ → уведомление приёмщику'),
  ('F02','Фото поломки → диагноз ИИ'),
  ('F03','Автоназначение мастера'),
  ('F04','Заказ готов → письмо клиенту от ИИ'),
  ('F05','Скидка > 10% → согласование директора'),
  ('F06','Новый отзыв → тональность ИИ'),
  ('F07','Мало запчастей → заявка поставщику'),
  ('F08','Новый клиент → приветственное письмо'),
  ('F09','Кнопка «Вызвать курьера»'),
  ('F10','Telegram-бот ИИ-приёмщик'),
  ('F11','Фото накладной → склад'),
  ('F12','Ежедневный отчёт директору'),
  ('F13','Напоминание: заказ не забран 3+ дня'),
  ('F14','Еженедельные выводы ИИ');

-- Отправить событие в Make: тип события + запись целиком
create or replace function fire_flow(p_flow text, p_record jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_url text;
begin
  select url into v_url from flow_hooks where flow = p_flow and enabled and url is not null;
  if v_url is null then return; end if;
  perform net.http_post(url := v_url,
                        body := jsonb_build_object('flow', p_flow, 'record', p_record),
                        headers := '{"Content-Type":"application/json"}'::jsonb);
  insert into flow_log (flow, status, record_id, details)
  values (p_flow, 'Запущен', p_record ->> 'id', 'Событие отправлено в Make');
end $$;

revoke execute on function fire_flow(text, jsonb) from public, anon, authenticated;

-- Кнопки приложения («мгновенные» flow) вызывают это
create or replace function run_flow(p_flow text, p_record_id text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_staff() then raise exception 'Только для сотрудников'; end if;
  perform fire_flow(p_flow, jsonb_build_object('id', p_record_id));
end $$;

create or replace function trg_orders_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform fire_flow('F01', to_jsonb(new));
    if new.master_id is null then perform fire_flow('F03', to_jsonb(new)); end if;
  end if;
  if new.photo_path is not null and new.ai_diagnosis is null
     and (tg_op = 'INSERT' or new.photo_path is distinct from old.photo_path) then
    perform fire_flow('F02', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.status = 'Готов' and old.status <> 'Готов' then
    perform fire_flow('F04', to_jsonb(new));
  end if;
  if tg_op = 'UPDATE' and new.discount_status = 'На согласовании' and old.discount_status <> 'На согласовании' then
    perform fire_flow('F05', to_jsonb(new));
  end if;
  return null;
end $$;
create trigger orders_flows after insert or update on orders for each row execute function trg_orders_flows();

-- Скидка больше 10% требует согласования директора
create or replace function trg_orders_discount() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.discount > 10 and new.discount is distinct from old.discount
     and auth.uid() is not null and coalesce(staff_position(), '') <> 'Директор' then
    new.discount_status := 'На согласовании';
  end if;
  return new;
end $$;
create trigger orders_discount before update on orders for each row execute function trg_orders_discount();

create or replace function trg_reviews_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin perform fire_flow('F06', to_jsonb(new)); return null; end $$;
create trigger reviews_flows after insert on reviews for each row execute function trg_reviews_flows();

create or replace function trg_parts_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.qty < new.min_qty and (tg_op = 'INSERT' or old.qty >= old.min_qty) then
    perform fire_flow('F07', to_jsonb(new));
  end if;
  return null;
end $$;
create trigger parts_flows after insert or update on parts for each row execute function trg_parts_flows();

create or replace function trg_clients_flows() returns trigger
language plpgsql security definer set search_path = public as $$
begin perform fire_flow('F08', to_jsonb(new)); return null; end $$;
create trigger clients_flows after insert on clients for each row execute function trg_clients_flows();

-- ---------- Представления для аналитики (учитывают RLS) ----------
create view v_orders_by_status with (security_invoker = true) as
  select status, count(*) as orders, coalesce(sum(total), 0) as revenue
  from orders group by status;

create view v_orders_by_master with (security_invoker = true) as
  select coalesce(e.full_name, 'Не назначен') as master, count(o.id) as orders,
         coalesce(sum(o.total) filter (where o.status = 'Выдан'), 0) as revenue
  from orders o left join employees e on e.id = o.master_id
  group by 1;

create view v_low_stock with (security_invoker = true) as
  select id, name, for_model, qty, min_qty from parts where need_order;

-- ---------- Права доступа через API ----------
-- Новые проекты Supabase не выдают их автоматически. Что именно видно — решает RLS выше.
grant usage on schema public to anon, authenticated;
grant select on services to anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on function my_role(), run_flow(text, text), is_staff(), staff_position(), my_client_id() to authenticated;
grant execute on function my_role() to anon;
revoke execute on function fire_flow(text, jsonb) from public, anon, authenticated;

-- ---------- ИИ-функции для Make (из patch_002_ai.sql) ----------

-- Права для серверного ключа (новые проекты Supabase не выдают их автоматически)
grant usage on schema public to service_role;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- Экранирование текста для вставки внутрь JSON-строки
create or replace function json_escape(t text) returns text
language sql immutable as $$
  select substr(to_json(coalesce(t, ''))::text, 2, length(to_json(coalesce(t, ''))::text) - 2)
$$;

-- Шаг flow: данные заказа + готовая подсказка для Gemini (уже экранированная для JSON)
create or replace function ai_order_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', o.id,
    'photo_path', o.photo_path,
    'prompt_json', json_escape(
      'Ты опытный мастер-диагност сервисного центра FixPoint (ремонт смартфонов, ноутбуков, планшетов). '
      || 'Посмотри на фото и описание клиента и определи вероятную неисправность.' || E'\n'
      || 'Устройство: ' || d.type || ' ' || coalesce(d.brand, '') || ' ' || d.model || E'\n'
      || 'Описание клиента: ' || o.description || E'\n'
      || 'Прайс (id — услуга — тип техники — цена в лари):' || E'\n'
      || (select string_agg(s.id || ' — ' || s.name || ' — ' || s.device_type || ' — ' || s.price, E'\n' order by s.id) from services s) || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"diagnosis": "2–3 предложения на русском языке для клиента: что, вероятно, сломано и что нужно сделать", '
      || '"category": "одно из: Экран, Аккумулятор, Разъём/зарядка, Перегрев, Клавиатура, Память/SSD, Корпус/стекло, Другое", '
      || '"service_id": "id подходящей услуги из прайса (например S01) или null"}'
    )
  )
  from orders o join devices d on d.id = o.device_id
  where o.id = p_id
$$;

-- Шаг flow: принять ответ Gemini целиком (сырой текст), разобрать и записать в заказ.
-- Номер заказа приходит в заголовке x-order-id. Ошибки тоже пишутся в журнал.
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
    ai_status     = 'Готово'
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Успех', v_id, coalesce(v_res ->> 'category', '') || ': ' || left(coalesce(v_res ->> 'diagnosis', ''), 300));
  return v_res;
exception when others then
  update orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F02', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 300));
  return jsonb_build_object('error', sqlerrm);
end $$;

revoke execute on function ai_order_context(text) from public, anon, authenticated;
revoke execute on function ai_save_diagnosis(text) from public, anon, authenticated;
grant execute on function ai_order_context(text), ai_save_diagnosis(text), json_escape(text) to service_role;

-- ---------- Тестовые данные ----------
insert into employees values
  ('E01','Гиоргий Беридзе','Директор','—','+995 555 100 001','director@fixpoint.ge',30,true),
  ('E02','Нино Капанадзе','Приёмщик','—','+995 555 100 002','reception@fixpoint.ge',15,true),
  ('E03','Давид Ломидзе','Мастер','Смартфоны','+995 555 100 003','master1@fixpoint.ge',22,true),
  ('E04','Леван Маисурадзе','Мастер','Ноутбуки','+995 555 100 004','master2@fixpoint.ge',24,true),
  ('E05','Анна Гелашвили','Мастер','Планшеты','+995 555 100 005','master3@fixpoint.ge',22,true),
  ('E06','Сандро Чхеидзе','Курьер','—','+995 555 100 006','courier@fixpoint.ge',12,true);

insert into services values
  ('S01','Замена экрана','Смартфон',180,2),
  ('S02','Замена аккумулятора','Смартфон',90,1),
  ('S03','Замена разъёма зарядки','Смартфон',70,2),
  ('S04','Чистка и замена термопасты','Ноутбук',80,3),
  ('S05','Замена клавиатуры','Ноутбук',150,4),
  ('S06','Установка SSD + перенос данных','Ноутбук',120,3),
  ('S07','Замена стекла','Планшет',140,3),
  ('S08','Диагностика','Любая',20,1);

insert into clients (id, full_name, phone, email, address, client_type, company, registered_at) values
  ('C001','Мариам Джапаридзе','+995 599 201 001','mariam@mail.ge','Тбилиси, пр. Руставели 12','Частный',null,'2026-11-02'),
  ('C002','Ираклий Церетели','+995 599 201 002','irakli@mail.ge','Тбилиси, ул. Пекина 34','Частный',null,'2026-11-05'),
  ('C003','Тамар Абашидзе','+995 599 201 003','t.abashidze@techsoft.ge','Тбилиси, ул. Казбеги 21','Корпоративный','TechSoft','2026-11-10'),
  ('C004','Лука Квеселава','+995 599 201 004','luka@mail.ge','Тбилиси, ул. Важе-Пшавела 45','Частный',null,'2026-11-18'),
  ('C005','Эка Гогоберидзе','+995 599 201 005','eka@cafe-tbilisi.ge','Тбилиси, ул. Марджанишвили 8','Корпоративный','Cafe Tbilisi','2026-12-01'),
  ('C006','Георгий Кобахидзе','+995 599 201 006','giorgi@mail.ge','Тбилиси, ул. Палиашвили 17','Частный',null,'2026-12-05');

insert into devices (id, client_id, type, brand, model, serial_imei, color) values
  ('D001','C001','Смартфон','Apple','iPhone 13','356789104512345','Синий'),
  ('D002','C002','Ноутбук','Lenovo','ThinkPad E14','PF3KX9A2','Чёрный'),
  ('D003','C003','Ноутбук','Apple','MacBook Air M1','C02DX1Y2Q6L4','Серый'),
  ('D004','C004','Смартфон','Samsung','Galaxy S22','352938112233445','Белый'),
  ('D005','C005','Планшет','Apple','iPad 9','DMPXK2L3Q1GC','Серебристый'),
  ('D006','C006','Смартфон','Xiaomi','Redmi Note 12','861234056789012','Чёрный');

insert into orders (id, received_at, client_id, device_id, service_id, description, master_id, status, urgency, discount, ready_date, client_notified) values
  ('R001','2026-12-01','C001','D001','S01','Разбит экран после падения','E03','Выдан','Обычная',0,'2026-12-01',true),
  ('R002','2026-12-03','C002','D002','S04','Сильно греется и выключается','E04','Выдан','Обычная',0,'2026-12-04',true),
  ('R003','2026-12-08','C003','D003','S06','Мало места, нужен SSD больше','E04','Готов','Срочная',10,'2026-12-09',false),
  ('R004','2026-12-10','C004','D004','S02','Батарея держит 3 часа','E03','Ремонт','Обычная',0,null,false),
  ('R005','2026-12-11','C005','D005','S07','Трещина на стекле','E05','Диагностика','Обычная',10,null,false),
  ('R006','2026-12-13','C006','D006','S03','Не заряжается',null,'Принят','Срочная',0,null,false);

insert into parts (id, name, for_model, qty, min_qty, purchase_price) values
  ('P001','Экран iPhone 13','iPhone 13',3,2,95),
  ('P002','Аккумулятор Galaxy S22','Galaxy S22',1,2,35),
  ('P003','Разъём USB-C Xiaomi','Redmi Note 12',5,3,8),
  ('P004','Термопаста Arctic MX-4','Ноутбуки',10,4,12),
  ('P005','SSD 512 ГБ NVMe','Ноутбуки',2,2,110),
  ('P006','Стекло iPad 9','iPad 9',0,1,60);

insert into visits (id, order_id, kind, address, lat, lng, visit_date, courier_id, status) values
  ('V001','R001','Доставить','Тбилиси, пр. Руставели 12',41.7006,44.7980,'2026-12-01','E06','Выполнен'),
  ('V002','R003','Забрать','Тбилиси, ул. Казбеги 21',41.7266,44.7517,'2026-12-08','E06','Выполнен'),
  ('V003','R003','Доставить','Тбилиси, ул. Казбеги 21',41.7266,44.7517,'2026-12-14','E06','Запланирован'),
  ('V004','R005','Забрать','Тбилиси, ул. Марджанишвили 8',41.7096,44.8019,'2026-12-11','E06','Выполнен');

insert into reviews (id, order_id, rating, text, created_at) values
  ('F001','R001',5,'Экран поменяли за два часа, всё отлично, спасибо!','2026-12-02'),
  ('F002','R002',3,'Ноутбук больше не греется, но ждал дольше, чем обещали.','2026-12-05');

-- ============================================================
--  ПОСЛЕДНИЙ ШАГ: сделать себя директором.
--  Замените адрес в кавычках на свою почту и выполните ОТДЕЛЬНО:
--
--  update employees set email = 'ВАША_ПОЧТА@gmail.com' where id = 'E01';
-- ============================================================
