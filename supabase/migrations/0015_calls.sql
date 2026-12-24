-- Phase 1: 1:1 Audio Calling via LiveKit (Android + Web)
-- Tracks call signaling state; LiveKit handles WebRTC audio via short-lived JWTs
-- minted by the `call-token` Edge Function.

create table if not exists public.calls (
  id uuid primary key default gen_random_uuid(),
  room_name text not null unique,
  caller_id uuid not null references auth.users on delete cascade,
  callee_id uuid not null references auth.users on delete cascade,
  call_type text not null default 'audio' check (call_type = 'audio'),
  status text not null default 'ringing' check (
    status in ('ringing', 'active', 'ended', 'declined', 'missed', 'cancelled')
  ),
  created_at timestamptz not null default now(),
  answered_at timestamptz,
  ended_at timestamptz,
  check (caller_id <> callee_id)
);

create index if not exists calls_callee_status_idx
  on public.calls (callee_id, status, created_at desc);

create index if not exists calls_caller_created_idx
  on public.calls (caller_id, created_at desc);

alter table public.calls enable row level security;

revoke all on public.calls from public, anon, authenticated;
grant select on public.calls to authenticated;

drop policy if exists calls_participant_read on public.calls;
create policy calls_participant_read on public.calls
  for select to authenticated
  using ((select auth.uid()) in (caller_id, callee_id));

do $$
begin
  alter publication supabase_realtime add table public.calls;
exception
  when duplicate_object then null;
end $$;
