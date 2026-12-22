-- Return privacy-safe aggregate reading stats (no notes or session contents)
-- for self or accepted friends so Friend Profile matches Client Profile.
create or replace function public.friend_stats_view(other uuid)
returns table(
  joined_at timestamptz,
  sessions_count integer,
  total_minutes integer,
  day_streak integer,
  best_streak integer
) language plpgsql security definer set search_path='' as $$
declare
  me uuid := auth.uid();
  is_allowed boolean := false;
  v_joined timestamptz;
  v_sessions integer := 0;
  v_minutes integer := 0;
  v_cur integer := 0;
  v_best integer := 0;
begin
  if me is null then raise insufficient_privilege; end if;
  if me = other then
    is_allowed := true;
  else
    select exists(
      select 1 from public.friend_links fl
      where fl.status = 'accepted'
        and ((fl.user_a = me and fl.user_b = other)
          or (fl.user_a = other and fl.user_b = me))
    ) into is_allowed;
  end if;
  if not is_allowed then return; end if;

  select u.created_at into v_joined from auth.users u where u.id = other;

  select
    count(*)::integer,
    coalesce(floor(sum(greatest(rs.duration_ms, 0)) / 60000.0), 0)::integer
  into v_sessions, v_minutes
  from public.reading_sessions rs
  where rs.user_id = other
    and rs.deleted_at_ms is null;

  with active_days as (
    select distinct
      ((to_timestamp(rs.started_at_utc / 1000.0) + make_interval(mins => coalesce(rs.tz_offset_min, 0)))::date) as d
    from public.reading_sessions rs
    where rs.user_id = other
      and rs.deleted_at_ms is null
      and rs.duration_ms > 0
  ),
  numbered as (
    select d, (d - (row_number() over (order by d))::integer) as grp
    from active_days
  ),
  runs as (
    select count(*)::integer as len, max(d) as last_d
    from numbered
    group by grp
  )
  select
    coalesce(max(case when last_d >= (current_date - 1) then len else 0 end), 0)::integer,
    coalesce(max(len), 0)::integer
  into v_cur, v_best
  from runs;

  return query select v_joined, v_sessions, v_minutes, v_cur, v_best;
end $$;

revoke all on function public.friend_stats_view(uuid) from public, anon;
grant execute on function public.friend_stats_view(uuid) to authenticated;
