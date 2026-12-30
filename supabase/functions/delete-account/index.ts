import { createClient } from "jsr:@supabase/supabase-js@2";

const configured = (Deno.env.get("ALLOWED_ORIGINS") ?? "")
  .split(",")
  .map((v) => v.trim())
  .filter(Boolean); // exact origins only, fail-closed
const allowed = configured.length > 0
  ? configured
  : ["https://pageclock.pages.dev"];

const cors = (origin: string | null): Record<string, string> => {
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
  if (origin && allowed.includes(origin)) {
    headers["Access-Control-Allow-Origin"] = origin;
  }
  return headers;
};

Deno.serve(async (req) => {
  const h = cors(req.headers.get("origin"));
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: h });
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405, headers: h });

  const authorization = req.headers.get("authorization") ?? "";
  if (!/^Bearer\s+/i.test(authorization)) {
    return new Response("Unauthorized", { status: 401, headers: h });
  }
  const jwt = authorization.replace(/^Bearer\s+/i, "").trim();
  if (!jwt) {
    return new Response("Unauthorized", { status: 401, headers: h });
  }

  const url = Deno.env.get("SUPABASE_URL")?.trim();
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY")?.trim();
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")?.trim();
  if (!url || !anonKey || !serviceKey) {
    return new Response("Server configuration error", { status: 500, headers: h });
  }

  const userClient = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: { user }, error } = await userClient.auth.getUser(jwt); // target = caller; never from the body
  if (error || !user) return new Response("Unauthorized", { status: 401, headers: h });

  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { error: delErr } = await admin.auth.admin.deleteUser(user.id); // cascades reading_sessions
  return new Response(
    JSON.stringify({ ok: !delErr }),
    { status: delErr ? 500 : 200, headers: { ...h, "content-type": "application/json" } },
  );
});
