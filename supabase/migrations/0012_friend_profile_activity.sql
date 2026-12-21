-- A friend's weekly focus summary is shared only after explicit opt-in.
-- This function returns aggregate values only: never subjects, titles, notes or raw rows.

alter table public.friend_focus_settings
  add column if not exists show_activity boolean not null default false;

-- Preserve the existing three-argument RPC for older clients. New clients call
-- the four-argument overload to persist the additional activity preference.
create or replace function public.friend_focus_update(
  new_label text,
  visible_focus boolean,
  visible_achievements boolean,
  visible_activity boolean
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  if me is null then
    raise insufficient_privilege;
  end if;

  if char_length(coalesce(new_label, '')) > 100 then
    raise exception 'Focus label too long';
  end if;

  insert into public.friend_focus_settings(
    user_id, focus_label, show_focus, show_achievements, show_activity
  )
  values (
    me,
    trim(coalesce(new_label, '')),
    coalesce(visible_focus, false),
    coalesce(visible_achievements, false),
    coalesce(visible_activity, false)
  )
  on conflict (user_id) do update
  set focus_label = excluded.focus_label,
      show_focus = excluded.show_focus,
      show_achievements = excluded.show_achievements,
      show_activity = excluded.show_activity,
      updated_at = now();
end;
$$;

create or replace function public.friend_profile_activity_view(other uuid)
returns table(
  focus_minutes bigint,
  session_count bigint,
  active_days bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  me uuid := auth.uid();
begin
  if me is null or other is null then
    raise insufficient_privilege;
  end if;

  if other <> me and not exists (
    select 1
    from public.friend_links l
    where l.status = 'accepted'
      and l.user_a = least(me, other)
      and l.user_b = greatest(me, other)
  ) then
    raise insufficient_privilege;
  end if;

  -- No result at all until the owner has opted in.
  if other <> me and not exists (
    select 1
    from public.friend_focus_settings s
    where s.user_id = other
      and s.show_activity = true
  ) then
    return;
  end if;

  return query
  select
    coalesce((sum(rs.duration_ms) / 60000)::bigint, 0),
    count(*)::bigint,
    count(distinct date_trunc(
      'day',
      timezone('UTC', to_timestamp(rs.ended_at_utc / 1000.0))
        + make_interval(mins => rs.tz_offset_min)
    ))::bigint
  from public.reading_sessions rs
  where rs.user_id = other
    and rs.deleted_at_ms is null
    and rs.duration_ms > 0
    and rs.ended_at_utc >= (
      extract(epoch from (now() - interval '7 days')) * 1000
    )::bigint
    and rs.ended_at_utc <= (
      extract(epoch from now()) * 1000
    )::bigint;
end;
$$;

revoke all on function public.friend_focus_update(text, boolean, boolean, boolean)
  from public, anon;
grant execute on function public.friend_focus_update(text, boolean, boolean, boolean)
  to authenticated;

revoke all on function public.friend_profile_activity_view(uuid)
  from public, anon;
grant execute on function public.friend_profile_activity_view(uuid)
  to authenticated;

notify pgrst, 'reload schema';
