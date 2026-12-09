-- Per-friend presence controls: accepted friends can see activity by default.
-- Public/non-friends never receive activity; exclusions override the default.
create table public.friend_presence_exclusions (
  owner_id uuid not null references auth.users(id) on delete cascade,
  hidden_from uuid not null references auth.users(id) on delete cascade,
  primary key(owner_id,hidden_from),
  check(owner_id <> hidden_from)
);
alter table public.friend_presence_exclusions enable row level security;
revoke all on public.friend_presence_exclusions from public,anon,authenticated;
grant select,insert,delete on public.friend_presence_exclusions to authenticated;
create policy presence_exclusions_owner_select on public.friend_presence_exclusions
 for select to authenticated using(owner_id=(select auth.uid()));
create policy presence_exclusions_owner_insert on public.friend_presence_exclusions
 for insert to authenticated with check(owner_id=(select auth.uid()) and exists(
 select 1 from public.friend_links l where l.status='accepted' and
 l.user_a=least(owner_id,hidden_from) and l.user_b=greatest(owner_id,hidden_from)));
create policy presence_exclusions_owner_delete on public.friend_presence_exclusions
 for delete to authenticated using(owner_id=(select auth.uid()));

-- Remove the direct raw timestamp read channel; presence must go through the filtered RPC.
revoke select on public.friend_profiles from authenticated;
grant select(user_id,friend_code,display_name,created_at) on public.friend_profiles to authenticated;

create function public.friend_presence_view(other uuid)
returns table(show_online boolean,last_seen_at timestamptz)
language sql security definer set search_path='' as $$
 select p.show_online,p.last_seen_at from public.friend_profiles p
 where auth.uid() is not null and p.user_id=other
 and (p.user_id=auth.uid() or (
   p.show_online and exists(select 1 from public.friend_links l
   where l.status='accepted' and l.user_a=least(auth.uid(),other)
   and l.user_b=greatest(auth.uid(),other))
   and not exists(select 1 from public.friend_presence_exclusions x
   where x.owner_id=other and x.hidden_from=auth.uid())
 ))
$$;
revoke all on function public.friend_presence_view(uuid) from public,anon;
grant execute on function public.friend_presence_view(uuid) to authenticated;
