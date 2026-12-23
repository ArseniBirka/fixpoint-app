-- Патч 007: F07 «Мало запчастей → заявка поставщику». Безопасно запускать повторно.
-- База сама считает, сколько заказать (минимальный остаток, резерв и заказы, которые ждут деталь),
-- создаёт заявку, а ИИ (Gemini через Make) пишет письмо поставщику.
-- Кладовщик отправляет письмо и нажимает «Получено»: склад пополняется, ждущие заказы получают резерв.

-- ---------- Поставщики ----------
create table if not exists suppliers (
  id       text primary key,
  name     text not null,
  email    text,
  phone    text,
  supplies text
);
insert into suppliers (id, name, email, phone, supplies) values
  ('SP1', 'GSM Parts Tbilisi', 'orders@gsmparts.example', '+995 32 200 11 22', 'Смартфоны, планшеты'),
  ('SP2', 'Laptop Service GE', 'sales@laptopservice.example', '+995 32 200 33 44', 'Ноутбуки')
on conflict (id) do nothing;

alter table parts add column if not exists supplier_id text references suppliers(id);
update parts set supplier_id = case when for_model = 'Ноутбуки' then 'SP2' else 'SP1' end
where supplier_id is null;

-- ---------- Заявки поставщикам ----------
create sequence if not exists purchase_seq start 1;
create table if not exists purchase_orders (
  id          text primary key default 'Z' || lpad(nextval('purchase_seq')::text, 3, '0'),
  part_id     text not null references parts(id),
  supplier_id text references suppliers(id),
  qty         int  not null check (qty > 0),
  total       numeric(10,2),
  waiting     int  not null default 0,
  reason      text,
  status      text not null default 'Новая' check (status in ('Новая','Отправлена','Получена','Отменена')),
  ai_status   text not null default 'В очереди' check (ai_status in ('В очереди','Готово','Ошибка')),
  subject     text,
  letter      text,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  received_at timestamptz
);
alter table purchase_orders enable row level security;

-- Разбор ответа Gemini (общий для всех flow с ИИ): текст из всех частей ответа → JSON-объект
create or replace function gemini_json(p_body text) returns jsonb
language plpgsql immutable set search_path = public as $$
declare v_body jsonb := p_body::jsonb; v_txt text; v_res jsonb;
begin
  if v_body ? 'data' and not v_body ? 'candidates' then v_body := v_body -> 'data'; end if;
  if v_body ? 'error' then
    raise exception 'Gemini: % %', v_body #>> '{error,code}', v_body #>> '{error,message}';
  end if;
  select string_agg(p ->> 'text', '' order by ord) into v_txt
  from jsonb_array_elements(v_body #> '{candidates,0,content,parts}') with ordinality as t(p, ord)
  where coalesce((p ->> 'thought')::boolean, false) = false and p ? 'text';
  v_res := regexp_replace(trim(v_txt), '^```(json)?|```$', '', 'g')::jsonb;
  if jsonb_typeof(v_res) = 'array' then v_res := v_res -> 0; end if;
  return v_res;
end $$;

-- ---------- Шаг 1 в Make: подготовить заявку ----------
create or replace function po_prepare(p_part text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p parts; s suppliers; v_wait int; v_qty int; v_po text;
begin
  select * into p from parts where id = p_part;
  if not found then
    return jsonb_build_object('skip', true, 'reason', 'Запчасть не найдена');
  end if;
  if exists (select 1 from purchase_orders where part_id = p_part and status in ('Новая','Отправлена')) then
    insert into flow_log (flow, status, record_id, details)
    values ('F07', 'Успех', p_part, 'Заявка на эту запчасть уже открыта, новая не нужна');
    return jsonb_build_object('skip', true, 'reason', 'Заявка уже открыта');
  end if;

  select count(*) into v_wait from orders
  where ai_part_id = p_part and ai_accepted_at is not null and not part_reserved
    and status not in ('Готов','Выдан');
  -- до двух минимальных остатков на полке + детали для ждущих заказов
  v_qty := greatest(p.min_qty * 2 - (p.qty - p.reserved), 0) + v_wait;
  if v_qty <= 0 then
    return jsonb_build_object('skip', true, 'reason', 'Запаса достаточно');
  end if;
  select * into s from suppliers where id = p.supplier_id;

  insert into purchase_orders (part_id, supplier_id, qty, total, waiting, reason)
  values (p_part, p.supplier_id, v_qty, v_qty * coalesce(p.purchase_price, 0), v_wait,
          'Остаток ' || p.qty || ' шт. (в резерве ' || p.reserved || '), минимум ' || p.min_qty
          || case when v_wait > 0 then ', ждут заказы: ' || v_wait else '' end)
  returning id into v_po;

  return jsonb_build_object(
    'skip', false,
    'po_id', v_po,
    'prompt_json', json_escape(
      'Ты кладовщик сервисного центра FixPoint (Тбилиси, ремонт смартфонов, ноутбуков и планшетов). '
      || 'Напиши короткое деловое письмо поставщику на русском языке с заявкой на поставку.' || E'\n'
      || 'Поставщик: ' || coalesce(s.name, 'поставщик') || E'\n'
      || 'Номер заявки: ' || v_po || E'\n'
      || 'Запчасть: ' || p.name || ' (для ' || coalesce(p.for_model, '—') || ')' || E'\n'
      || 'Количество: ' || v_qty || ' шт., ориентировочная закупочная цена ' || coalesce(p.purchase_price, 0) || ' ₾ за штуку' || E'\n'
      || 'Срочность: ' || case when v_wait > 0 then 'высокая, деталь ждут ' || v_wait || ' клиентских заказа' else 'обычная, пополнение склада' end || E'\n'
      || 'Попроси подтвердить наличие, цену и срок поставки. Подпись: «Склад FixPoint». '
      || 'Не придумывай телефоны, адреса и реквизиты.' || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: {"subject": "тема письма", "letter": "текст письма"}'
    )
  );
end $$;

-- ---------- Шаг 2 в Make: сохранить письмо от ИИ ----------
create or replace function po_save_letter(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id  text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-po-id';
  v_res jsonb;
begin
  v_res := gemini_json($1);
  if coalesce(v_res ->> 'letter', '') = '' then
    raise exception 'ИИ вернул пустое письмо';
  end if;
  update purchase_orders set subject = left(v_res ->> 'subject', 200), letter = v_res ->> 'letter', ai_status = 'Готово'
  where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F07', 'Успех', v_id, 'Заявка и письмо поставщику готовы: ' || coalesce(v_res ->> 'subject', ''));
  return v_res;
exception when others then
  update purchase_orders set ai_status = 'Ошибка' where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F07', 'Ошибка', v_id, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
  return jsonb_build_object('error', sqlerrm);
end $$;

-- ---------- Кнопки в приложении: «Отправлена», «Получено», «Отменить» ----------
create or replace function po_set_status(p_id text, p_status text) returns text
language plpgsql security definer set search_path = public as $$
declare z purchase_orders; v_left int; v_done int := 0; o record;
begin
  select * into z from purchase_orders where id = p_id for update;
  if not found then return 'Заявка не найдена'; end if;

  if p_status = 'Отправлена' and z.status = 'Новая' then
    update purchase_orders set status = 'Отправлена', sent_at = now() where id = p_id;
    return 'Заявка ' || p_id || ' отмечена как отправленная';

  elsif p_status = 'Получена' and z.status in ('Новая','Отправлена') then
    update purchase_orders set status = 'Получена', received_at = now() where id = p_id;
    update parts set qty = qty + z.qty where id = z.part_id;
    -- раздать новые детали заказам, которые их ждут (сначала срочные, потом по времени)
    select qty - reserved into v_left from parts where id = z.part_id;
    for o in
      select id from orders
      where ai_part_id = z.part_id and ai_accepted_at is not null and not part_reserved
        and status not in ('Готов','Выдан')
      order by (urgency = 'Срочная') desc, created_at
    loop
      exit when v_left <= 0;
      update orders set part_reserved = true where id = o.id;
      update parts set reserved = reserved + 1 where id = z.part_id;
      v_left := v_left - 1; v_done := v_done + 1;
    end loop;
    insert into flow_log (flow, status, record_id, details)
    values ('F07', 'Успех', p_id, 'Поставка получена: +' || z.qty || ' шт. на склад'
            || case when v_done > 0 then ', зарезервировано для заказов: ' || v_done else '' end);
    return 'Поставка оприходована: +' || z.qty || ' шт.'
           || case when v_done > 0 then ', зарезервировано для ' || v_done || ' заказ(ов)' else '' end;

  elsif p_status = 'Отменена' and z.status in ('Новая','Отправлена') then
    update purchase_orders set status = 'Отменена' where id = p_id;
    return 'Заявка ' || p_id || ' отменена';
  end if;
  return 'Для заявки в статусе «' || z.status || '» это действие недоступно';
end $$;

-- ---------- Права: функции только для сервера (Make ходит с секретным ключом) ----------
revoke execute on function gemini_json(text), po_prepare(text), po_save_letter(text), po_set_status(text, text)
  from public, anon, authenticated;
grant execute on function gemini_json(text), po_prepare(text), po_save_letter(text), po_set_status(text, text)
  to service_role;
grant select on suppliers, purchase_orders to service_role;
