-- Client ID auto-provisioning, name/ID search, discoverability, and pending requests view.

alter table public.friend_profiles
  add column if not exists discoverable_by_name boolean not null default true;

create index if not exists friend_profiles_display_name_lower_idx
  on public.friend_profiles (lower(display_name));

grant select (discoverable_by_name) on public.friend_profiles to authenticated;

-- Helper: generate a unique PC-XXXXXXXX friend code (up to 20 attempts).
create or replace function public.generate_unique_friend_code()
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  code text;
  raw_bytes bytea;
  i int;
  n int;
begin
  for n in 1..20 loop
    raw_bytes := decode(
      md5(gen_random_uuid()::text || clock_timestamp()::text || random()::text),
      'hex'
    );
    code := 'PC-';
    for i in 1..8 loop
      code := code || substr(
        alphabet,
        (get_byte(raw_bytes, i - 1) % length(alphabet)) + 1,
        1
      );
    end loop;
    if not exists (select 1 from public.friend_profiles p where p.friend_code = code) then
      return code;
    end if;
  end loop;
  raise exception 'Friend ID allocation failed';
end $$;

revoke all on function public.generate_unique_friend_code() from public, anon, authenticated;

-- Helper: idempotently create a friend_profiles row for an auth user with display_name and avatar_url.
create or replace function public.ensure_friend_profile_for_user(
  p_user_id uuid,
  p_meta jsonb,
  p_email text
)
returns public.friend_profiles
language plpgsql
security definer
set search_path = ''
as $$
declare
  p public.friend_profiles;
  v_display_name text;
  v_raw_avatar text;
  v_avatar_url text;
  v_code text;
  n int;
begin
  if p_user_id is null then
    raise exception 'User ID is required';
  end if;

  select * into p from public.friend_profiles where user_id = p_user_id;
  if found then
    return p;
  end if;

  v_display_name := left(
    coalesce(
      nullif(btrim(regexp_replace(case when jsonb_typeof(p_meta->'full_name') = 'string' then p_meta->>'full_name' end, '[[:space:]]+', ' ', 'g')), ''),
      nullif(btrim(regexp_replace(case when jsonb_typeof(p_meta->'name') = 'string' then p_meta->>'name' end, '[[:space:]]+', ' ', 'g')), ''),
      nullif(btrim(regexp_replace(case when jsonb_typeof(p_meta->'display_name') = 'string' then p_meta->>'display_name' end, '[[:space:]]+', ' ', 'g')), ''),
      nullif(btrim(regexp_replace(split_part(coalesce(p_email, ''), '@', 1), '[[:space:]]+', ' ', 'g')), ''),
      'PageClock reader'
    ),
    80
  );

  v_raw_avatar := nullif(
    trim(coalesce(p_meta->>'picture', p_meta->>'avatar_url')),
    ''
  );
  if v_raw_avatar is not null
     and char_length(v_raw_avatar) <= 2048
     and v_raw_avatar ~ '^https://[^[:space:]]+$' then
    v_avatar_url := v_raw_avatar;
  else
    v_avatar_url := null;
  end if;

  for n in 1..20 loop
    v_code := public.generate_unique_friend_code();
    begin
      insert into public.friend_profiles (user_id, friend_code, display_name, avatar_url)
      values (p_user_id, v_code, v_display_name, v_avatar_url)
      on conflict (user_id) do nothing;

      select * into p from public.friend_profiles where user_id = p_user_id;
      if found then
        return p;
      end if;
    exception when unique_violation then
      null;
    end;
  end loop;

  raise exception 'Friend ID allocation failed';
end $$;

revoke all on function public.ensure_friend_profile_for_user(uuid, jsonb, text) from public, anon, authenticated;

-- Trigger: auto-provision friend_profiles on auth.users signup.
create or replace function public.handle_auth_user_friend_profile()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.ensure_friend_profile_for_user(new.id, new.raw_user_meta_data, new.email);
  return new;
end $$;

revoke all on function public.handle_auth_user_friend_profile() from public, anon, authenticated;

drop trigger if exists on_auth_user_created_friend_profile on auth.users;
create trigger on_auth_user_created_friend_profile
  after insert on auth.users
  for each row execute function public.handle_auth_user_friend_profile();

-- Idempotent backfill for existing auth.users missing a friend_profiles row.
do $$
declare
  u record;
begin
  for u in
    select a.id, a.raw_user_meta_data, a.email
    from auth.users a
    where not exists (
      select 1 from public.friend_profiles p where p.user_id = a.id
    )
  loop
    perform public.ensure_friend_profile_for_user(u.id, u.raw_user_meta_data, u.email);
  end loop;
end $$;

-- Update friend_self to delegate to ensure_friend_profile_for_user (populates avatar_url on creation).
create or replace function public.friend_self()
returns public.friend_profiles
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  p public.friend_profiles;
  v_meta jsonb;
  v_email text;
begin
  if me is null then raise insufficient_privilege; end if;
  select * into p from public.friend_profiles where user_id = me;
  if found then return p; end if;

  select u.raw_user_meta_data, u.email
    into v_meta, v_email
  from auth.users u
  where u.id = me;

  return public.ensure_friend_profile_for_user(me, v_meta, v_email);
end $$;

revoke all on function public.friend_self() from public, anon;
grant execute on function public.friend_self() to authenticated;

-- Toggle name discoverability for the authenticated user.
create or replace function public.friend_discoverability_update(discoverable boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then raise insufficient_privilege; end if;
  perform public.friend_self();
  update public.friend_profiles
    set discoverable_by_name = coalesce(discoverable, true)
  where user_id = auth.uid();
end $$;

revoke all on function public.friend_discoverability_update(boolean) from public, anon;
grant execute on function public.friend_discoverability_update(boolean) to authenticated;

-- Update friend_find to also return avatar_url (drop first because return type changes).
drop function if exists public.friend_find(text);
create function public.friend_find(code text)
returns table(user_id uuid, friend_code text, display_name text, avatar_url text)
language sql
security definer
set search_path = ''
as $$
  select p.user_id, p.friend_code, p.display_name, p.avatar_url
  from public.friend_profiles p
  where auth.uid() is not null
    and p.friend_code = upper(trim(code))
    and p.user_id <> auth.uid()
  limit 1
$$;

revoke all on function public.friend_find(text) from public, anon;
grant execute on function public.friend_find(text) to authenticated;

-- Search friends by exact friend code (even if non-discoverable) or case-insensitive display name.
create or replace function public.friend_search(query text)
returns table(
  user_id uuid,
  friend_code text,
  display_name text,
  avatar_url text,
  relation_status text,
  requester uuid
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  v_raw text := trim(coalesce(query, ''));
  v_upper text := upper(v_raw);
  v_lower text := lower(v_raw);
  v_escaped text;
begin
  if me is null then raise insufficient_privilege; end if;

  if v_upper ~ '^PC-[A-Z2-9]{8}$' then
    return query
      select
        p.user_id,
        p.friend_code,
        p.display_name,
        p.avatar_url,
        l.status as relation_status,
        l.requester
      from public.friend_profiles p
      left join public.friend_links l
        on l.user_a = least(me, p.user_id)
       and l.user_b = greatest(me, p.user_id)
      where p.friend_code = v_upper
        and p.user_id <> me
      limit 1;
    return;
  end if;

  if length(v_raw) < 2 then
    return;
  end if;

  v_escaped := replace(replace(replace(v_lower, '\', '\\'), '%', '\%'), '_', '\_');

  return query
    select
      p.user_id,
      p.friend_code,
      p.display_name,
      p.avatar_url,
      l.status as relation_status,
      l.requester
    from public.friend_profiles p
    left join public.friend_links l
      on l.user_a = least(me, p.user_id)
     and l.user_b = greatest(me, p.user_id)
    where p.discoverable_by_name = true
      and p.user_id <> me
      and lower(p.display_name) like '%' || v_escaped || '%' escape '\'
    order by
      case when lower(p.display_name) = v_lower then 0 else 1 end,
      case when lower(p.display_name) like v_escaped || '%' escape '\' then 0 else 1 end,
      lower(p.display_name) asc
    limit 10;
end $$;

revoke all on function public.friend_search(text) from public, anon;
grant execute on function public.friend_search(text) to authenticated;

-- List all pending friend requests involving the authenticated user with counterpart profile details.
create or replace function public.friend_requests_view()
returns table(
  user_id uuid,
  friend_code text,
  display_name text,
  avatar_url text,
  requester uuid,
  status text,
  updated_at timestamptz
)
language sql
security definer
set search_path = ''
as $$
  select
    case when l.user_a = auth.uid() then l.user_b else l.user_a end as user_id,
    p.friend_code,
    coalesce(p.display_name, 'PageClock reader') as display_name,
    p.avatar_url,
    l.requester,
    l.status,
    l.updated_at
  from public.friend_links l
  left join public.friend_profiles p
    on p.user_id = case when l.user_a = auth.uid() then l.user_b else l.user_a end
  where auth.uid() is not null
    and auth.uid() in (l.user_a, l.user_b)
    and l.status = 'pending'
  order by l.updated_at desc
$$;

revoke all on function public.friend_requests_view() from public, anon;
grant execute on function public.friend_requests_view() to authenticated;

-- Fix 24h friend request rate limit to only count outgoing pending/declined requests.
create or replace function public.friend_request(code text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
  other uuid;
  v_user_a uuid;
  v_user_b uuid;
  v_existing public.friend_links;
begin
  if me is null then raise insufficient_privilege; end if;
  perform public.friend_self();
  perform pg_advisory_xact_lock(hashtext('friend_req:' || me::text));
  select p.user_id into other
  from public.friend_profiles p
  where p.friend_code = upper(trim(code))
    and p.user_id <> me;
  if other is null then raise exception 'Friend ID not found'; end if;

  v_user_a := least(me, other);
  v_user_b := greatest(me, other);

  select * into v_existing
  from public.friend_links
  where user_a = v_user_a and user_b = v_user_b
  for update;

  if found then
    if v_existing.status = 'accepted' then
      raise exception 'Already friends';
    elsif v_existing.status = 'pending' then
      raise exception 'Request already pending';
    elsif v_existing.status = 'declined' and v_existing.requester = me then
      raise exception 'Request was previously declined';
    end if;
  end if;

  if (
    select count(*)
    from public.friend_links
    where requester = me
      and status in ('pending', 'declined')
      and updated_at > now() - interval '1 day'
  ) >= 20 then
    raise exception 'Friend request limit reached. Try tomorrow';
  end if;

  if found then
    update public.friend_links
      set requester = me, status = 'pending', updated_at = now()
    where user_a = v_user_a and user_b = v_user_b;
  else
    begin
      insert into public.friend_links (user_a, user_b, requester, status)
      values (v_user_a, v_user_b, me, 'pending');
    exception when unique_violation then
      raise exception 'Request already pending';
    end;
  end if;
end $$;

revoke all on function public.friend_request(text) from public, anon;
grant execute on function public.friend_request(text) to authenticated;

-- Enable realtime updates on friend_links (idempotent).
do $$
begin
  alter publication supabase_realtime add table public.friend_links;
exception when duplicate_object then
  null;
end $$;
