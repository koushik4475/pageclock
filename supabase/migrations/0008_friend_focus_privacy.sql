-- Private focus profile settings. Never expose private activity through table SELECT.
create table if not exists public.friend_focus_settings (
  user_id uuid primary key references auth.users(id) on delete cascade,
  focus_label text not null default '' check (char_length(focus_label) <= 100),
  show_focus boolean not null default false,
  show_achievements boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.friend_focus_settings enable row level security;
revoke all on public.friend_focus_settings from public, anon, authenticated;
grant select, insert, update on public.friend_focus_settings to authenticated;
create policy friend_focus_self_read on public.friend_focus_settings
  for select to authenticated using (user_id = (select auth.uid()));
create policy friend_focus_self_insert on public.friend_focus_settings
  for insert to authenticated with check (user_id = (select auth.uid()));
create policy friend_focus_self_update on public.friend_focus_settings
  for update to authenticated using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

create or replace function public.friend_focus_update(
  new_label text, visible_focus boolean, visible_achievements boolean)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise insufficient_privilege; end if;
  if char_length(coalesce(new_label, '')) > 100 then
    raise exception 'Focus label too long';
  end if;
  insert into public.friend_focus_settings(user_id, focus_label, show_focus, show_achievements)
  values (auth.uid(), trim(coalesce(new_label, '')), coalesce(visible_focus, false),
    coalesce(visible_achievements, false))
  on conflict (user_id) do update set focus_label = excluded.focus_label,
    show_focus = excluded.show_focus, show_achievements = excluded.show_achievements,
    updated_at = now();
end $$;

create or replace function public.friend_focus_view(other uuid)
returns table(focus_label text, show_achievements boolean)
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or other is null then raise insufficient_privilege; end if;
  if other <> auth.uid() and not exists (
    select 1 from public.friend_links l where l.status = 'accepted'
    and l.user_a = least(other, auth.uid()) and l.user_b = greatest(other, auth.uid())
  ) then raise insufficient_privilege; end if;
  return query select
    case when other = auth.uid() or f.show_focus then f.focus_label else '' end,
    case when other = auth.uid() then f.show_achievements else coalesce(f.show_achievements, false) end
  from public.friend_focus_settings f where f.user_id = other;
end $$;
revoke all on function public.friend_focus_update(text, boolean, boolean),
  public.friend_focus_view(uuid) from public, anon;
grant execute on function public.friend_focus_update(text, boolean, boolean),
  public.friend_focus_view(uuid) to authenticated;
