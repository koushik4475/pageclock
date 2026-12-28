-- Clear chat for the calling user ONLY (never deletes the peer's copy).
-- Uses public.friend_chat_hidden from 0020_chat_receipts_edit_delete.sql and
-- marks unread incoming messages in the thread as read so badges clear cleanly.

create or replace function public.friend_chat_clear_thread(other uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  inserted_count integer := 0;
begin
  if me is null then
    raise insufficient_privilege;
  end if;
  if other is null or other = me then
    return 0;
  end if;

  insert into public.friend_chat_hidden (user_id, message_id)
  select me, m.id
    from public.friend_chat_messages m
   where (
           (m.sender = me and m.recipient = other)
           or (m.sender = other and m.recipient = me)
         )
  on conflict (user_id, message_id) do nothing;

  get diagnostics inserted_count = row_count;

  -- Also clear unread count on incoming messages in this thread.
  update public.friend_chat_messages m
     set delivered_at = coalesce(m.delivered_at, now()),
         read_at = coalesce(m.read_at, now())
   where m.recipient = me
     and m.sender = other
     and m.read_at is null
     and m.deleted_at is null;

  return inserted_count;
end;
$$;

revoke all on function public.friend_chat_clear_thread(uuid) from public, anon;
grant execute on function public.friend_chat_clear_thread(uuid) to authenticated;
