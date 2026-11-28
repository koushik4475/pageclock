-- Existing allowlisted accounts are owners. New grants from the app are always delegated.
alter table public.admin_allowlist add column role text not null default 'owner'
  check (role in ('owner','sub_admin'));

create table public.client_blocks (
  user_id uuid primary key references auth.users on delete cascade,
  prior_ban timestamptz
);
create table public.admin_events (
  id bigint generated always as identity primary key,
  actor uuid not null, target uuid, operation text not null,
  created_at timestamptz not null default now()
);
create table public.client_messages (
  id uuid primary key, sender uuid not null, recipient uuid references auth.users on delete cascade,
  body text not null check (length(trim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);
alter table public.client_blocks enable row level security;
alter table public.admin_events enable row level security;
alter table public.client_messages enable row level security;
revoke all on public.client_blocks, public.admin_events, public.client_messages from public, anon, authenticated;
grant select on public.client_messages to authenticated;

create function public.client_cloud_enabled() returns boolean language sql stable
security definer set search_path = '' as $$
  select auth.uid() is not null and not exists
    (select 1 from public.client_blocks where user_id = auth.uid())
$$;
create policy enabled_cloud_client on public.reading_sessions as restrictive to authenticated
  using ((select public.client_cloud_enabled())) with check ((select public.client_cloud_enabled()));
create function public.client_signup_time() returns timestamptz language sql stable
security definer set search_path = '' as $$
  select created_at from auth.users where id = auth.uid()
$$;
create policy receive_messages on public.client_messages for select to authenticated
  using ((select public.client_cloud_enabled()) and
    (recipient = (select auth.uid()) or (recipient is null and created_at >=
      (select public.client_signup_time()))));

create function public.manage_client(operation text, target uuid default null,
  message text default null, request_id uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := auth.uid();
  actor_role text;
  target_role text;
  blocked boolean;
  prior_ban timestamptz;
  block_until constant timestamptz := '9999-12-31 00:00:00+00';
  previous public.client_messages;
begin
  -- Serialize role changes with operations using those roles (including sends).
  if operation <> 'status' then perform pg_advisory_xact_lock(179913141); end if;
  select a.role into actor_role from public.admin_allowlist a where a.user_id = actor;
  if actor_role is null or exists(select 1 from public.client_blocks where user_id=actor) then
    raise insufficient_privilege;
  end if;
  if target is not null then
    if not exists(select 1 from auth.users where id=target) then raise exception 'Unknown account'; end if;
    select a.role into target_role from public.admin_allowlist a where a.user_id=target;
  end if;
  blocked := exists(select 1 from public.client_blocks where user_id=target);
  if operation='status' then
    return jsonb_build_object('actorRole',actor_role,'role',coalesce(target_role,'client'),'blocked',blocked);
  elsif operation='notify' then
    if blocked or request_id is null or message is null or length(trim(message)) not between 1 and 2000 then
      raise exception 'Invalid recipient or message';
    end if;
    select * into previous from public.client_messages where id=request_id;
    if found then
      if previous.sender=actor and previous.recipient is not distinct from target and previous.body=trim(message) then
        return '{}'::jsonb;
      end if;
      raise exception 'Notification request conflict';
    end if;
    insert into public.client_messages(id,sender,recipient,body) values(request_id,actor,target,trim(message));
  else
    if target is null or target=actor or target_role='owner' then raise insufficient_privilege; end if;
    if operation in ('grant','revoke') then
      if actor_role <> 'owner' then raise insufficient_privilege; end if;
      if operation='grant' then
        if blocked then raise exception 'Unblock the account first'; end if;
        insert into public.admin_allowlist(user_id,role) values(target,'sub_admin') on conflict do nothing;
      else
        delete from public.admin_allowlist where user_id=target and role='sub_admin';
      end if;
    elsif operation in ('block','unblock') then
      if target_role='sub_admin' and actor_role <> 'owner' then raise insufficient_privilege; end if;
      if operation='block' then
        delete from public.admin_allowlist where user_id=target and role='sub_admin';
        if not blocked then
          select banned_until into prior_ban from auth.users where id=target for update;
          insert into public.client_blocks values(target,prior_ban);
          update auth.users set banned_until=block_until where id=target;
        end if;
      else
        delete from public.client_blocks where user_id=target returning client_blocks.prior_ban into prior_ban;
        if found then
          update auth.users set banned_until=prior_ban where id=target and banned_until=block_until;
        end if;
      end if;
    else raise exception 'Unknown operation';
    end if;
  end if;
  insert into public.admin_events(actor,target,operation) values(actor,target,operation);
  return '{}'::jsonb;
end $$;
revoke all on function public.manage_client(text,uuid,text,uuid), public.client_signup_time(), public.client_cloud_enabled() from public, anon;
grant execute on function public.manage_client(text,uuid,text,uuid), public.client_signup_time(), public.client_cloud_enabled() to authenticated;
create index client_messages_delivery on public.client_messages(recipient,created_at desc);
