// Zero-dependency Cloudflare Worker APNs Push Relay for Remote CLI.
// Keeps the APNs .p8 private key strictly on your relay, never on user machines.

const TOKEN_TTL_SECONDS = 50 * 60;
let cachedJwt = null;
let cachedJwtAt = 0;

function base64UrlEncode(bytes) {
  let binary = "";
  const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  for (let i = 0; i < view.length; i++) binary += String.fromCharCode(view[i]);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function pemToDer(pem) {
  const cleaned = pem
    .replace(/-----BEGIN PRIVATE KEY-----/g, "")
    .replace(/-----END PRIVATE KEY-----/g, "")
    .replace(/\s+/g, "");
  const binary = atob(cleaned);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes.buffer;
}

async function getApnsJwt(env) {
  const now = Math.floor(Date.now() / 1000);
  if (cachedJwt && now - cachedJwtAt < TOKEN_TTL_SECONDS) {
    return cachedJwt;
  }
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(env.APNS_PRIVATE_KEY),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const encoder = new TextEncoder();
  const header = base64UrlEncode(
    encoder.encode(JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID })),
  );
  const claims = base64UrlEncode(
    encoder.encode(JSON.stringify({ iss: env.APNS_TEAM_ID, iat: now })),
  );
  const signingInput = `${header}.${claims}`;
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    encoder.encode(signingInput),
  );
  // Web Crypto ECDSA returns raw 64-byte IEEE P1363 (r || s), which JWT ES256 expects directly.
  cachedJwt = `${signingInput}.${base64UrlEncode(new Uint8Array(signature))}`;
  cachedJwtAt = now;
  return cachedJwt;
}

function json(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/health") {
      return json(200, { ok: true, configured: Boolean(env.APNS_KEY_ID && env.APNS_PRIVATE_KEY) });
    }
    if (request.method !== "POST" || url.pathname !== "/v1/push") {
      return json(404, { error: "not_found" });
    }
    if (!env.APNS_KEY_ID || !env.APNS_PRIVATE_KEY || !env.APNS_TEAM_ID || !env.APNS_BUNDLE_ID) {
      return json(503, { error: "apns_not_configured" });
    }

    let body;
    try {
      body = await request.json();
    } catch {
      return json(400, { error: "invalid_json" });
    }

    const token = typeof body?.deviceToken === "string" ? body.deviceToken.trim() : "";
    if (!/^[0-9a-fA-F]{32,256}$/.test(token)) {
      return json(400, { error: "invalid_device_token" });
    }
    const title = String(body?.title || "Remote CLI").slice(0, 120);
    const message = String(body?.body || "").slice(0, 240);
    const serverId = typeof body?.serverId === "string" ? body.serverId.slice(0, 128) : "";
    const sessionId = typeof body?.sessionId === "string" ? body.sessionId.slice(0, 256) : "";
    const sandbox = body?.sandbox === true;
    const interruption = body?.interruptionLevel === "time-sensitive" ? "time-sensitive" : "active";

    const apnsHost = sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com";
    const jwt = await getApnsJwt(env);

    const apnsPayload = {
      aps: {
        alert: { title, body: message },
        sound: "default",
        "interruption-level": interruption,
      },
      serverId,
      sessionId,
    };

    const apnsResponse = await fetch(`${apnsHost}/3/device/${token}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${jwt}`,
        "apns-topic": env.APNS_BUNDLE_ID,
        "apns-push-type": "alert",
        "apns-priority": "10",
        "content-type": "application/json",
      },
      body: JSON.stringify(apnsPayload),
    });

    if (!apnsResponse.ok) {
      const reason = await apnsResponse.text().catch(() => "");
      return json(apnsResponse.status === 410 ? 410 : 502, {
        error: "apns_rejected",
        status: apnsResponse.status,
        reason: reason.slice(0, 200),
      });
    }
    return json(200, { ok: true });
  },
};
