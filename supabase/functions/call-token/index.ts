// LiveKit 1:1 audio call signaling & short-lived JWT issuer for PageClock.
//
// Required Supabase secrets:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY
//   LIVEKIT_URL         (e.g. wss://your-project.livekit.cloud)
//   LIVEKIT_API_KEY
//   LIVEKIT_API_SECRET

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
      const callId = String(body?.callId ?? "").trim();
      const reason = String(body?.reason ?? "ended").trim();
      if (!callId) return json({ error: "callId is required" }, 400);

      const { data: call, error: fetchErr } = await admin
        .from("calls")
        .select("*")
        .eq("id", callId)
        .maybeSingle();
      if (fetchErr || !call) return json({ error: "Call not found" }, 404);
      if (call.caller_id !== user.id && call.callee_id !== user.id) {
        return json({ error: "Forbidden" }, 403);
      }

      const allowed = new Set(["ended", "declined", "missed", "cancelled"]);
      const nextStatus = allowed.has(reason)
        ? reason
        : call.status === "ringing"
          ? call.caller_id === user.id
            ? "cancelled"
            : "declined"
          : "ended";

      const { data: updated, error: updErr } = await admin
        .from("calls")
        .update({
          status: nextStatus,
          ended_at: new Date().toISOString(),
        })
        .eq("id", callId)
        .select()
        .single();
      if (updErr) throw updErr;
      return json({ call: updated });
    }

    const livekitUrl = Deno.env.get("LIVEKIT_URL")?.trim();
    const apiKey = Deno.env.get("LIVEKIT_API_KEY")?.trim();
    const apiSecret = Deno.env.get("LIVEKIT_API_SECRET")?.trim();
    if (!livekitUrl || !apiKey || !apiSecret) {
      return json(
        { error: "Calling is not configured yet. Add LIVEKIT_URL, LIVEKIT_API_KEY, and LIVEKIT_API_SECRET in Supabase secrets." },
        503,
      );
    }

    const { data: profile } = await admin
      .from("friend_profiles")
      .select("display_name")
      .eq("user_id", user.id)
      .maybeSingle();
    const displayName = String(profile?.display_name ?? user.email?.split("@")[0] ?? "PageClock user");

    if (action === "start") {
      const calleeId = String(body?.calleeId ?? "").trim();
      const callType = "audio";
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
      const { data: call, error: insErr } = await admin
        .from("calls")
        .insert({
          room_name: roomName,
          caller_id: user.id,
          callee_id: calleeId,
          call_type: callType,
          status: "ringing",
        })
        .select()
        .single();
      if (insErr) throw insErr;

      const token = await mintLiveKitToken({
        apiKey,
        apiSecret,
        identity: user.id,
        name: displayName,
        roomName,
      });

      return json({ call, url: livekitUrl, token });
    }

    if (action === "join") {
      const callId = String(body?.callId ?? "").trim();
      if (!callId) return json({ error: "callId is required" }, 400);

      const { data: call, error: fetchErr } = await admin
        .from("calls")
        .select("*")
        .eq("id", callId)
        .maybeSingle();
      if (fetchErr || !call) return json({ error: "Call not found" }, 404);
      if (call.caller_id !== user.id && call.callee_id !== user.id) {
        return json({ error: "Forbidden" }, 403);
      }
      if (call.status !== "ringing" && call.status !== "active") {
        return json({ error: "Call is no longer active." }, 409);
      }

      let latestCall = call;
      if (call.callee_id === user.id && call.status === "ringing") {
        const { data: updated, error: updErr } = await admin
          .from("calls")
          .update({
            status: "active",
            answered_at: new Date().toISOString(),
          })
          .eq("id", callId)
          .select()
          .single();
        if (updErr) throw updErr;
        latestCall = updated;
      }

      const token = await mintLiveKitToken({
        apiKey,
        apiSecret,
        identity: user.id,
        name: displayName,
        roomName: latestCall.room_name,
      });

      return json({ call: latestCall, url: livekitUrl, token });
    }

    return json({ error: "Unsupported action" }, 400);
  } catch (err) {
    console.error("call-token error:", err);
    return json({ error: "Internal call error" }, 500);
  }
});
