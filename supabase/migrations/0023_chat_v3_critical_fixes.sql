-- PageClock Chat v3 Critical Fixes & Hardening (0023):
--   1. Fix disappearing-messages thread_id separator mismatch (':' -> '_') matching 0007 & Dart.
--   2. Grant SELECT (show_read_receipts) on public.friend_profiles to authenticated.
--   3. Create public.friend_chat_mutes table + friend_set_chat_muted RPC for real cross-device
--      and background FCM mute (checked by send-friend-push v8).
--   4. Filter expired disappearing messages in friend_chat_read RLS and RPCs.
--   5. Enforce accepted friendship in edit/unsend/delete_for_me/can_see_read_receipts/settings read.
--   6. Add private broadcast RLS policy on realtime.messages for chat-typing-<thread_id>.
-- Idempotent & backward-compatible with v1.0.2+527..530 clients.

-- 1. Fix existing friend_chat_settings rows that used ':' instead of '_'
update public.friend_chat_settings
   set thread_id = user_a::text || '_' || user_b::text
 where thread_id like '%:%'
   and not exists (
     select 1
       from public.friend_chat_settings existing
      where existing.thread_id = public.friend_chat_settings.user_a::text || '_' || public.friend_chat_settings.user_b::text
   );

delete from public.friend_chat_settings
 where thread_id like '%:%';

-- Update BEFORE INSERT trigger to use '_' separator matching 0007 & Dart friendThreadId()
create or replace function public.friend_chat_enforce_insert_defaults()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ttl integer := 0;
  v_tid text := least(new.sender::text, new.recipient::text) || '_' || greatest(new.sender::text, new.recipient::text);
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

-- Update friend_chat_set_disappear_timer to use '_' separator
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
  v_tid := v_a::text || '_' || v_b::text;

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

-- Enforce accepted friendship on friend_chat_settings SELECT
drop policy if exists friend_chat_settings_read on public.friend_chat_settings;
create policy friend_chat_settings_read on public.friend_chat_settings
  for select to authenticated
  using (
    (select auth.uid()) in (user_a, user_b)
    and exists (
      select 1
        from public.friend_links f
       where f.status = 'accepted'
         and f.user_a = least(public.friend_chat_settings.user_a, public.friend_chat_settings.user_b)
         and f.user_b = greatest(public.friend_chat_settings.user_a, public.friend_chat_settings.user_b)
    )
  );

-- 2. Grant missing column-level SELECT on show_read_receipts (revoked by 0009)
grant select (show_read_receipts) on public.friend_profiles to authenticated;

-- 3. Server-backed per-user muted friends (suppresses background FCM pushes & syncs cross-device)
create table if not exists public.friend_chat_mutes (
  user_id uuid not null references auth.users on delete cascade,
  muted_user_id uuid not null references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, muted_user_id),
  check (user_id <> muted_user_id)
);

alter table public.friend_chat_mutes enable row level security;
revoke all on public.friend_chat_mutes from public, anon, authenticated;
grant select, insert, delete on public.friend_chat_mutes to authenticated;

drop policy if exists friend_chat_mutes_own on public.friend_chat_mutes;
create policy friend_chat_mutes_own on public.friend_chat_mutes
  for all to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

create or replace function public.friend_set_chat_muted(
  other uuid,
  p_muted boolean
)
returns boolean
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
  if other is null or other = me then
    raise exception 'Invalid peer';
  end if;
  if coalesce(p_muted, false) then
    if not exists (
      select 1
        from public.friend_links f
       where f.status = 'accepted'
         and f.user_a = least(me, other)
         and f.user_b = greatest(me, other)
    ) then
      raise exception 'You can only mute accepted friends';
    end if;
    insert into public.friend_chat_mutes (user_id, muted_user_id)
    values (me, other)
    on conflict (user_id, muted_user_id) do nothing;
    return true;
  else
    delete from public.friend_chat_mutes
     where user_id = me
       and muted_user_id = other;
    return false;
  end if;
end;
$$;

revoke all on function public.friend_set_chat_muted(uuid, boolean) from public, anon;
grant execute on function public.friend_set_chat_muted(uuid, boolean) to authenticated;

-- 4. Filter expired disappearing messages in friend_chat_read RLS
drop policy if exists friend_chat_read on public.friend_chat_messages;
create policy friend_chat_read on public.friend_chat_messages
  for select to authenticated
  using (
    (select auth.uid()) in (sender, recipient)
    and (expires_at is null or expires_at > now())
    and exists (
      select 1
        from public.friend_links f
       where f.status = 'accepted'
         and f.user_a = least(sender, recipient)
         and f.user_b = greatest(sender, recipient)
    )
  );

-- 5. Harden chat RPCs: accepted friendship + non-expired checks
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
     and m.deleted_at is null
     and (m.expires_at is null or m.expires_at > now())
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
     and (m.expires_at is null or m.expires_at > now())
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
     and (m.expires_at is null or m.expires_at > now())
     and m.created_at <= coalesce(up_to, now());

  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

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
  if not exists (
    select 1
      from public.friend_links f
     where f.status = 'accepted'
       and f.user_a = least(v_row.sender, v_row.recipient)
       and f.user_b = greatest(v_row.sender, v_row.recipient)
  ) then
    raise exception 'You can only edit messages with accepted friends';
  end if;
  if v_row.deleted_at is not null then
    raise exception 'Cannot edit a deleted message';
  end if;
  if v_row.expires_at is not null and v_row.expires_at <= now() then
    raise exception 'Cannot edit an expired message';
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
  if not exists (
    select 1
      from public.friend_links f
     where f.status = 'accepted'
       and f.user_a = least(v_row.sender, v_row.recipient)
       and f.user_b = greatest(v_row.sender, v_row.recipient)
  ) then
    raise exception 'You can only unsend messages with accepted friends';
  end if;
  if v_row.deleted_at is not null then
    return v_row;
  end if;
  if v_row.expires_at is not null and v_row.expires_at <= now() then
    raise exception 'Cannot unsend an expired message';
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

create or replace function public.friend_can_see_read_receipts(other uuid)
returns boolean
language sql
security definer
set search_path = ''
as $$
  select
    auth.uid() is not null
    and other is not null
    and exists (
      select 1
        from public.friend_links f
       where f.status = 'accepted'
         and f.user_a = least(auth.uid(), other)
         and f.user_b = greatest(auth.uid(), other)
    )
    and coalesce((select show_read_receipts from public.friend_profiles where user_id = auth.uid()), true)
    and coalesce((select show_read_receipts from public.friend_profiles where user_id = other), true);
$$;

-- 6. Private typing indicator broadcast channel RLS (scoped to accepted participants)
drop policy if exists chat_typing_read_participant on realtime.messages;
create policy chat_typing_read_participant on realtime.messages
  for select to authenticated
  using (
    extension = 'broadcast'
    and realtime.topic() like 'chat-typing-%'
    and exists (
      select 1
        from public.friend_links f
       where f.status = 'accepted'
         and (select auth.uid()) in (f.user_a, f.user_b)
         and realtime.topic() = 'chat-typing-' || f.user_a::text || '_' || f.user_b::text
    )
  );

drop policy if exists chat_typing_write_participant on realtime.messages;
create policy chat_typing_write_participant on realtime.messages
  for insert to authenticated
  with check (
    extension = 'broadcast'
    and realtime.topic() like 'chat-typing-%'
    and exists (
      select 1
        from public.friend_links f
       where f.status = 'accepted'
         and (select auth.uid()) in (f.user_a, f.user_b)
         and realtime.topic() = 'chat-typing-' || f.user_a::text || '_' || f.user_b::text
    )
  );
