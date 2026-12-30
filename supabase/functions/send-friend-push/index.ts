// Privacy-safe FCM HTTP v1 push sender for friend_chat_messages and friend_links webhooks.
// Never includes the message body — only "You have a message from <Friend Name>" or
// "<Friend Name> sent you a friend request".
//
// Required Supabase secrets:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY
//   FCM_SERVICE_ACCOUNT_JSON  (Firebase service account JSON string)
//   PUSH_WEBHOOK_SECRET       (required shared secret header x-webhook-secret)

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

function base64UrlEncode(data: Uint8Array): string {
  return btoa(String.fromCharCode(...data))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

async function constantTimeEqual(a: string, b: string): Promise<boolean> {
  const enc = new TextEncoder();
  const [hashA, hashB] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(a)),
    crypto.subtle.digest("SHA-256", enc.encode(b)),
  ]);
  const bytesA = new Uint8Array(hashA);
  const bytesB = new Uint8Array(hashB);
  let diff = 0;
  for (let i = 0; i < bytesA.length; i++) {
    diff |= bytesA[i] ^ bytesB[i];
  }
  return diff === 0;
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
    await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      cryptoKey,
      new TextEncoder().encode(unsigned),
    ),
  );
  const jwt = `${unsigned}.${base64UrlEncode(sig)}`;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    signal: AbortSignal.timeout(5000),
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: jwt,
    }),
  });
  if (!res.ok) throw new Error(`OAuth token failed: ${res.status}`);
  const data = await res.json();
  const token = String(data.access_token);
  cachedOAuth = { token, expiresAt: Date.now() + 50 * 60 * 1000 };
  return token;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    return new Response("Method Not Allowed", { status: 405 });
  }

  const expectedSecret = Deno.env.get("PUSH_WEBHOOK_SECRET");
  const providedSecret = req.headers.get("x-webhook-secret") ?? "";
  if (!expectedSecret || !providedSecret || !(await constantTimeEqual(providedSecret, expectedSecret))) {
    return new Response("Unauthorized", { status: 401 });
  }

  try {
    const body = await req.json();
    const eventType = typeof body?.type === "string" ? body.type.toUpperCase() : "";
    if (eventType === "DELETE") {
      return Response.json({ skipped: true, reason: "delete event" });
    }

    const table = body?.table;
    if (table !== "friend_links" && table !== "friend_chat_messages") {
      return Response.json({ skipped: true, reason: "unsupported table" });
    }

    const record = body?.record ?? body;
    const isFriendRequest = table === "friend_links";
    const isChatUnsend = !isFriendRequest &&
      eventType === "UPDATE" &&
      record?.deleted_at != null &&
      body?.old_record?.deleted_at == null;

    let sender: string | undefined;
    let recipient: string | undefined;

    if (isFriendRequest) {
      if (record?.status !== "pending") {
        return Response.json({ skipped: true, reason: "friend link not pending" });
      }
      if (eventType === "UPDATE") {
        const oldStatus = body?.old_record?.status;
        if (typeof oldStatus !== "string" || oldStatus === "pending") {
          return Response.json({ skipped: true, reason: "status did not transition to pending" });
        }
      }
      sender = record?.requester;
      const userA: string | undefined = record?.user_a;
      const userB: string | undefined = record?.user_b;
      if (sender && userA && userB && (sender === userA || sender === userB)) {
        recipient = userA === sender ? userB : userA;
      }
    } else if (isChatUnsend) {
      sender = record?.sender;
      recipient = record?.recipient;
    } else {
      if (eventType && eventType !== "INSERT") {
        return Response.json({ skipped: true, reason: "non-insert chat event" });
      }
      sender = record?.sender;
      recipient = record?.recipient;
    }

    if (!sender || !recipient || sender === recipient) {
      return Response.json({ skipped: true, reason: "invalid sender/recipient" });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")?.trim();
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim();
    const saRaw = Deno.env.get("FCM_SERVICE_ACCOUNT_JSON");
    if (!supabaseUrl || !serviceRoleKey) {
      return Response.json({ error: "Server configuration error" }, { status: 500 });
    }
    if (!saRaw) {
      return Response.json({ error: "FCM_SERVICE_ACCOUNT_JSON not configured" }, { status: 500 });
    }
    const sa = JSON.parse(saRaw);

    const admin = createClient(supabaseUrl, serviceRoleKey);

    if (!isFriendRequest && !isChatUnsend) {
      const a = sender < recipient ? sender : recipient;
      const b = sender < recipient ? recipient : sender;
      const [{ data: link }, { data: muteRow }] = await Promise.all([
        admin
          .from("friend_links")
          .select("status")
          .eq("user_a", a)
          .eq("user_b", b)
          .maybeSingle(),
        admin
          .from("friend_chat_mutes")
          .select("muted_user_id")
          .eq("user_id", recipient)
          .eq("muted_user_id", sender)
          .maybeSingle(),
      ]);
      if (link?.status !== "accepted") {
        return Response.json({ skipped: true, reason: "not accepted friends" });
      }
      if (muteRow) {
        return Response.json({ skipped: true, reason: "sender muted by recipient" });
      }
    }

    const [
      { data: senderProfile, error: profileErr },
      { data: tokenRows, error: tokenErr },
    ] = await Promise.all([
      admin
        .from("friend_profiles")
        .select("display_name")
        .eq("user_id", sender)
        .maybeSingle(),
      admin
        .from("user_push_tokens")
        .select("token")
        .eq("user_id", recipient)
        .order("updated_at", { ascending: false })
        .limit(50),
    ]);

    if (profileErr || tokenErr) {
      console.error("send-friend-push db error:", { profileErr, tokenErr });
      return Response.json({ error: "Database query failed" }, { status: 500 });
    }

    const tokens = (tokenRows ?? []).map((r: { token: string }) => r.token);
    if (tokens.length === 0) {
      return Response.json({ sent: 0, reason: "no registered tokens" });
    }

    const fallbackSender = isFriendRequest ? "Someone" : "a friend";
    const senderName = (senderProfile?.display_name ?? "").trim() || fallbackSender;
    const accessToken = await getGoogleAccessToken(sa);
    const fcmUrl = `https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`;

    const notificationTitle = isFriendRequest ? "New friend request" : "New message";
    const notificationBody = isFriendRequest
      ? `${senderName} sent you a friend request`
      : `You have a message from ${senderName}`;
    const channelId = isFriendRequest
      ? "pageclock_friend_requests_v1"
      : "pageclock_friend_messages_v2";
    const messageId = typeof record?.id === "string" ? record.id : "";
    const threadId = typeof record?.thread_id === "string" ? record.thread_id : "";

    const dataPayload: Record<string, string> = isFriendRequest
      ? { type: "friend_request", sender_id: sender }
      : isChatUnsend
      ? {
        type: "chat_unsend",
        sender_id: sender,
        ...(messageId ? { message_id: messageId } : {}),
        ...(threadId ? { thread_id: threadId } : {}),
      }
      : {
        type: "chat_message",
        sender_id: sender,
        ...(messageId ? { message_id: messageId } : {}),
        ...(threadId ? { thread_id: threadId } : {}),
      };

    let sent = 0;
    const staleTokens: string[] = [];
    const results = await Promise.allSettled(
      tokens.map(async (token) => {
        const fcmMessage = isChatUnsend
          ? {
            token,
            data: dataPayload,
            android: { priority: "HIGH", ttl: "60s" },
          }
          : {
            token,
            notification: {
              title: notificationTitle,
              body: notificationBody,
            },
            data: dataPayload,
            android: {
              priority: "HIGH",
              notification: {
                channel_id: channelId,
                visibility: "PRIVATE",
                sound: "calm",
                tag: isFriendRequest ? `req_${sender}` : `chat_${sender}`,
              },
            },
          };
        const fcmRes = await fetch(fcmUrl, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${accessToken}`,
            "Content-Type": "application/json",
          },
          signal: AbortSignal.timeout(5000),
          body: JSON.stringify({ message: fcmMessage }),
        });
        if (fcmRes.ok) {
          return { token, outcome: "sent" as const };
        }
        const errText = await fcmRes.text().catch(() => "");
        if (fcmRes.status === 401) {
          cachedOAuth = null;
        }
        if (isStaleFcmTokenError(fcmRes.status, errText)) {
          return { token, outcome: "stale" as const };
        }
        return { token, outcome: "failed" as const };
      }),
    );

    for (const result of results) {
      if (result.status === "fulfilled") {
        if (result.value.outcome === "sent") sent++;
        else if (result.value.outcome === "stale") staleTokens.push(result.value.token);
      }
    }

    if (staleTokens.length > 0) {
      const { error: deleteErr } = await admin
        .from("user_push_tokens")
        .delete()
        .eq("user_id", recipient)
        .in("token", staleTokens);
      if (deleteErr) {
        console.error("send-friend-push stale token cleanup failed:", deleteErr);
      }
    }

    return Response.json({ sent, cleaned: staleTokens.length });
  } catch (err) {
    console.error("send-friend-push error:", err);
    return Response.json({ error: "Internal push error" }, { status: 500 });
  }
});
