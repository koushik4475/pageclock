// Hardened ephemeral LiveKit 1:1 audio call signaling, HMAC invite verification,
// short-lived JWT issuer, retry_ring relay & data-only high-priority FCM wake-up.
// ZERO call rows are stored in the database.
//
// Required Supabase secrets:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY
//   LIVEKIT_URL
//   LIVEKIT_API_KEY
//   LIVEKIT_API_SECRET
// Optional (for waking backgrounded/locked/killed Android phones):
//   FCM_SERVICE_ACCOUNT_JSON
//   CALL_SIGNING_SECRET  (falls back to HMAC derived from LIVEKIT_API_SECRET)

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const INVITE_TTL_MS = 35_000;
const JOIN_JWT_TTL_SECONDS = 90;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function base64UrlEncode(data: Uint8Array): string {
  return btoa(String.fromCharCode(...data))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

function hexEncode(bytes: Uint8Array): string {
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function constantTimeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

async function signInviteRoom(opts: {
  secret: string;
  callId: string;
  uidA: string;
  uidB: string;
  expiresAt: number;
}): Promise<string> {
  const [sortedA, sortedB] = opts.uidA < opts.uidB
    ? [opts.uidA, opts.uidB]
    : [opts.uidB, opts.uidA];
  const msg = `${opts.callId}:${sortedA}:${sortedB}:${opts.expiresAt}`;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(opts.secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(msg)),
  );
  const shortSig = hexEncode(sig).slice(0, 24);
  return `pc-${opts.callId}-${opts.expiresAt}-${shortSig}`;
}

async function verifyInviteRoom(opts: {
  secret: string;
  roomName: string;
  uidA: string;
  uidB: string;
  checkExpiry: boolean;
}): Promise<{ ok: boolean; callId?: string; expiresAt?: number; expired?: boolean }> {
  const match = /^pc-([0-9a-f-]{36})-(\d{13})-([0-9a-f]{24})$/.exec(opts.roomName);
  if (!match) return { ok: false };
  const [, callId, expiresRaw, givenSig] = match;
  const expiresAt = Number(expiresRaw);
  if (!Number.isFinite(expiresAt)) return { ok: false };
  const expected = await signInviteRoom({
    secret: opts.secret,
    callId,
    uidA: opts.uidA,
    uidB: opts.uidB,
    expiresAt,
  });
  const expectedSig = expected.split("-").pop() ?? "";
  if (!constantTimeEqual(givenSig, expectedSig)) return { ok: false };
  if (opts.checkExpiry && Date.now() > expiresAt + 5_000) {
    return { ok: false, callId, expiresAt, expired: true };
  }
  return { ok: true, callId, expiresAt };
}

async function mintLiveKitToken(opts: {
  apiKey: string;
  apiSecret: string;
  identity: string;
  name: string;
  roomName: string;
}): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const header = base64UrlEncode(
    new TextEncoder().encode(JSON.stringify({ alg: "HS256", typ: "JWT" })),
  );
  const payload = base64UrlEncode(
    new TextEncoder().encode(
      JSON.stringify({
        iss: opts.apiKey,
        sub: opts.identity,
        name: opts.name,
        nbf: now - 5,
        exp: now + JOIN_JWT_TTL_SECONDS,
        jti: crypto.randomUUID(),
        video: {
          room: opts.roomName,
          roomJoin: true,
          canPublish: true,
          canSubscribe: true,
          canPublishData: true,
        },
      }),
    ),
  );
  const unsigned = `${header}.${payload}`;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(opts.apiSecret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(unsigned)),
  );
  return `${unsigned}.${base64UrlEncode(sig)}`;
}

// Cache Google OAuth token in-memory per isolate to cut call setup latency.
let cachedOAuth: { token: string; expiresAt: number } | null = null;

async function getGoogleAccessToken(sa: {
  client_email: string;
  private_key: string;
}): Promise<string> {
  if (cachedOAuth && Date.now() < cachedOAuth.expiresAt) {
    return cachedOAuth.token;
  }
  const now = Math.floor(Date.now() / 1000);
  const header = base64UrlEncode(
    new TextEncoder().encode(JSON.stringify({ alg: "RS256", typ: "JWT" })),
  );
  const payload = base64UrlEncode(
    new TextEncoder().encode(
      JSON.stringify({
        iss: sa.client_email,
        scope: "https://www.googleapis.com/auth/firebase.messaging",
        aud: "https://oauth2.googleapis.com/token",
        iat: now,
        exp: now + 3600,
      }),
    ),
  );
  const unsigned = `${header}.${payload}`;
  const pemBody = sa.private_key
    .replace(/-----BEGIN PRIVATE KEY-----/, "")
    .replace(/-----END PRIVATE KEY-----/, "")
    .replace(/\s+/g, "");
  const keyBytes = Uint8Array.from(atob(pemBody), (c) => c.charCodeAt(0));
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyBytes,
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = new Uint8Array(
    await crypto.subtle.sign("RSASSA-PKCS1-v1_5", cryptoKey, new TextEncoder().encode(unsigned)),
  );
  const jwt = `${unsigned}.${base64UrlEncode(sig)}`;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: jwt,
    }),
    signal: AbortSignal.timeout(5000),
  });
  if (!res.ok) {
    const errText = await res.text().catch(() => "");
    throw new Error(`OAuth token failed: ${res.status} ${errText.slice(0, 200)}`);
  }
  const data = await res.json();
  const token = String(data.access_token);
  cachedOAuth = { token, expiresAt: Date.now() + 50 * 60 * 1000 };
  return token;
}

// Relay an ephemeral event directly to a private Realtime Broadcast channel via REST.
async function relayPrivateBroadcast(opts: {
  supabaseUrl: string;
  serviceKey: string;
  targetUserId: string;
  event: string;
  payload: Record<string, unknown>;
}): Promise<boolean> {
  try {
    const endpoint = `${opts.supabaseUrl}/realtime/v1/api/broadcast`;
    const res = await fetch(endpoint, {
      method: "POST",
      headers: {
        apikey: opts.serviceKey,
        Authorization: `Bearer ${opts.serviceKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messages: [
          {
            topic: `call-signal-${opts.targetUserId}`,
            event: opts.event,
            payload: opts.payload,
            private: true,
          },
        ],
      }),
      signal: AbortSignal.timeout(4000),
    });
    if (!res.ok) {
      const errText = await res.text().catch(() => "");
      console.error(
        `broadcast relay failed (${opts.event} -> ${opts.targetUserId}): HTTP ${res.status} ${errText.slice(0, 300)}`,
      );
      return false;
    }
    return true;
  } catch (err) {
    console.error(`broadcast relay threw (${opts.event}):`, err);
    return false;
  }
}

interface PushResult {
  tokens: number;
  sent: number;
  failed: number;
}

// Data-only high-priority FCM push so Android ALWAYS invokes firebaseBackgroundMessageHandler
// even when killed/backgrounded/locked, enabling full-screen CallKit Answer/Decline UI.
async function sendDataOnlyCallPush(
  admin: ReturnType<typeof createClient>,
  recipientId: string,
  data: Record<string, string>,
): Promise<PushResult> {
  const saRaw = Deno.env.get("FCM_SERVICE_ACCOUNT_JSON");
  if (!saRaw) {
    console.error("FCM_SERVICE_ACCOUNT_JSON secret missing — skipping call wake-up push");
    return { tokens: 0, sent: 0, failed: 0 };
  }
  try {
    const sa = JSON.parse(saRaw);
    const { data: tokenRows, error: tokenErr } = await admin
      .from("user_push_tokens")
      .select("token")
      .eq("user_id", recipientId)
      .limit(20);
    if (tokenErr) {
      console.error(`user_push_tokens query failed for ${recipientId}:`, tokenErr);
      return { tokens: 0, sent: 0, failed: 0 };
    }
    if (!tokenRows || tokenRows.length === 0) {
      console.warn(`No FCM tokens found for recipient ${recipientId} (type=${data.type})`);
      return { tokens: 0, sent: 0, failed: 0 };
    }

    const accessToken = await getGoogleAccessToken(sa);
    const endpoint = `https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`;

    const outcomes = await Promise.allSettled(
      tokenRows.map(async (row) => {
        const message = {
          token: row.token,
          data,
          android: {
            priority: "high",
            ttl: "30s",
          },
        };
        const res = await fetch(endpoint, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${accessToken}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ message }),
          signal: AbortSignal.timeout(5000),
        });
        if (!res.ok) {
          const text = await res.text().catch(() => "");
          console.error(
            `FCM send failed (type=${data.type}, uid=${recipientId}): HTTP ${res.status} ${text.slice(0, 300)}`,
          );
          const shouldDelete =
            res.status === 404 ||
            res.status === 410 ||
            (res.status === 400 &&
              (text.includes("INVALID_ARGUMENT") || text.includes("UNREGISTERED")));
          if (shouldDelete) {
            await admin
              .from("user_push_tokens")
              .delete()
              .eq("user_id", recipientId)
              .eq("token", row.token);
          }
          return false;
        }
        return true;
      }),
    );

    let sent = 0;
    let failed = 0;
    for (const o of outcomes) {
      if (o.status === "fulfilled" && o.value) sent++;
      else failed++;
    }
    return { tokens: tokenRows.length, sent, failed };
  } catch (err) {
    console.error("data-only call push failed:", err);
    return { tokens: 0, sent: 0, failed: 1 };
  }
}

async function areAcceptedFriends(
  admin: ReturnType<typeof createClient>,
  uidA: string,
  uidB: string,
): Promise<boolean> {
  const [userA, userB] = uidA < uidB ? [uidA, uidB] : [uidB, uidA];
  const { data: link } = await admin
    .from("friend_links")
    .select("status")
    .eq("user_a", userA)
    .eq("user_b", userB)
    .maybeSingle();
  return link?.status === "accepted";
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method Not Allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const authHeader = req.headers.get("Authorization") ?? "";
  if (!authHeader.startsWith("Bearer ")) {
    return json({ error: "Missing authorization token" }, 401);
  }

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false },
  });

  const jwt = authHeader.slice(7).trim();
  const { data: userData, error: userErr } = await admin.auth.getUser(jwt);
  if (userErr || !userData?.user) {
    return json({ error: "Invalid session" }, 401);
  }
  const user = userData.user;

  const livekitUrl = Deno.env.get("LIVEKIT_URL")?.trim();
  const apiKey = Deno.env.get("LIVEKIT_API_KEY")?.trim();
  const apiSecret = Deno.env.get("LIVEKIT_API_SECRET")?.trim();
  if (!livekitUrl || !apiKey || !apiSecret) {
    return json(
      {
        error:
          "Calling is not configured yet. Add LIVEKIT_URL, LIVEKIT_API_KEY, and LIVEKIT_API_SECRET in Supabase secrets.",
      },
      503,
    );
  }
  const signingSecret = Deno.env.get("CALL_SIGNING_SECRET")?.trim() || apiSecret;

  const body = await req.json().catch(() => ({}));
  const action = String(body?.action ?? "");

  try {
    if (action === "start") {
      const calleeId = String(body?.calleeId ?? "").trim();
      if (!calleeId || calleeId === user.id) {
        return json({ error: "Invalid calleeId" }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, calleeId))) {
        return json({ error: "You can only call accepted friends." }, 403);
      }

      const { data: profile } = await admin
        .from("friend_profiles")
        .select("display_name, avatar_url")
        .eq("user_id", user.id)
        .maybeSingle();
      const displayName = String(
        profile?.display_name ?? user.email?.split("@")[0] ?? "PageClock user",
      );
      const avatarUrl = String(profile?.avatar_url ?? "");

      const callId = crypto.randomUUID();
      const expiresAt = Date.now() + INVITE_TTL_MS;
      const roomName = await signInviteRoom({
        secret: signingSecret,
        callId,
        uidA: user.id,
        uidB: calleeId,
        expiresAt,
      });

      const token = await mintLiveKitToken({
        apiKey,
        apiSecret,
        identity: user.id,
        name: displayName,
        roomName,
      });

      const ringPayload = {
        callId,
        roomName,
        callerId: user.id,
        callerName: displayName,
        callerAvatar: avatarUrl,
        expiresAt,
      };

      const [broadcastOk, pushResult] = await Promise.all([
        relayPrivateBroadcast({
          supabaseUrl,
          serviceKey,
          targetUserId: calleeId,
          event: "ring",
          payload: ringPayload,
        }),
        sendDataOnlyCallPush(admin, calleeId, {
          type: "incoming_call",
          call_id: callId,
          room_name: roomName,
          caller_id: user.id,
          caller_name: displayName,
          caller_avatar: avatarUrl,
          expires_at: String(expiresAt),
        }),
      ]);

      return json({
        callId,
        roomName,
        expiresAt,
        url: livekitUrl,
        token,
        broadcastOk,
        fcmTokens: pushResult.tokens,
        fcmSent: pushResult.sent,
        fcmFailed: pushResult.failed,
      });
    }

    if (action === "retry_ring") {
      const peerId = String(body?.peerId ?? "").trim();
      const roomName = String(body?.roomName ?? "").trim();
      if (!peerId || !roomName || peerId === user.id) {
        return json({ error: "Invalid retry_ring request" }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, peerId))) {
        return json({ error: "Forbidden" }, 403);
      }
      const verified = await verifyInviteRoom({
        secret: signingSecret,
        roomName,
        uidA: user.id,
        uidB: peerId,
        checkExpiry: true,
      });
      if (!verified.ok) {
        return json(
          { error: verified.expired ? "This call has expired." : "Invalid call invite." },
          verified.expired ? 410 : 403,
        );
      }

      const { data: profile } = await admin
        .from("friend_profiles")
        .select("display_name, avatar_url")
        .eq("user_id", user.id)
        .maybeSingle();
      const displayName = String(
        profile?.display_name ?? user.email?.split("@")[0] ?? "PageClock user",
      );
      const avatarUrl = String(profile?.avatar_url ?? "");

      const broadcastOk = await relayPrivateBroadcast({
        supabaseUrl,
        serviceKey,
        targetUserId: peerId,
        event: "ring",
        payload: {
          callId: verified.callId,
          roomName,
          callerId: user.id,
          callerName: displayName,
          callerAvatar: avatarUrl,
          expiresAt: verified.expiresAt,
        },
      });
      return json({ ok: broadcastOk, broadcastOk });
    }

    if (action === "join") {
      const roomName = String(body?.roomName ?? "").trim();
      const peerId = String(body?.peerId ?? "").trim();
      if (!roomName || !peerId || peerId === user.id) {
        return json({ error: "Invalid call invite." }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, peerId))) {
        return json({ error: "You can only join calls with accepted friends." }, 403);
      }

      const verified = await verifyInviteRoom({
        secret: signingSecret,
        roomName,
        uidA: user.id,
        uidB: peerId,
        checkExpiry: true,
      });
      if (!verified.ok) {
        return json(
          { error: verified.expired ? "This call has expired." : "Invalid call invite." },
          verified.expired ? 410 : 403,
        );
      }

      const { data: profile } = await admin
        .from("friend_profiles")
        .select("display_name")
        .eq("user_id", user.id)
        .maybeSingle();
      const displayName = String(
        profile?.display_name ?? user.email?.split("@")[0] ?? "PageClock user",
      );

      const token = await mintLiveKitToken({
        apiKey,
        apiSecret,
        identity: user.id,
        name: displayName,
        roomName,
      });

      const signalPayload = {
        callId: verified.callId,
        roomName,
        userId: user.id,
      };
      await Promise.allSettled([
        relayPrivateBroadcast({
          supabaseUrl,
          serviceKey,
          targetUserId: peerId,
          event: "accept",
          payload: signalPayload,
        }),
        // Dismiss ringing on user's own other devices (multi-device sync).
        relayPrivateBroadcast({
          supabaseUrl,
          serviceKey,
          targetUserId: user.id,
          event: "answered_elsewhere",
          payload: signalPayload,
        }),
        sendDataOnlyCallPush(admin, user.id, {
          type: "answered_elsewhere",
          call_id: verified.callId ?? "",
          room_name: roomName,
        }),
      ]);

      return json({
        callId: verified.callId,
        roomName,
        expiresAt: verified.expiresAt,
        url: livekitUrl,
        token,
      });
    }

    if (action === "ringing" || action === "busy" || action === "end") {
      const peerId = String(body?.peerId ?? "").trim();
      const roomName = String(body?.roomName ?? "").trim();
      const reason = String(body?.reason ?? "ended").trim();
      if (!peerId || !roomName || peerId === user.id) {
        return json({ error: "Invalid request" }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, peerId))) {
        return json({ error: "Forbidden" }, 403);
      }
      const verified = await verifyInviteRoom({
        secret: signingSecret,
        roomName,
        uidA: user.id,
        uidB: peerId,
        checkExpiry: false,
      });
      if (!verified.ok) {
        return json({ error: "Invalid call invite." }, 403);
      }

      if (action === "ringing") {
        const broadcastOk = await relayPrivateBroadcast({
          supabaseUrl,
          serviceKey,
          targetUserId: peerId,
          event: "ringing",
          payload: { callId: verified.callId, roomName },
        });
        return json({ ok: broadcastOk });
      }

      const event = action === "busy" ? "busy" : "end";
      const safeReason = action === "busy" ? "busy" : reason;
      const tasks: Promise<unknown>[] = [
        relayPrivateBroadcast({
          supabaseUrl,
          serviceKey,
          targetUserId: peerId,
          event,
          payload: { callId: verified.callId, roomName, reason: safeReason },
        }),
      ];
      if (action === "end") {
        tasks.push(
          sendDataOnlyCallPush(admin, peerId, {
            type: "call_ended",
            call_id: verified.callId ?? "",
            room_name: roomName,
            reason: safeReason,
          }),
          // Stop ringing on caller/callee's own other devices too.
          relayPrivateBroadcast({
            supabaseUrl,
            serviceKey,
            targetUserId: user.id,
            event: "end",
            payload: { callId: verified.callId, roomName, reason: safeReason },
          }),
          sendDataOnlyCallPush(admin, user.id, {
            type: "call_ended",
            call_id: verified.callId ?? "",
            room_name: roomName,
            reason: safeReason,
          }),
        );
      }
      await Promise.allSettled(tasks);
      return json({ ok: true });
    }

    return json({ error: "Unsupported action" }, 400);
  } catch (err) {
    console.error("call-token error:", err);
    return json({ error: "Internal call error" }, 500);
  }
});
