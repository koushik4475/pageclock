// Hardened ephemeral LiveKit 1:1 audio call signaling, HMAC invite verification,
// short-lived JWT issuer, retry_ring relay & data-only high-priority FCM wake-up.
// ZERO call rows are stored in the database.
//
// Required Supabase secrets:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY
// Required for call creation / joining (start, join):
//   LIVEKIT_URL
//   LIVEKIT_API_KEY
//   LIVEKIT_API_SECRET
// Optional (for waking backgrounded/locked/killed Android phones):
//   FCM_SERVICE_ACCOUNT_JSON
//   CALL_SIGNING_SECRET  (falls back to LIVEKIT_API_SECRET with a one-time warning)

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const INVITE_TTL_MS = 35_000;
const JOIN_JWT_TTL_SECONDS = 90;
const SIGNAL_MAX_AGE_MS = 180_000; // 180s past expiresAt for ringing/busy
const END_MAX_AGE_MS = 60 * 60 * 1000; // 1h past expiresAt so active calls can still hang up cleanly
const DISPLAY_NAME_MAX_LEN = 120;
const AVATAR_URL_MAX_LEN = 512;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

let warnedFallbackSigningSecret = false;

// Lightweight per-isolate sliding-window rate limiter for start / retry_ring.
const RATE_WINDOW_MS = 60_000;
const RATE_LIMITS: Record<string, number> = {
  start: 10,
  retry_ring: 20,
};
const rateBuckets = new Map<string, number[]>();

function checkRateLimit(userId: string, action: string): boolean {
  const maxRequests = RATE_LIMITS[action];
  if (!maxRequests) return true;
  const now = Date.now();
  const key = `${userId}:${action}`;
  const cutoff = now - RATE_WINDOW_MS;
  const timestamps = (rateBuckets.get(key) ?? []).filter((ts) => ts > cutoff);
  if (timestamps.length >= maxRequests) {
    rateBuckets.set(key, timestamps);
    return false;
  }
  timestamps.push(now);
  rateBuckets.set(key, timestamps);
  if (rateBuckets.size > 1000) {
    for (const [k, list] of rateBuckets) {
      const fresh = list.filter((ts) => ts > cutoff);
      if (fresh.length === 0) rateBuckets.delete(k);
      else rateBuckets.set(k, fresh);
    }
  }
  return true;
}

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

function shortUid(uid: string): string {
  return uid.replace(/-/g, "").slice(0, 8).toLowerCase();
}

function sanitizeDisplayName(raw: unknown, fallback: string): string {
  const cleaned = String(raw ?? "")
    .replace(/[\u0000-\u001F\u007F]/g, " ")
    .trim()
    .slice(0, DISPLAY_NAME_MAX_LEN);
  return cleaned || fallback.slice(0, DISPLAY_NAME_MAX_LEN);
}

function sanitizeAvatarUrl(raw: unknown): string {
  const value = String(raw ?? "").trim();
  if (!value || value.length > AVATAR_URL_MAX_LEN) return "";
  try {
    const parsed = new URL(value);
    if (parsed.protocol !== "https:") return "";
    return value;
  } catch {
    return "";
  }
}

function sanitizeReason(raw: unknown, fallback = "ended"): string {
  const cleaned = String(raw ?? "").trim().toLowerCase();
  if (!cleaned || cleaned.length > 32 || !/^[a-z0-9_-]+$/.test(cleaned)) {
    return fallback;
  }
  return cleaned;
}

function isStaleFcmTokenError(status: number, text: string): boolean {
  if (status === 404 || status === 410) return true;
  const upper = text.toUpperCase();
  if (upper.includes("UNREGISTERED") || upper.includes("NOT_FOUND")) return true;
  if (status === 400) {
    const lower = text.toLowerCase();
    return (
      lower.includes("not a valid fcm registration token") ||
      lower.includes("registration token is not a valid") ||
      lower.includes("invalid registration token") ||
      lower.includes("mismatched_credential") ||
      lower.includes("senderid mismatch")
    );
  }
  return false;
}

async function hmacShortSig(secret: string, msg: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(msg)),
  );
  return hexEncode(sig).slice(0, 24);
}

// v2 rooms bind caller -> callee direction explicitly while preserving callId for CallKit matching.
async function signInviteRoomV2(opts: {
  secret: string;
  callId: string;
  callerId: string;
  calleeId: string;
  expiresAt: number;
}): Promise<string> {
  const caller8 = shortUid(opts.callerId);
  const callee8 = shortUid(opts.calleeId);
  const msg = `v2:${opts.callId}:${opts.callerId}:${opts.calleeId}:${opts.expiresAt}`;
  const shortSig = await hmacShortSig(opts.secret, msg);
  return `pc2-${opts.callId}-${opts.expiresAt}-${caller8}-${callee8}-${shortSig}`;
}

async function signInviteRoomLegacy(opts: {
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
  const shortSig = await hmacShortSig(opts.secret, msg);
  return `pc-${opts.callId}-${opts.expiresAt}-${shortSig}`;
}

async function verifyInviteRoom(opts: {
  secret: string;
  roomName: string;
  uidA: string;
  uidB: string;
  checkExpiry: boolean;
  maxAgeMs?: number;
  requiredCallerId?: string;
}): Promise<{ ok: boolean; callId?: string; expiresAt?: number; expired?: boolean; version?: 1 | 2 }> {
  // v2 format: pc2-<callId>-<expiresAt>-<caller8>-<callee8>-<sig24>
  const matchV2 = /^pc2-([0-9a-f-]{36})-(\d{13})-([0-9a-f]{8})-([0-9a-f]{8})-([0-9a-f]{24})$/.exec(
    opts.roomName,
  );
  if (matchV2) {
    const [, callId, expiresRaw, caller8, callee8, givenSig] = matchV2;
    const expiresAt = Number(expiresRaw);
    if (!Number.isFinite(expiresAt)) return { ok: false };

    const candidates: Array<[string, string]> = opts.requiredCallerId
      ? [[opts.requiredCallerId, opts.requiredCallerId === opts.uidA ? opts.uidB : opts.uidA]]
      : [[opts.uidA, opts.uidB], [opts.uidB, opts.uidA]];

    let matched = false;
    for (const [callerId, calleeId] of candidates) {
      if (shortUid(callerId) !== caller8 || shortUid(calleeId) !== callee8) continue;
      const expectedRoom = await signInviteRoomV2({
        secret: opts.secret,
        callId,
        callerId,
        calleeId,
        expiresAt,
      });
      const expectedSig = expectedRoom.split("-").pop() ?? "";
      if (constantTimeEqual(givenSig, expectedSig)) {
        matched = true;
        break;
      }
    }
    if (!matched) return { ok: false };

    const graceMs = opts.checkExpiry ? 5_000 : opts.maxAgeMs;
    if (graceMs !== undefined && Date.now() > expiresAt + graceMs) {
      return { ok: false, callId, expiresAt, expired: true, version: 2 };
    }
    return { ok: true, callId, expiresAt, version: 2 };
  }

  // Legacy v1 format: pc-<callId>-<expiresAt>-<sig24> (backward compat with v1.0.2+518 clients)
  const matchLegacy = /^pc-([0-9a-f-]{36})-(\d{13})-([0-9a-f]{24})$/.exec(opts.roomName);
  if (!matchLegacy) return { ok: false };
  const [, callId, expiresRaw, givenSig] = matchLegacy;
  const expiresAt = Number(expiresRaw);
  if (!Number.isFinite(expiresAt)) return { ok: false };
  const expected = await signInviteRoomLegacy({
    secret: opts.secret,
    callId,
    uidA: opts.uidA,
    uidB: opts.uidB,
    expiresAt,
  });
  const expectedSig = expected.split("-").pop() ?? "";
  if (!constantTimeEqual(givenSig, expectedSig)) return { ok: false };

  const graceMs = opts.checkExpiry ? 5_000 : opts.maxAgeMs;
  if (graceMs !== undefined && Date.now() > expiresAt + graceMs) {
    return { ok: false, callId, expiresAt, expired: true, version: 1 };
  }
  return { ok: true, callId, expiresAt, version: 1 };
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
    .replace(/\\n/g, "\n")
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
      .order("updated_at", { ascending: false })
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
          if (res.status === 401) {
            cachedOAuth = null;
          }
          if (isStaleFcmTokenError(res.status, text)) {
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

function getSigningSecret(apiSecret: string | undefined): string | null {
  const dedicated = Deno.env.get("CALL_SIGNING_SECRET")?.trim();
  if (dedicated) return dedicated;
  if (apiSecret) {
    if (!warnedFallbackSigningSecret) {
      warnedFallbackSigningSecret = true;
      console.warn(
        "CALL_SIGNING_SECRET is not set; falling back to LIVEKIT_API_SECRET for call invite signing.",
      );
    }
    return apiSecret;
  }
  return null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method Not Allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL")?.trim();
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim();
  if (!supabaseUrl || !serviceKey) {
    return json({ error: "Server configuration error" }, 500);
  }

  const authHeader = req.headers.get("Authorization") ?? "";
  if (!authHeader.startsWith("Bearer ")) {
    return json({ error: "Missing authorization token" }, 401);
  }

  const admin = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false },
  });

  const jwt = authHeader.slice(7).trim();
  if (!jwt) {
    return json({ error: "Missing authorization token" }, 401);
  }
  const { data: userData, error: userErr } = await admin.auth.getUser(jwt);
  if (userErr || !userData?.user) {
    return json({ error: "Invalid session" }, 401);
  }
  const user = userData.user;

  const body = await req.json().catch(() => ({}));
  const action = String(body?.action ?? "");

  const livekitUrl = Deno.env.get("LIVEKIT_URL")?.trim();
  const apiKey = Deno.env.get("LIVEKIT_API_KEY")?.trim();
  const apiSecret = Deno.env.get("LIVEKIT_API_SECRET")?.trim();
  const signingSecret = getSigningSecret(apiSecret);

  if (action === "start" || action === "join") {
    if (!livekitUrl || !apiKey || !apiSecret) {
      return json(
        {
          error:
            "Calling is not configured yet. Add LIVEKIT_URL, LIVEKIT_API_KEY, and LIVEKIT_API_SECRET in Supabase secrets.",
        },
        503,
      );
    }
  } else if (action === "retry_ring" || action === "ringing" || action === "busy" || action === "end") {
    if (!signingSecret) {
      return json(
        { error: "Calling is not configured yet. Add CALL_SIGNING_SECRET in Supabase secrets." },
        503,
      );
    }
  }

  try {
    if (action === "start") {
      if (!checkRateLimit(user.id, "start")) {
        return json({ error: "Too many call requests. Please wait a moment." }, 429);
      }
      const calleeId = String(body?.calleeId ?? "").trim();
      if (!calleeId || !UUID_RE.test(calleeId) || calleeId === user.id) {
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
      const displayName = sanitizeDisplayName(
        profile?.display_name ?? user.email?.split("@")[0],
        "PageClock user",
      );
      const avatarUrl = sanitizeAvatarUrl(profile?.avatar_url);

      const callId = crypto.randomUUID();
      const expiresAt = Date.now() + INVITE_TTL_MS;
      const roomName = await signInviteRoomV2({
        secret: signingSecret!,
        callId,
        callerId: user.id,
        calleeId,
        expiresAt,
      });

      const token = await mintLiveKitToken({
        apiKey: apiKey!,
        apiSecret: apiSecret!,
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
        url: livekitUrl!,
        token,
        broadcastOk,
        fcmTokens: pushResult.tokens,
        fcmSent: pushResult.sent,
        fcmFailed: pushResult.failed,
      });
    }

    if (action === "retry_ring") {
      if (!checkRateLimit(user.id, "retry_ring")) {
        return json({ error: "Too many retry requests. Please wait a moment." }, 429);
      }
      const peerId = String(body?.peerId ?? "").trim();
      const roomName = String(body?.roomName ?? "").trim();
      if (!peerId || !UUID_RE.test(peerId) || !roomName || peerId === user.id) {
        return json({ error: "Invalid retry_ring request" }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, peerId))) {
        return json({ error: "Forbidden" }, 403);
      }
      const verified = await verifyInviteRoom({
        secret: signingSecret!,
        roomName,
        uidA: user.id,
        uidB: peerId,
        checkExpiry: true,
        requiredCallerId: user.id,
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
      const displayName = sanitizeDisplayName(
        profile?.display_name ?? user.email?.split("@")[0],
        "PageClock user",
      );
      const avatarUrl = sanitizeAvatarUrl(profile?.avatar_url);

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
      if (!roomName || !peerId || !UUID_RE.test(peerId) || peerId === user.id) {
        return json({ error: "Invalid call invite." }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, peerId))) {
        return json({ error: "You can only join calls with accepted friends." }, 403);
      }

      const verified = await verifyInviteRoom({
        secret: signingSecret!,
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
      const displayName = sanitizeDisplayName(
        profile?.display_name ?? user.email?.split("@")[0],
        "PageClock user",
      );

      const token = await mintLiveKitToken({
        apiKey: apiKey!,
        apiSecret: apiSecret!,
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
        url: livekitUrl!,
        token,
      });
    }

    if (action === "ringing" || action === "busy" || action === "end") {
      const peerId = String(body?.peerId ?? "").trim();
      const roomName = String(body?.roomName ?? "").trim();
      const reason = sanitizeReason(body?.reason, "ended");
      if (!peerId || !UUID_RE.test(peerId) || !roomName || peerId === user.id) {
        return json({ error: "Invalid request" }, 400);
      }
      if (!(await areAcceptedFriends(admin, user.id, peerId))) {
        return json({ error: "Forbidden" }, 403);
      }
      const verified = await verifyInviteRoom({
        secret: signingSecret!,
        roomName,
        uidA: user.id,
        uidB: peerId,
        checkExpiry: false,
        maxAgeMs: action === "end" ? END_MAX_AGE_MS : SIGNAL_MAX_AGE_MS,
      });
      if (!verified.ok) {
        return json(
          { error: verified.expired ? "This call has expired." : "Invalid call invite." },
          verified.expired ? 410 : 403,
        );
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
