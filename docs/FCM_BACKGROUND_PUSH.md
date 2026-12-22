# FCM Background Push Notifications Setup (Friend Messages)

Foreground/in-memory alerts already work via `FriendMessageNotifier` + Supabase Realtime (`assets/audio/calm.wav`).
To also notify users when **PageClock is completely closed**, complete these 4 one-time steps:

1. **Run the migration in Supabase → SQL Editor:**
   Execute `supabase/migrations/0013_friend_push_tokens.sql`.

2. **Deploy the Edge Function:**
   ```bash
   supabase functions deploy send-friend-push --no-verify-jwt
   ```

3. **Add Firebase secrets in Supabase → Edge Functions → Secrets:**
   - `FCM_SERVICE_ACCOUNT_JSON` — JSON contents of your Firebase project's Service Account key (Project Settings → Service accounts → Generate new private key).
   - `PUSH_WEBHOOK_SECRET` — any random secret string.

4. **Create the Database Webhook in Supabase → Database → Webhooks:**
   - Table: `public.friend_chat_messages`
   - Event: `INSERT`
   - Type: `Supabase Edge Functions` → `send-friend-push`
   - HTTP Header: `x-webhook-secret: <PUSH_WEBHOOK_SECRET>`

> Privacy guarantee: `send-friend-push` never sends the message text — only **`You have a message from <Friend Name>`** with `visibility: PRIVATE`.
