-- Security & consistency fixes (idempotent).
-- Note: Does NOT alter realtime.messages RLS state because Supabase owns that table.

-- 1. Enforce server-side created_at and read_at=null on friend_chat_messages inserts.
create or replace function public.friend_chat_enforce_insert_defaults()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.created_at := now();
  new.read_at := null;
  return new;
end;
$$;

revoke all on function public.friend_chat_enforce_insert_defaults() from public, anon, authenticated;

drop trigger if exists friend_chat_enforce_insert_defaults_trg on public.friend_chat_messages;
create trigger friend_chat_enforce_insert_defaults_trg
  before insert on public.friend_chat_messages
  for each row
  execute function public.friend_chat_enforce_insert_defaults();

-- 2. Ensure realtime UPDATE/DELETE payloads on friend_links include full old rows.
alter table public.friend_links replica identity full;

-- 3. Reassign device push token ownership atomically when another account signs in on the same device.
create or replace function public.upsert_push_token(p_token text, p_platform text default 'android')
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_token text := trim(p_token);
begin
  if v_uid is null then
    raise insufficient_privilege;
  end if;
  if p_token is null or char_length(v_token) not between 16 and 4096 then
    raise exception 'Invalid push token';
  end if;

  delete from public.user_push_tokens
   where token = v_token
     and user_id <> v_uid;

  insert into public.user_push_tokens (user_id, token, platform, updated_at)
  values (v_uid, v_token, coalesce(nullif(trim(p_platform), ''), 'android'), now())
  on conflict (user_id, token)
  do update set platform = excluded.platform, updated_at = now();
end;
$$;

revoke all on function public.upsert_push_token(text, text) from public, anon;
grant execute on function public.upsert_push_token(text, text) to authenticated;

-- 4. Recreate call_signal_deny_client_write as RESTRICTIVE so permissive policies cannot bypass it.
drop policy if exists "call_signal_deny_client_write" on realtime.messages;
create policy "call_signal_deny_client_write" on realtime.messages
  as restrictive
  for insert to authenticated
  with check (
    extension <> 'broadcast'
    or realtime.topic() not like 'call-signal-%'
  );

-- 5. Enable pg_trgm in extensions and add GIN trigram index on lower(display_name) safely.
do $$
declare
  v_schema text;
begin
  create extension if not exists pg_trgm with schema extensions;
  select n.nspname into v_schema
    from pg_extension e
    join pg_namespace n on n.oid = e.extnamespace
   where e.extname = 'pg_trgm';
  if v_schema is not null then
    execute format(
      'create index if not exists friend_profiles_display_name_trgm_idx on public.friend_profiles using gin (lower(display_name) %I.gin_trgm_ops)',
      v_schema
    );
  end if;
exception when others then
  raise warning 'Skipping pg_trgm / trigram index setup: %', sqlerrm;
end $$;
