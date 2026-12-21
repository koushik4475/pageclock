begin;
create extension if not exists pgtap;
select plan(5);

insert into auth.users (id, email)
values
  ('11111111-1111-1111-1111-111111111111'::uuid, 'friend_a@pageclock.test'),
  ('22222222-2222-2222-2222-222222222222'::uuid, 'friend_b@pageclock.test'),
  ('33333333-3333-3333-3333-333333333333'::uuid, 'not_a_friend@pageclock.test')
on conflict (id) do nothing;

insert into public.friend_profiles (user_id, friend_code, display_name)
values
  ('11111111-1111-1111-1111-111111111111'::uuid, 'PC-AAAA2222', 'Friend A'),
  ('22222222-2222-2222-2222-222222222222'::uuid, 'PC-BBBB3333', 'Friend B'),
  ('33333333-3333-3333-3333-333333333333'::uuid, 'PC-CCCC4444', 'Not a friend')
on conflict (user_id) do nothing;

insert into public.friend_links (user_a, user_b, requester, status)
values (
  '11111111-1111-1111-1111-111111111111'::uuid,
  '22222222-2222-2222-2222-222222222222'::uuid,
  '11111111-1111-1111-1111-111111111111'::uuid,
  'accepted'
)
on conflict (user_a, user_b) do update set status = 'accepted';

insert into public.friend_focus_settings (
  user_id, focus_label, show_focus, show_achievements, show_activity
)
values (
  '22222222-2222-2222-2222-222222222222'::uuid,
  '', false, false, false
)
on conflict (user_id) do update set show_activity = false;

insert into public.reading_sessions (
  user_id, id, started_at_utc, ended_at_utc, duration_ms,
  tz_offset_min, created_at_ms, updated_at_ms
)
select
  '22222222-2222-2222-2222-222222222222'::uuid,
  'friend-activity-' || g.i::text,
  (extract(epoch from (now() - interval '2 days')) * 1000)::bigint - 1800000 + (g.i * 1000),
  (extract(epoch from (now() - interval '2 days')) * 1000)::bigint + (g.i * 1000),
  1800000,
  330,
  (extract(epoch from (now() - interval '2 days')) * 1000)::bigint - 1800000 + (g.i * 1000),
  (extract(epoch from (now() - interval '2 days')) * 1000)::bigint + (g.i * 1000)
from generate_series(1, 2) as g(i)
on conflict (user_id, id) do nothing;

set local role authenticated;
set local "request.jwt.claims" to
  '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select is_empty(
  $$ select * from public.friend_profile_activity_view(
    '22222222-2222-2222-2222-222222222222'::uuid
  ) $$,
  'Accepted friends receive no weekly aggregate until the owner opts in'
);

reset role;
update public.friend_focus_settings
set show_activity = true
where user_id = '22222222-2222-2222-2222-222222222222'::uuid;

set local role authenticated;
set local "request.jwt.claims" to
  '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

select results_eq(
  $$ select focus_minutes, session_count, active_days
     from public.friend_profile_activity_view(
       '22222222-2222-2222-2222-222222222222'::uuid
     ) $$,
  $$ values (60::bigint, 2::bigint, 1::bigint) $$,
  'Opted-in friends receive only the last-seven-days aggregate'
);

select throws_ok(
  $$ select * from public.friend_profile_activity_view(
    '33333333-3333-3333-3333-333333333333'::uuid
  ) $$,
  '42501',
  null,
  'A non-friend cannot query another account activity summary'
);

reset role;
update public.friend_focus_settings
set show_activity = false
where user_id = '22222222-2222-2222-2222-222222222222'::uuid;

set local role authenticated;
set local "request.jwt.claims" to
  '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}';

select results_eq(
  $$ select focus_minutes, session_count, active_days
     from public.friend_profile_activity_view(
       '22222222-2222-2222-2222-222222222222'::uuid
     ) $$,
  $$ values (60::bigint, 2::bigint, 1::bigint) $$,
  'A user can read their own aggregate without enabling friend sharing'
);

reset role;
set local role anon;
set local "request.jwt.claims" to '{}';

select throws_ok(
  $$ select * from public.friend_profile_activity_view(
    '22222222-2222-2222-2222-222222222222'::uuid
  ) $$,
  '42501',
  null,
  'Anonymous users cannot execute the activity summary function'
);

select * from finish();
rollback;
