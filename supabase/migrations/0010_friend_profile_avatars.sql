-- Share an account-selected profile photo with accepted friends only.
alter table public.friend_profiles add column if not exists avatar_url text
  check (avatar_url is null or (char_length(avatar_url) <= 2048
    and avatar_url ~ '^https://[^[:space:]]+$'));
-- The existing friend_profile_read RLS policy gates reads to self and accepted friends.
grant select(avatar_url) on public.friend_profiles to authenticated;

create or replace function public.friend_avatar_update(new_url text)
returns void language plpgsql security definer set search_path='' as $$
begin
  if auth.uid() is null then raise insufficient_privilege; end if;
  if new_url is not null and (length(new_url) > 2048 or
      new_url !~ '^https://[^[:space:]]+$') then
    raise exception 'Invalid profile photo URL';
  end if;
  perform public.friend_self();
  update public.friend_profiles set avatar_url=nullif(trim(new_url),'')
    where user_id=auth.uid();
end $$;
revoke all on function public.friend_avatar_update(text) from public,anon;
grant execute on function public.friend_avatar_update(text) to authenticated;
