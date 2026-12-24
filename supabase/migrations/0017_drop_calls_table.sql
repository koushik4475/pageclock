-- Calls must NOT be stored in the database.
-- All call signaling (ring, accept, decline, cancel, end) now uses ephemeral
-- Supabase Realtime Broadcast + ephemeral FCM data pushes.

drop table if exists public.calls;
