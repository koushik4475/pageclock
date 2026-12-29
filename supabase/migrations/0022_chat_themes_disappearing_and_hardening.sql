-- PageClock Chat v3:
--   • Disappearing messages (Off / 24h / 7d / 90d) via friend_chat_settings
--   • Server-enforced expires_at on friend_chat_messages (BEFORE INSERT trigger)
--   • Updated unread counts excluding expired rows
--   • Optional pg_cron batched purge (safely guarded if pg_cron isn't enabled)
--   • Idempotent, zero breaking changes to existing chats or v1.0.2+527 clients.

-- 1. expires_at column on friend_chat_messages
alter table public.friend_chat_messages
  add column if not exists expires_at timestamptz;

create index if not exists friend_chat_expires_at_idx
  on public.friend_chat_messages (expires_at)
  where expires_at is not null;

-- 2. Shared disappearing-message timer settings per thread
create table if not exists public.friend_chat_settings (
  thread_id text primary key,
  user_a uuid not null references auth.users on delete cascade,
  user_b uuid not null references auth.users on delete cascade,
  disappear_after_seconds integer not null default 0
    check (disappear_after_seconds in (0, 86400, 604800, 7776000)),
  updated_by uuid references auth.users on delete set null,
  updated_at timestamptz not null default now(),
  check (user_a < user_b)
);

alter table public.friend_chat_settings enable row level security;
revoke all on public.friend_chat_settings from public, anon, authenticated;
grant select on public.friend_chat_settings to authenticated;

drop policy if exists friend_chat_settings_read on public.friend_chat_settings;
create policy friend_chat_settings_read on public.friend_chat_settings
  for select to authenticated
  using ((select auth.uid()) in (user_a, user_b));

do $$
begin
  alter publication supabase_realtime add table public.friend_chat_settings;
exception when duplicate_object then null;
end $$;

-- 3. Update BEFORE INSERT trigger to compute server-authoritative expires_at
create or replace function public.friend_chat_enforce_insert_defaults()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ttl integer := 0;
  v_tid text := least(new.sender::text, new.recipient::text) || ':' || greatest(new.sender::text, new.recipient::text);
begin
  new.created_at := now();
  new.delivered_at := null;
  new.read_at := null;
  new.edited_at := null;
  new.deleted_at := null;

  select s.disappear_after_seconds into v_ttl
    from public.friend_chat_settings s
   where s.thread_id = v_tid;

  if coalesce(v_ttl, 0) > 0 then
    new.expires_at := now() + make_interval(secs => v_ttl);
  else
    new.expires_at := null;
  end if;

  return new;
end;
$$;

revoke all on function public.friend_chat_enforce_insert_defaults() from public, anon, authenticated;

-- 4. RPC: set disappearing message timer (accepted friends only)
create or replace function public.friend_chat_set_disappear_timer(
  other uuid,
  p_seconds integer
)
returns public.friend_chat_settings
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_a uuid;
  v_b uuid;
  v_tid text;
  v_row public.friend_chat_settings;
begin
  if me is null then
    raise insufficient_privilege;
  end if;
  if other is null or other = me then
    raise exception 'Invalid peer';
  end if;
  if p_seconds not in (0, 86400, 604800, 7776000) then
    raise exception 'Timer must be 0 (off), 86400 (24h), 604800 (7d), or 7776000 (90d)';
  end if;
  if not exists (
    select 1
      from public.friend_links f
     where f.status = 'accepted'
       and f.user_a = least(me, other)
       and f.user_b = greatest(me, other)
  ) then
    raise exception 'You can only update settings with accepted friends';
  end if;

  v_a := least(me, other);
  v_b := greatest(me, other);
  v_tid := v_a::text || ':' || v_b::text;

  insert into public.friend_chat_settings (thread_id, user_a, user_b, disappear_after_seconds, updated_by, updated_at)
  values (v_tid, v_a, v_b, p_seconds, me, now())
  on conflict (thread_id)
  do update set disappear_after_seconds = excluded.disappear_after_seconds,
                updated_by = excluded.updated_by,
                updated_at = now()
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.friend_chat_set_disappear_timer(uuid, integer) from public, anon;
grant execute on function public.friend_chat_set_disappear_timer(uuid, integer) to authenticated;

-- 5. Update unread counts to also exclude expired messages
create or replace function public.friend_chat_unread_counts()
returns table(friend_id uuid, unread_count bigint)
language sql
security definer
set search_path = ''
as $$
  select
    m.sender as friend_id,
    count(*)::bigint as unread_count
  from public.friend_chat_messages m
  join public.friend_links f
    on f.status = 'accepted'
   and f.user_a = least(m.sender, m.recipient)
   and f.user_b = greatest(m.sender, m.recipient)
  where auth.uid() is not null
    and m.recipient = auth.uid()
    and m.read_at is null
    and m.deleted_at is null
    and (m.expires_at is null or m.expires_at > now())
    and not exists (
      select 1
        from public.friend_chat_hidden h
       where h.user_id = auth.uid()
         and h.message_id = m.id
    )
  group by m.sender;
$$;

revoke all on function public.friend_chat_unread_counts() from public, anon;
grant execute on function public.friend_chat_unread_counts() to authenticated;

-- 6. Safe batched purge function + optional pg_cron schedule
create or replace function public.purge_expired_friend_messages()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  total_deleted integer := 0;
  batch_deleted integer := 0;
begin
  loop
    delete from public.friend_chat_messages
     where id in (
       select id
         from public.friend_chat_messages
        where expires_at is not null
          and expires_at <= now()
        limit 5000
        for update skip locked
     );
    get diagnostics batch_deleted = row_count;
    total_deleted := total_deleted + batch_deleted;
    exit when batch_deleted < 5000;
  end loop;
  return total_deleted;
end;
$$;

revoke all on function public.purge_expired_friend_messages() from public, anon, authenticated;

do $$
begin
  perform cron.schedule(
    'purge-expired-pageclock-messages',
    '*/5 * * * *',
    'select public.purge_expired_friend_messages();'
  );
exception when others then
  raise warning 'pg_cron schedule skipped: %', sqlerrm;
end $$;
