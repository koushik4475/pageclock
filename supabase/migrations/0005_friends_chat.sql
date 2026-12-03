-- Friends: consent-gated relationships, private messages and stable 8-character codes.
create extension if not exists pgcrypto;
create table public.friend_profiles (
 user_id uuid primary key references auth.users on delete cascade,
 friend_code text not null unique check (friend_code ~ '^PC-[A-Z2-9]{8}$'),
 display_name text not null default 'PageClock reader' check(length(display_name) between 1 and 80),
 show_online boolean not null default true,
 last_seen_at timestamptz,
 created_at timestamptz not null default now()
);
create table public.friend_links (
 user_a uuid not null references auth.users on delete cascade,
 user_b uuid not null references auth.users on delete cascade,
 requester uuid not null references auth.users on delete cascade,
 status text not null default 'pending' check(status in ('pending','accepted','declined')),
 updated_at timestamptz not null default now(),
 primary key(user_a,user_b), check(user_a < user_b), check(requester in (user_a,user_b))
);
create table public.friend_chat_messages (
 id uuid primary key default gen_random_uuid(),
 sender uuid not null references auth.users on delete cascade,
 recipient uuid not null references auth.users on delete cascade,
 body text not null check(length(trim(body)) between 1 and 2000),
 created_at timestamptz not null default now(), check(sender<>recipient)
);
create index friend_chat_pair_time on public.friend_chat_messages(sender,recipient,created_at desc);
create index friend_links_recipient on public.friend_links(user_b,status);
alter table public.friend_profiles enable row level security;
alter table public.friend_links enable row level security;
alter table public.friend_chat_messages enable row level security;
revoke all on public.friend_profiles,public.friend_links,public.friend_chat_messages from public,anon,authenticated;
grant select on public.friend_profiles,public.friend_links,public.friend_chat_messages to authenticated;
grant insert on public.friend_chat_messages to authenticated;
create policy friend_profile_read on public.friend_profiles for select to authenticated using
(user_id=(select auth.uid()) or exists(select 1 from public.friend_links f where f.status='accepted'
and f.user_a=least(user_id,(select auth.uid())) and f.user_b=greatest(user_id,(select auth.uid()))));
create policy friend_link_read on public.friend_links for select to authenticated using ((select auth.uid()) in (user_a,user_b));
create policy friend_chat_read on public.friend_chat_messages for select to authenticated using
((select auth.uid()) in (sender,recipient) and exists(select 1 from public.friend_links f where f.status='accepted'
and f.user_a=least(sender,recipient) and f.user_b=greatest(sender,recipient)));
create policy friend_chat_write on public.friend_chat_messages for insert to authenticated with check
(sender=(select auth.uid()) and exists(select 1 from public.friend_links f where f.status='accepted'
and f.user_a=least(sender,recipient) and f.user_b=greatest(sender,recipient)));

-- Security-definer operations validate auth.uid and never accept arbitrary actor IDs.
create function public.friend_self() returns public.friend_profiles language plpgsql security definer set search_path='' as $$
declare me uuid:=auth.uid(); p public.friend_profiles; code text; alphabet constant text:='ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int; n int;
begin
 if me is null then raise insufficient_privilege; end if;
 select * into p from public.friend_profiles where user_id=me;
 if found then return p; end if;
 for n in 1..20 loop
  code:='PC-';
  for i in 1..8 loop code:=code||substr(alphabet,(get_byte(decode(replace(gen_random_uuid()::text,'-',''),'hex'),i-1)%length(alphabet))+1,1); end loop;
  begin
   insert into public.friend_profiles(user_id,friend_code,display_name)
   select me,code,left(coalesce(nullif(trim(u.raw_user_meta_data->>'full_name'),''),nullif(trim(u.raw_user_meta_data->>'name'),''),'PageClock reader'),80)
   from auth.users u where u.id=me on conflict(user_id) do nothing;
   select * into p from public.friend_profiles where user_id=me;
   if found then return p; end if;
  exception when unique_violation then null;
  end;
 end loop;
 raise exception 'Friend ID allocation failed';
end $$;
create function public.friend_find(code text) returns table(user_id uuid,friend_code text,display_name text)
language sql security definer set search_path='' as $$
 select p.user_id,p.friend_code,p.display_name from public.friend_profiles p
 where auth.uid() is not null and p.friend_code=upper(trim(code)) and p.user_id<>auth.uid() limit 1
$$;
create function public.friend_request(code text) returns void language plpgsql security definer set search_path='' as $$
declare me uuid:=auth.uid(); other uuid;
begin
 if me is null then raise insufficient_privilege; end if;
 perform public.friend_self();
 select p.user_id into other from public.friend_profiles p where p.friend_code=upper(trim(code)) and p.user_id<>me;
 if other is null then raise exception 'Friend ID not found'; end if;
 if (select count(*) from public.friend_links where requester=me and updated_at > now()-interval '1 day') >= 20 then
  raise exception 'Friend request limit reached. Try tomorrow';
 end if;
 insert into public.friend_links(user_a,user_b,requester,status) values(least(me,other),greatest(me,other),me,'pending')
 on conflict(user_a,user_b) do update set requester=me,status='pending',updated_at=now()
 where friend_links.status='declined' and friend_links.requester<>me;
end $$;
create function public.friend_respond(other uuid,accept boolean) returns void language plpgsql security definer set search_path='' as $$
declare me uuid:=auth.uid();
begin
 if me is null or other is null or me=other then raise insufficient_privilege; end if;
 update public.friend_links set status=case when accept then 'accepted' else 'declined' end,updated_at=now()
 where user_a=least(me,other) and user_b=greatest(me,other) and requester=other and status='pending';
 if not found then raise exception 'No incoming friend request'; end if;
end $$;
create function public.friend_remove(other uuid) returns void language plpgsql security definer set search_path='' as $$
declare me uuid:=auth.uid();
begin
 if me is null or other is null or me=other then raise insufficient_privilege; end if;
 delete from public.friend_links where user_a=least(me,other) and user_b=greatest(me,other)
 and status='accepted';
end $$;
create function public.friend_heartbeat(visible boolean default true) returns void language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null then raise insufficient_privilege; end if;
 perform public.friend_self();
 update public.friend_profiles set last_seen_at=case when visible then now() else null end,show_online=visible where user_id=auth.uid();
end $$;
revoke all on function public.friend_self(),public.friend_find(text),public.friend_request(text),public.friend_respond(uuid,boolean),public.friend_heartbeat(boolean),public.friend_remove(uuid) from public,anon;
grant execute on function public.friend_self(),public.friend_find(text),public.friend_request(text),public.friend_respond(uuid,boolean),public.friend_heartbeat(boolean),public.friend_remove(uuid) to authenticated;
-- Realtime stream for authenticated participants; RLS still gates each row.
alter publication supabase_realtime add table public.friend_chat_messages;
