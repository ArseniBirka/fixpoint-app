-- Патч 009: очередь событий для n8n. Безопасно запускать повторно.
-- Supabase работает в облаке и не может достучаться до n8n на ноутбуке, поэтому база кладёт
-- каждое событие в очередь, а n8n по расписанию забирает свои события (каждый flow — свои).
-- Если n8n выключен, события ждут в очереди и обрабатываются после запуска.

create table if not exists flow_queue (
  id         bigint generated always as identity primary key,
  flow       text not null,
  record     jsonb not null,
  status     text not null default 'Ожидает' check (status in ('Ожидает','Передано')),
  created_at timestamptz not null default now(),
  taken_at   timestamptz
);
create index if not exists flow_queue_wait on flow_queue (flow, id) where status = 'Ожидает';
alter table flow_queue enable row level security;

create or replace function fire_flow(p_flow text, p_record jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from flow_hooks where flow = p_flow and enabled) then return; end if;
  insert into flow_queue (flow, record) values (p_flow, p_record);
  insert into flow_log (flow, status, record_id, details)
  values (p_flow, 'Запущен', p_record ->> 'id', 'Событие поставлено в очередь n8n');
end $$;

-- n8n забирает до p_limit событий своего flow; каждое отдаётся ровно один раз
create or replace function flow_take(p_flow text, p_limit int default 5) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  with picked as (
    select id from flow_queue
    where flow = p_flow and status = 'Ожидает'
    order by id limit greatest(1, least(p_limit, 20))
    for update skip locked
  ), upd as (
    update flow_queue q set status = 'Передано', taken_at = now()
    from picked where q.id = picked.id
    returning q.id, q.record
  )
  select coalesce(jsonb_agg(jsonb_build_object('queue_id', id, 'record', record) order by id), '[]'::jsonb)
  into v from upd;
  return v;
end $$;

-- старые записи очереди старше 30 дней не нужны
create or replace function flow_queue_cleanup() returns void
language sql security definer set search_path = public as $$
  delete from flow_queue where status = 'Передано' and taken_at < now() - interval '30 days';
$$;

update flow_hooks set url = null;
comment on column flow_hooks.url is 'Не используется: с патча 009 события идут через очередь flow_queue для n8n';

revoke execute on function flow_take(text, int), flow_queue_cleanup() from public, anon, authenticated;
grant execute on function flow_take(text, int), flow_queue_cleanup() to service_role;
grant select on flow_queue to service_role;
