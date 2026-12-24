-- Per-friend and total unread message counts for PageClock Friends & Chat.
-- Direct UPDATE remains revoked on public.friend_chat_messages; recipients can
-- only mark incoming messages read via `friend_chat_mark_read`.

alter table public.friend_chat_messages
  add column if not exists read_at timestamptz;

-- Avoid a false unread spike for historical messages already on disk.
update public.friend_chat_messages
set read_at = created_at
where read_at is null;

create index if not exists friend_chat_unread_recipient_idx
  on public.friend_chat_messages (recipient, sender)
  where read_at is null;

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
  set read_at = now()
  where m.recipient = me
    and m.sender = other
    and m.read_at is null
    and m.created_at <= coalesce(up_to, now());

  get diagnostics updated_count = row_count;
  return updated_count;
end;
$$;

revoke all on function public.friend_chat_mark_read(uuid, timestamptz) from public, anon;
grant execute on function public.friend_chat_mark_read(uuid, timestamptz) to authenticated;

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
  group by m.sender;
$$;

revoke all on function public.friend_chat_unread_counts() from public, anon;
grant execute on function public.friend_chat_unread_counts() to authenticated;
