-- A stored ordinary column is visible in Postgres Changes insert events.
alter table public.friend_chat_messages add column thread_id text;
update public.friend_chat_messages set thread_id =
  least(sender,recipient)::text || '_' || greatest(sender,recipient)::text;
alter table public.friend_chat_messages alter column thread_id set not null;

create function public.set_friend_thread() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.thread_id := least(new.sender,new.recipient)::text || '_' || greatest(new.sender,new.recipient)::text;
  return new;
end $$;
create trigger set_friend_thread before insert or update on public.friend_chat_messages
for each row execute function public.set_friend_thread();
create index friend_chat_thread_time on public.friend_chat_messages(thread_id,created_at desc,id);
