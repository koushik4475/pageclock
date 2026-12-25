-- Secure ephemeral call signaling channels (ZERO call history stored in DB).
-- Users may subscribe (SELECT) ONLY to their own private broadcast inbox:
--   call-signal-<auth.uid()>
-- Direct client INSERT is denied — all call signals are validated & relayed by
-- the `call-token` Edge Function using service_role.

alter table realtime.messages enable row level security;

drop policy if exists call_signal_read_own on realtime.messages;
create policy call_signal_read_own on realtime.messages
  for select to authenticated
  using (
    extension = 'broadcast'
    and realtime.topic() = 'call-signal-' || (select auth.uid())::text
  );

drop policy if exists call_signal_deny_client_write on realtime.messages;
create policy call_signal_deny_client_write on realtime.messages
  for insert to authenticated
  with check (
    extension <> 'broadcast'
    or realtime.topic() not like 'call-signal-%'
  );
