-- Патч 020: F11 «Фото накладной → склад». Безопасно запускать повторно.
-- Приёмщик открывает форму «📷 Загрузить накладную» (кнопка на экране «Склад») и прикладывает фото →
-- n8n отправляет фото и список запчастей склада в Gemini → ИИ распознаёт поставщика, номер, позиции
-- и сам сопоставляет их с запчастями склада → база пополняет остатки и закрывает открытые заявки
-- поставщикам (F07) → результат показывается на экране и уходит в Telegram.

create sequence if not exists invoice_seq;
create table if not exists invoices (
  id           text primary key default 'N' || lpad(nextval('invoice_seq')::text, 3, '0'),
  supplier     text,
  invoice_no   text,
  invoice_date text,
  total        numeric(10,2),
  items        jsonb,
  result       text,
  created_at   timestamptz not null default now()
);
alter table invoices enable row level security;

-- ---------- Шаг 1 в n8n: подсказка со справочником склада ----------
create or replace function invoice_prompt() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('prompt_json', json_escape(
    'Ты кладовщик сервисного центра FixPoint. На фото — накладная поставщика запчастей. '
    || 'Распознай её и сопоставь каждую позицию с запчастью нашего склада.' || E'\n'
    || 'Справочник склада (id — название — для какой модели):' || E'\n'
    || (select string_agg(id || ' — ' || name || ' — ' || coalesce(for_model, '—'), E'\n' order by id) from parts) || E'\n'
    || 'Если позиция явно соответствует запчасти из справочника — укажи её id, иначе part_id = null. Не угадывай.' || E'\n'
    || 'Если на фото не накладная — верни items: [] и note с объяснением.' || E'\n'
    || 'Ответь строго JSON-объектом без пояснений: '
    || '{"supplier": "поставщик или null", "invoice_no": "номер или null", "date": "дата как на документе или null", '
    || '"items": [{"name": "наименование как в накладной", "qty": целое число, "price": цена за штуку или null, "part_id": "P001 или null"}], '
    || '"total": итоговая сумма или null, "note": "замечания, если есть"}'
  ))
$$;

-- ---------- Шаг 2 в n8n: оприходовать ----------
create or replace function invoice_apply(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_res jsonb; it jsonb; p parts; z purchase_orders; v_id text; v_qty int;
  v_ok text := ''; v_miss text := ''; v_po text := ''; n_ok int := 0; n_miss int := 0; v_text text;
begin
  begin
    v_res := gemini_json($1);
  exception when others then
    insert into flow_log (flow, status, record_id, details) values ('F11', 'Ошибка', null, sqlerrm || ' | ответ: ' || left(coalesce($1, ''), 1500));
    return jsonb_build_object('ok', false, 'chat_id', null,
      'text', 'Не удалось распознать накладную: ' || left(sqlerrm, 200) || '. Попробуйте ещё раз или сфотографируйте чётче.');
  end;

  insert into invoices (supplier, invoice_no, invoice_date, total, items)
  values (v_res ->> 'supplier', v_res ->> 'invoice_no', v_res ->> 'date',
          case when (v_res ->> 'total') ~ '^[0-9]+(\.[0-9]+)?$' then (v_res ->> 'total')::numeric end,
          coalesce(v_res -> 'items', '[]'::jsonb))
  returning id into v_id;

  for it in select * from jsonb_array_elements(coalesce(v_res -> 'items', '[]'::jsonb)) loop
    v_qty := case when (it ->> 'qty') ~ '^[0-9]+$' then (it ->> 'qty')::int else 0 end;
    select * into p from parts where id = it ->> 'part_id';
    if found and v_qty > 0 then
      -- есть открытая заявка поставщику на эту запчасть → закрываем её (она сама добавит своё количество)
      select * into z from purchase_orders where part_id = p.id and status in ('Новая','Отправлена') order by created_at limit 1;
      if found then
        perform po_set_status(z.id, 'Получена');
        if v_qty <> z.qty then
          update parts set qty = greatest(qty + (v_qty - z.qty), 0) where id = p.id;
        end if;
        v_po := v_po || ', ' || z.id;
      else
        update parts set qty = qty + v_qty where id = p.id;
      end if;
      n_ok := n_ok + 1;
      v_ok := v_ok || E'\n' || '✅ ' || p.name || coalesce(' (' || p.for_model || ')', '') || ': +' || v_qty || ' шт. → на складе '
              || (select qty from parts where id = p.id);
    else
      n_miss := n_miss + 1;
      v_miss := v_miss || E'\n' || '❓ ' || coalesce(it ->> 'name', '?') || ' — ' || coalesce(it ->> 'qty', '?') || ' шт.';
    end if;
  end loop;

  v_text := '🧾 Накладная ' || v_id || coalesce(' · №' || (v_res ->> 'invoice_no'), '') || coalesce(' от ' || (v_res ->> 'date'), '') || E'\n'
    || '🏭 Поставщик: ' || coalesce(v_res ->> 'supplier', 'не распознан')
    || coalesce(' · сумма ' || (v_res ->> 'total') || ' ₾', '') || E'\n'
    || case when n_ok > 0 then E'\n📦 Оприходовано (' || n_ok || '):' || v_ok || E'\n' else '' end
    || case when v_po <> '' then E'\n📨 Закрыты заявки поставщикам: ' || substr(v_po, 3) || E'\n' else '' end
    || case when n_miss > 0 then E'\n⚠️ Не нашли на складе (' || n_miss || ') — добавьте вручную:' || v_miss || E'\n' else '' end
    || case when n_ok = 0 and n_miss = 0 then E'\n' || coalesce(v_res ->> 'note', 'Позиции не распознаны.') else '' end;

  update invoices set result = v_text where id = v_id;
  insert into flow_log (flow, status, record_id, details)
  values ('F11', case when n_ok > 0 then 'Успех' else 'Ошибка' end, v_id,
          'Оприходовано позиций: ' || n_ok || ', не найдено: ' || n_miss || coalesce(', поставщик ' || (v_res ->> 'supplier'), ''));
  return jsonb_build_object('ok', n_ok > 0, 'text', v_text,
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'));
end $$;

revoke execute on function invoice_prompt(), invoice_apply(text) from public, anon, authenticated;
grant execute on function invoice_prompt(), invoice_apply(text) to service_role;
update flow_hooks set title = 'Фото накладной → склад (ИИ)', enabled = true where flow = 'F11';
