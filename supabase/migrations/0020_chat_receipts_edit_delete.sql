-- PageClock Messaging v2:
--   • delivered_at (double tick ✓✓)
--   • edited_at (15-minute edit window, keeps read_at, no push)
--   • deleted_at (60-hour unsend / delete for everyone tombstone)
--   • friend_chat_hidden ("Delete for me", unlimited window)
--   • show_read_receipts (symmetrical privacy toggle on friend_profiles)
--   • replica identity full on friend_chat_messages (full Realtime UPDATE/DELETE)
--   • Server-enforced security-definer RPCs (direct UPDATE/DELETE stay revoked!)

-- 1. Extend friend_chat_messages
alter table public.friend_chat_messages
  add column if not exists delivered_at timestamptz,
  add column if not exists edited_at timestamptz,
  add column if not exists deleted_at timestamptz;

-- Backfill historical messages so old chats render clean delivered/seen status.
update public.friend_chat_messages
   set delivered_at = coalesce(delivered_at, read_at, created_at)
 where delivered_at is null;

alter table public.friend_chat_messages replica identity full;

create index if not exists friend_chat_undelivered_idx
  on public.friend_chat_messages (recipient, sender)
  where delivered_at is null and deleted_at is null;

-- 2. Symmetrical read-receipt privacy preference
alter table public.friend_profiles
  add column if not exists show_read_receipts boolean not null default true;

-- 3. "Delete for me" table (never mutates peer's message row)
create table if not exists public.friend_chat_hidden (
  user_id uuid not null references auth.users on delete cascade,
  message_id uuid not null references public.friend_chat_messages(id) on delete cascade,
  hidden_at timestamptz not null default now(),
  primary key (user_id, message_id)
);

alter table public.friend_chat_hidden enable row level security;
revoke all on public.friend_chat_hidden from public, anon, authenticated;
grant select, insert, delete on public.friend_chat_hidden to authenticated;

drop policy if exists friend_chat_hidden_own on public.friend_chat_hidden;
create policy friend_chat_hidden_own on public.friend_chat_hidden
  for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

-- 4. Tighten BEFORE INSERT trigger so clients cannot spoof any server field
create or replace function public.friend_chat_enforce_insert_defaults()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.created_at := now();
  new.delivered_at := null;
  new.read_at := null;
  new.edited_at := null;
  new.deleted_at := null;
  return new;
end;
$$;

revoke all on function public.friend_chat_enforce_insert_defaults() from public, anon, authenticated;

-- 5. Mark specific incoming messages delivered (foreground / Realtime ACK)
create or replace function public.friend_chat_mark_delivered(p_message_ids uuid[])
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  updated_count integer := 0;
begin
  if me is null then
    raise insufficient_privilege;
  end if;
  if p_message_ids is null or array_length(p_message_ids, 1) is null then
    return 0;
  end if;

  update public.friend_chat_messages m
     set delivered_at = now()
   where m.id = any(p_message_ids)
     and m.recipient = me
     and m.delivered_at is null
     and m.deleted_at is null;

  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

revoke all on function public.friend_chat_mark_delivered(uuid[]) from public, anon;
grant execute on function public.friend_chat_mark_delivered(uuid[]) to authenticated;

-- 6. Mark all undelivered incoming messages delivered (app open / resume sweep)
create or replace function public.friend_chat_mark_delivered_all()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  updated_count integer := 0;
begin
  if me is null then
    raise insufficient_privilege;
  end if;

  update public.friend_chat_messages m
     set delivered_at = now()
   where m.recipient = me
     and m.delivered_at is null
     and m.deleted_at is null
     and exists (
       select 1
         from public.friend_links f
        where f.status = 'accepted'
          and f.user_a = least(m.sender, m.recipient)
          and f.user_b = greatest(m.sender, m.recipient)
     );

  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

revoke all on function public.friend_chat_mark_delivered_all() from public, anon;
grant execute on function public.friend_chat_mark_delivered_all() to authenticated;

-- 7. Update friend_chat_mark_read to also backfill delivered_at & skip deleted rows
create or replace function public.friend_chat_mark_read(
  other uuid,
  up_to timestamptz default now()
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  updated_count integer := 0;
begin
  if me is null then
    raise exception 'Not authenticated';
  end if;
  if other is null or other = me then
    return 0;
  end if;

  if not exists (
    select 1
      from public.friend_links f
     where f.status = 'accepted'
       and f.user_a = least(me, other)
       and f.user_b = greatest(me, other)
  ) then
    return 0;
  end if;

  update public.friend_chat_messages m
     set delivered_at = coalesce(m.delivered_at, now()),
         read_at = now()
   where m.recipient = me
     and m.sender = other
     and m.read_at is null
     and m.deleted_at is null
     and m.created_at <= coalesce(up_to, now());

  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

revoke all on function public.friend_chat_mark_read(uuid, timestamptz) from public, anon;
grant execute on function public.friend_chat_mark_read(uuid, timestamptz) to authenticated;

-- 8. Update unread counts to exclude unsent (deleted_at) and hidden messages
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

-- 9. Edit message (sender only, 15-minute window, preserves read_at & delivered_at)
create or replace function public.friend_chat_edit_message(
  p_message_id uuid,
  p_new_body text
)
returns public.friend_chat_messages
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_body text := trim(coalesce(p_new_body, ''));
  v_row public.friend_chat_messages;
begin
  if me is null then
    raise insufficient_privilege;
  end if;
  if char_length(v_body) < 1 or char_length(v_body) > 2000 then
    raise exception 'Message must be between 1 and 2000 characters';
  end if;

  select * into v_row
    from public.friend_chat_messages
   where id = p_message_id;

  if not found or v_row.sender <> me then
    raise exception 'Message not found or not yours';
  end if;
  if v_row.deleted_at is not null then
    raise exception 'Cannot edit a deleted message';
  end if;
  if now() - v_row.created_at > interval '15 minutes' then
    raise exception 'Edit window (15 minutes) has expired';
  end if;

  update public.friend_chat_messages
     set body = v_body,
         edited_at = now()
   where id = p_message_id
   returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.friend_chat_edit_message(uuid, text) from public, anon;
grant execute on function public.friend_chat_edit_message(uuid, text) to authenticated;

-- 10. Unsend / Delete for everyone (sender only, 60-hour window, privacy-safe tombstone)
-- Note: body check allows empty only when deleted_at is not null; update constraint safely.
alter table public.friend_chat_messages
  drop constraint if exists friend_chat_messages_body_check;

alter table public.friend_chat_messages
  add constraint friend_chat_messages_body_check
  check (
    (deleted_at is not null and body = '')
    or (deleted_at is null and char_length(trim(body)) between 1 and 2000)
  );

create or replace function public.friend_chat_unsend_message(p_message_id uuid)
returns public.friend_chat_messages
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_row public.friend_chat_messages;
begin
  if me is null then
    raise insufficient_privilege;
  end if;

  select * into v_row
    from public.friend_chat_messages
   where id = p_message_id;

  if not found or v_row.sender <> me then
    raise exception 'Message not found or not yours';
  end if;
  if v_row.deleted_at is not null then
    return v_row;
  end if;
  if now() - v_row.created_at > interval '60 hours' then
    raise exception 'Unsend window (60 hours) has expired';
  end if;

  update public.friend_chat_messages
     set body = '',
         deleted_at = now()
   where id = p_message_id
   returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.friend_chat_unsend_message(uuid) from public, anon;
grant execute on function public.friend_chat_unsend_message(uuid) to authenticated;

-- 11. Delete for me (participant only, unlimited window, hides for caller only)
create or replace function public.friend_chat_delete_for_me(p_message_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  if me is null then
    raise insufficient_privilege;
  end if;

  if not exists (
    select 1
      from public.friend_chat_messages m
     where m.id = p_message_id
       and me in (m.sender, m.recipient)
  ) then
    raise exception 'Message not found';
  end if;

  insert into public.friend_chat_hidden (user_id, message_id)
  values (me, p_message_id)
  on conflict (user_id, message_id) do nothing;
end;
$$;

revoke all on function public.friend_chat_delete_for_me(uuid) from public, anon;
grant execute on function public.friend_chat_delete_for_me(uuid) to authenticated;

-- 12. Symmetrical read-receipt toggle RPC
create or replace function public.friend_set_show_read_receipts(p_enabled boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise insufficient_privilege;
  end if;
  perform public.friend_self();
  update public.friend_profiles
     set show_read_receipts = coalesce(p_enabled, true)
   where user_id = auth.uid();
end;
$$;

revoke all on function public.friend_set_show_read_receipts(boolean) from public, anon;
grant execute on function public.friend_set_show_read_receipts(boolean) to authenticated;

-- 13. Check whether a peer's read receipts are mutually visible
create or replace function public.friend_can_see_read_receipts(other uuid)
returns boolean
language sql
security definer
set search_path = ''
as $$
  select
    auth.uid() is not null
    and other is not null
    and coalesce((select show_read_receipts from public.friend_profiles where user_id = auth.uid()), true)
    and coalesce((select show_read_receipts from public.friend_profiles where user_id = other), true);
$$;

revoke all on function public.friend_can_see_read_receipts(uuid) from public, anon;
grant execute on function public.friend_can_see_read_receipts(uuid) to authenticated;
