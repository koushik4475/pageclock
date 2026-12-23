// Privacy-safe FCM HTTP v1 push sender for friend_chat_messages and friend_links INSERT webhooks.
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
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: jwt,
    }),
  });
  if (!res.ok) throw new Error(`OAuth token failed: ${res.status}`);
  const data = await res.json();
  return data.access_token as string;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    return new Response("Method Not Allowed", { status: 405 });
  }

  const expectedSecret = Deno.env.get("PUSH_WEBHOOK_SECRET");
  if (!expectedSecret || req.headers.get("x-webhook-secret") !== expectedSecret) {
    return new Response("Unauthorized", { status: 401 });
  }

  try {
    const body = await req.json();
    const record = body?.record ?? body;
    const isFriendRequest = body?.table === "friend_links";

    let sender: string | undefined;
    let recipient: string | undefined;

    if (isFriendRequest) {
      if (record?.status !== "pending") {
        return Response.json({ skipped: true, reason: "friend link not pending" });
      }
      if (body?.type === "UPDATE" && body?.old_record?.status === "pending") {
        return Response.json({ skipped: "already_pending" });
      }
      sender = record?.requester;
      const userA: string | undefined = record?.user_a;
      const userB: string | undefined = record?.user_b;
      if (sender && userA && userB && (sender === userA || sender === userB)) {
        recipient = userA === sender ? userB : userA;
      }
    } else {
      sender = record?.sender;
      recipient = record?.recipient;
    }

    if (!sender || !recipient || sender === recipient) {
      return Response.json({ skipped: true, reason: "invalid sender/recipient" });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const saRaw = Deno.env.get("FCM_SERVICE_ACCOUNT_JSON");
    if (!saRaw) {
      return Response.json({ error: "FCM_SERVICE_ACCOUNT_JSON not configured" }, { status: 500 });
    }
    const sa = JSON.parse(saRaw);

    const admin = createClient(supabaseUrl, serviceRoleKey);

    const [{ data: senderProfile }, { data: tokenRows }] = await Promise.all([
      admin
        .from("friend_profiles")
        .select("display_name")
        .eq("user_id", sender)
        .maybeSingle(),
      admin
        .from("user_push_tokens")
        .select("token")
        .eq("user_id", recipient)
        .limit(50),
    ]);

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
    const dataPayload = isFriendRequest ? { type: "friend_request" } : undefined;

    let sent = 0;
    const staleTokens: string[] = [];
    const results = await Promise.allSettled(
      tokens.map(async (token) => {
        const fcmRes = await fetch(fcmUrl, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${accessToken}`,
            "Content-Type": "application/json",
          },
          signal: AbortSignal.timeout(5000),
          body: JSON.stringify({
            message: {
              token,
              notification: {
                title: notificationTitle,
                body: notificationBody,
              },
              ...(dataPayload ? { data: dataPayload } : {}),
              android: {
                priority: "HIGH",
                notification: {
                  channel_id: channelId,
                  visibility: "PRIVATE",
                  sound: "calm",
                },
              },
            },
          }),
        });
        if (fcmRes.ok) {
          return { token, outcome: "sent" as const };
        }
        if (fcmRes.status === 404 || fcmRes.status === 410) {
          return { token, outcome: "stale" as const };
        }
        if (fcmRes.status === 400) {
          const errText = await fcmRes.text().catch(() => "");
          if (errText.includes("INVALID_ARGUMENT") || errText.includes("UNREGISTERED")) {
            return { token, outcome: "stale" as const };
          }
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
      await admin
        .from("user_push_tokens")
        .delete()
        .eq("user_id", recipient)
        .in("token", staleTokens);
    }

    return Response.json({ sent, cleaned: staleTokens.length });
  } catch (err) {
    return Response.json({ error: String(err) }, { status: 500 });
  }
});
