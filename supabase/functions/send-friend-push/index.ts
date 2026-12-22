// Privacy-safe FCM HTTP v1 push sender for friend_chat_messages INSERT webhooks.
// Never includes the message body — only "You have a message from <Friend Name>".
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
    const sender: string | undefined = record?.sender;
    const recipient: string | undefined = record?.recipient;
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
        .eq("user_id", recipient),
    ]);

    const tokens = (tokenRows ?? []).map((r: { token: string }) => r.token);
    if (tokens.length === 0) {
      return Response.json({ sent: 0, reason: "no registered tokens" });
    }

    const friendName = (senderProfile?.display_name ?? "").trim() || "a friend";
    const accessToken = await getGoogleAccessToken(sa);
    const fcmUrl = `https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`;

    let sent = 0;
    const staleTokens: string[] = [];
    for (const token of tokens) {
      const fcmRes = await fetch(fcmUrl, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          message: {
            token,
            notification: {
              title: "New message",
              body: `You have a message from ${friendName}`,
            },
            android: {
              priority: "HIGH",
              notification: {
                channel_id: "pageclock_friend_messages",
                visibility: "PRIVATE",
                default_sound: true,
              },
            },
          },
        }),
      });
      if (fcmRes.ok) {
        sent++;
      } else if (fcmRes.status === 404 || fcmRes.status === 410) {
        staleTokens.push(token);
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
