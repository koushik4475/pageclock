-- Backfill friend_profiles.avatar_url from Google/OAuth metadata in auth.users
-- so existing friends display profile photos without waiting for each user to
-- reopen Friends & chat. Safe and idempotent to run multiple times.

alter table public.friend_profiles add column if not exists avatar_url text
  check (avatar_url is null or (char_length(avatar_url) <= 2048
    and avatar_url ~ '^https://[^[:space:]]+$'));

grant select(avatar_url) on public.friend_profiles to authenticated;

update public.friend_profiles fp
set avatar_url = src.photo_url
from (
  select
    u.id,
    nullif(trim(coalesce(
      u.raw_user_meta_data->>'picture',
      u.raw_user_meta_data->>'avatar_url'
    )), '') as photo_url
  from auth.users u
) src
where fp.user_id = src.id
  and (fp.avatar_url is null or trim(fp.avatar_url) = '')
  and src.photo_url is not null
  and char_length(src.photo_url) <= 2048
  and src.photo_url ~ '^https://[^[:space:]]+$';
