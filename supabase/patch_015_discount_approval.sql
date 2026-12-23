-- Патч 015: F05 «Скидка больше 10% → согласование директора». Безопасно запускать повторно.
-- Приёмщик ставит скидку больше 10% → заказ уходит «На согласовании» → n8n просит Gemini оценить
-- скидку по истории клиента (сколько заказов, на какую сумму, какие отзывы) → директор получает
-- в Telegram заявку с рекомендацией ИИ и решает в приложении: «Одобрить» или «Отклонить».

alter table orders add column if not exists discount_ai_advice text;
alter table orders add column if not exists discount_requested_at timestamptz;
alter table orders add column if not exists discount_decided_at timestamptz;

-- Скидка больше 10% всегда требует согласования (раньше проверка работала только для входа через Supabase Auth)
create or replace function trg_orders_discount() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- решение директора (discount_decide) ставит статус само — триггер его не трогает
  if coalesce(current_setting('fixpoint.discount_decision', true), '') <> '' then
    return new;
  end if;
  if tg_op = 'INSERT' or new.discount is distinct from old.discount then
    if new.discount > 10 then
      new.discount_status := 'На согласовании';
      new.discount_requested_at := now();
      new.discount_ai_advice := null;
    elsif new.discount <= 10 then
      new.discount_status := 'Не требуется';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists orders_discount on orders;
create trigger orders_discount before insert or update on orders for each row execute function trg_orders_discount();

-- ---------- Шаг 1 в n8n: заказ, история клиента + подсказка ----------
create or replace function discount_context(p_id text) returns jsonb
language sql stable security definer set search_path = public as $$
  with o as (select * from orders where id = p_id),
  h as (
    select count(*) filter (where x.id <> p_id) as orders_before,
           coalesce(sum(coalesce(x.total, x.price)) filter (where x.id <> p_id and x.status = 'Выдан'), 0) as spent,
           (select round(avg(r.rating), 1) from reviews r join orders y on y.id = r.order_id where y.client_id = (select client_id from o)) as avg_rating,
           (select count(*) from reviews r join orders y on y.id = r.order_id
             where y.client_id = (select client_id from o) and r.ai_sentiment = 'Негативный') as negative_reviews
    from orders x where x.client_id = (select client_id from o)
  )
  select jsonb_build_object(
    'id', o.id,
    'prompt_json', json_escape(
      'Ты финансовый помощник директора сервисного центра FixPoint. Приёмщик просит скидку больше 10%, '
      || 'дай директору рекомендацию.' || E'\n'
      || 'Заказ ' || o.id || ': ' || coalesce(s.name, 'ремонт') || ', цена ' || coalesce(o.price, s.price, 0) || ' ₾, '
      || 'запрошенная скидка ' || o.discount || '% (это ' || round(coalesce(o.price, s.price, 0) * o.discount / 100.0, 2) || ' ₾).' || E'\n'
      || 'Клиент: ' || c.full_name || ', тип: ' || c.client_type || coalesce(' (' || c.company || ')', '')
      || ', с нами с ' || to_char(c.registered_at, 'DD.MM.YYYY') || E'\n'
      || 'История: заказов до этого ' || h.orders_before || ', оплачено ' || h.spent || ' ₾, '
      || 'средняя оценка в отзывах ' || coalesce(h.avg_rating::text, 'нет отзывов') || ', негативных отзывов ' || h.negative_reviews || E'\n'
      || 'Правила: постоянным и корпоративным клиентам и после негативного опыта скидку можно одобрить; '
      || 'новому клиенту без причин лучше предложить не больше 10%.' || E'\n'
      || 'Ответь строго JSON-объектом без пояснений: '
      || '{"decision": "одно из: Одобрить, Отклонить, Снизить", "suggested_percent": число, "reason": "1–2 предложения на русском"}'
    )
  )
  from o join clients c on c.id = o.client_id left join services s on s.id = o.service_id, h
$$;

-- ---------- Шаг 2 в n8n: сохранить рекомендацию и вернуть текст для Telegram ----------
create or replace function discount_save(text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id text := coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-order-id';
  v_res jsonb; v_adv text; r record;
begin
  begin
    v_res := gemini_json($1);
    v_adv := coalesce(v_res ->> 'decision', '—')
             || case when v_res ->> 'decision' = 'Снизить' then ' до ' || coalesce(v_res ->> 'suggested_percent', '10') || '%' else '' end
             || '. ' || coalesce(v_res ->> 'reason', '');
    insert into flow_log (flow, status, record_id, details) values ('F05', 'Успех', v_id, 'Рекомендация ИИ: ' || v_adv);
  exception when others then
    v_adv := 'ИИ не смог дать рекомендацию (' || left(sqlerrm, 120) || ')';
    insert into flow_log (flow, status, record_id, details) values ('F05', 'Ошибка', v_id, sqlerrm);
  end;
  update orders set discount_ai_advice = v_adv where id = v_id;

  select o.id, o.discount, coalesce(o.price, s.price, 0) as price, c.full_name, c.client_type, s.name as service into r
  from orders o join clients c on c.id = o.client_id left join services s on s.id = o.service_id where o.id = v_id;
  return jsonb_build_object(
    'chat_id', (select nullif(trim(value), '') from app_settings where key = 'telegram_chat_id'),
    'text', '💸 Скидка на согласование · заказ ' || r.id || E'\n'
      || '👤 ' || r.full_name || ' (' || r.client_type || ')' || E'\n'
      || '🔧 ' || coalesce(r.service, 'ремонт') || ' — ' || r.price || ' ₾' || E'\n'
      || '🏷 Просят скидку ' || r.discount || '% → к оплате ' || round(r.price * (1 - r.discount / 100.0), 2) || ' ₾' || E'\n'
      || '🤖 Рекомендация ИИ: ' || v_adv || E'\n'
      || '👉 Решение: FixPoint Сервис → «Скидки» → Одобрить / Отклонить');
end $$;

-- ---------- Кнопки директора в Budibase ----------
create or replace function discount_decide(p_id text, p_decision text) returns text
language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  select * into o from orders where id = p_id;
  if not found then return 'Заказ не найден'; end if;
  if o.discount_status <> 'На согласовании' then return 'Скидка по заказу ' || p_id || ' не ждёт согласования'; end if;
  perform set_config('fixpoint.discount_decision', p_decision, true);
  if p_decision = 'Одобрено' then
    update orders set discount_status = 'Одобрено', discount_decided_at = now() where id = p_id;
  elsif p_decision = 'Отклонено' then
    update orders set discount_status = 'Отклонено', discount = 10, discount_decided_at = now() where id = p_id;
  else
    return 'Неизвестное решение';
  end if;
  insert into flow_log (flow, status, record_id, details)
  values ('F05', 'Успех', p_id, 'Директор: ' || p_decision
          || case when p_decision = 'Отклонено' then ' (скидка снижена до 10%)' else ' (скидка ' || o.discount || '%)' end);
  return case when p_decision = 'Одобрено' then 'Скидка ' || o.discount || '% по заказу ' || p_id || ' одобрена'
              else 'Скидка по заказу ' || p_id || ' отклонена, оставлено 10%' end;
end $$;

revoke execute on function discount_context(text), discount_save(text), discount_decide(text, text) from public, anon, authenticated;
grant execute on function discount_context(text), discount_save(text), discount_decide(text, text) to service_role;
