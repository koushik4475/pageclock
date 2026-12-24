// Ephemeral LiveKit 1:1 audio call JWT issuer & push wake-up for PageClock.
// ZERO call rows are stored in the database — signaling is purely ephemeral
// via Supabase Realtime Broadcast + FCM high-priority data messages.
//
// Required Supabase secrets:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY
//   LIVEKIT_URL
//   LIVEKIT_API_KEY
//   LIVEKIT_API_SECRET
// Optional (for waking backgrounded/locked Android phones):
//   FCM_SERVICE_ACCOUNT_JSON

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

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

async function mintLiveKitToken(opts: {
  apiKey: string;
  apiSecret: string;
  identity: string;
  name: string;
  roomName: string;
  ttlSeconds?: number;
}): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const ttl = opts.ttlSeconds ?? 3600;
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
        exp: now + ttl,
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

async function getGoogleAccessToken(sa: {
  client_email: string;
  private_key: string;
}): Promise<string> {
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
  if (!res.ok) throw new Error(`OAuth token failed: ${res.status}`);
  const data = await res.json();
  return data.access_token as string;
}

async function sendEphemeralCallPush(
  admin: ReturnType<typeof createClient>,
  recipientId: string,
  opts: {
    data: Record<string, string>;
    title?: string;
    body?: string;
  },
) {
  const saRaw = Deno.env.get("FCM_SERVICE_ACCOUNT_JSON");
  if (!saRaw) return;
  try {
    const sa = JSON.parse(saRaw);
    const { data: tokenRows } = await admin
      .from("user_push_tokens")
      .select("token")
      .eq("user_id", recipientId)
      .limit(20);
    if (!tokenRows || tokenRows.length === 0) return;

    const accessToken = await getGoogleAccessToken(sa);
    const endpoint = `https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`;

    await Promise.allSettled(
      tokenRows.map(async (row) => {
        const message: Record<string, unknown> = {
          token: row.token,
          data: opts.data,
          android: {
            priority: "HIGH",
            ttl: "35s",
            ...(opts.title
              ? {
                  notification: {
                    channel_id: "pageclock_incoming_calls_v1",
                    sound: "calm",
                    visibility: "PRIVATE",
                    title: opts.title,
                    body: opts.body ?? "",
                  },
                }
              : {}),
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
        if (res.status === 404 || res.status === 410) {
          await admin.from("user_push_tokens").delete().eq("token", row.token);
        }
      }),
    );
  } catch (err) {
    console.warn("ephemeral call push skipped:", err);
  }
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

  const body = await req.json().catch(() => ({}));
  const action = String(body?.action ?? "");

  try {
    if (action === "end") {
      const peerId = String(body?.peerId ?? "").trim();
      const roomName = String(body?.roomName ?? "").trim();
      if (peerId && roomName) {
        await sendEphemeralCallPush(admin, peerId, {
          data: {
            type: "call_ended",
            roomName,
            reason: String(body?.reason ?? "ended"),
          },
        });
      }
      return json({ ok: true });
    }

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

    const { data: profile } = await admin
      .from("friend_profiles")
      .select("display_name, avatar_url")
      .eq("user_id", user.id)
      .maybeSingle();
    const displayName = String(
      profile?.display_name ?? user.email?.split("@")[0] ?? "PageClock user",
    );
    const avatarUrl = String(profile?.avatar_url ?? "");

    if (action === "start") {
      const calleeId = String(body?.calleeId ?? "").trim();
      if (!calleeId || calleeId === user.id) {
        return json({ error: "Invalid calleeId" }, 400);
      }

      const [userA, userB] = user.id < calleeId ? [user.id, calleeId] : [calleeId, user.id];
      const { data: link } = await admin
        .from("friend_links")
        .select("status")
        .eq("user_a", userA)
        .eq("user_b", userB)
        .maybeSingle();
      if (!link || link.status !== "accepted") {
        return json({ error: "You can only call accepted friends." }, 403);
      }

      const roomName = `pc-${crypto.randomUUID()}`;
      const token = await mintLiveKitToken({
        apiKey,
        apiSecret,
        identity: user.id,
        name: displayName,
        roomName,
      });

      // Wake callee's Android phone via ephemeral high-priority FCM push (no DB write!)
      await sendEphemeralCallPush(admin, calleeId, {
        title: displayName,
        body: "Incoming audio call…",
        data: {
          type: "incoming_call",
          roomName,
          callerId: user.id,
          callerName: displayName,
          callerAvatar: avatarUrl,
        },
      });

      return json({ roomName, url: livekitUrl, token });
    }

    if (action === "join") {
      const roomName = String(body?.roomName ?? "").trim();
      const peerId = String(body?.peerId ?? "").trim();
      if (!roomName || !roomName.startsWith("pc-") || !peerId) {
        return json({ error: "Invalid roomName or peerId" }, 400);
      }

      const [userA, userB] = user.id < peerId ? [user.id, peerId] : [peerId, user.id];
      const { data: link } = await admin
        .from("friend_links")
        .select("status")
        .eq("user_a", userA)
        .eq("user_b", userB)
        .maybeSingle();
      if (!link || link.status !== "accepted") {
        return json({ error: "You can only join calls with accepted friends." }, 403);
      }

      const token = await mintLiveKitToken({
        apiKey,
        apiSecret,
        identity: user.id,
        name: displayName,
        roomName,
      });

      return json({ roomName, url: livekitUrl, token });
    }

    return json({ error: "Unsupported action" }, 400);
  } catch (err) {
    console.error("call-token error:", err);
    return json({ error: "Internal call error" }, 500);
  }
});
