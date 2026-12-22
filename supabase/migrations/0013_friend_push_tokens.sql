-- Store FCM device tokens for background friend message push notifications.
-- Strict RLS: users can only manage their own tokens; edge function uses service_role.

create table if not exists public.user_push_tokens (
  user_id    uuid not null references auth.users(id) on delete cascade,
  token      text not null check (char_length(token) between 16 and 4096),
  platform   text not null default 'android' check (platform in ('android', 'ios', 'web')),
  updated_at timestamptz not null default now(),
  primary key (user_id, token)
);

alter table public.user_push_tokens enable row level security;

drop policy if exists "own_push_tokens_select" on public.user_push_tokens;
create policy "own_push_tokens_select" on public.user_push_tokens
  for select using (auth.uid() = user_id);

drop policy if exists "own_push_tokens_insert" on public.user_push_tokens;
create policy "own_push_tokens_insert" on public.user_push_tokens
  for insert with check (auth.uid() = user_id);

drop policy if exists "own_push_tokens_update" on public.user_push_tokens;
create policy "own_push_tokens_update" on public.user_push_tokens
  for update using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "own_push_tokens_delete" on public.user_push_tokens;
create policy "own_push_tokens_delete" on public.user_push_tokens
  for delete using (auth.uid() = user_id);

create or replace function public.upsert_push_token(p_token text, p_platform text default 'android')
returns void language plpgsql security definer set search_path='' as $$
begin
  if auth.uid() is null then raise insufficient_privilege; end if;
  if p_token is null or char_length(trim(p_token)) < 16 then
    raise exception 'Invalid push token';
  end if;
  insert into public.user_push_tokens(user_id, token, platform, updated_at)
  values (auth.uid(), trim(p_token), coalesce(nullif(trim(p_platform), ''), 'android'), now())
  on conflict (user_id, token)
  do update set platform = excluded.platform, updated_at = now();
end $$;

revoke all on function public.upsert_push_token(text, text) from public, anon;
grant execute on function public.upsert_push_token(text, text) to authenticated;
