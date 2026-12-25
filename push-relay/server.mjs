import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import http2 from "node:http2";

const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || "0.0.0.0";
const APNS_KEY_ID = (process.env.APNS_KEY_ID || "").trim();
const APNS_TEAM_ID = (process.env.APNS_TEAM_ID || "").trim();
const APNS_BUNDLE_ID = (process.env.APNS_BUNDLE_ID || "").trim();
const APNS_PRIVATE_KEY = (
  process.env.APNS_PRIVATE_KEY ||
  (process.env.APNS_PRIVATE_KEY_PATH
    ? fs.readFileSync(process.env.APNS_PRIVATE_KEY_PATH, "utf8")
    : "")
).trim();

const TOKEN_TTL_SECONDS = 50 * 60;
const MAX_BODY_BYTES = 16 * 1024;
let cachedJwt = null;
let cachedJwtAt = 0;

function base64Url(input) {
  return Buffer.from(input)
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

function getApnsJwt() {
  const now = Math.floor(Date.now() / 1000);
  if (cachedJwt && now - cachedJwtAt < TOKEN_TTL_SECONDS) {
    return cachedJwt;
  }
  const header = base64Url(JSON.stringify({ alg: "ES256", kid: APNS_KEY_ID }));
  const claims = base64Url(JSON.stringify({ iss: APNS_TEAM_ID, iat: now }));
  const signingInput = `${header}.${claims}`;
  const sig = crypto.sign("sha256", Buffer.from(signingInput), {
    key: APNS_PRIVATE_KEY,
    dsaEncoding: "ieee-p1363",
  });
  cachedJwt = `${signingInput}.${base64Url(sig)}`;
  cachedJwtAt = now;
  return cachedJwt;
}

function sendApns(token, payload, sandbox) {
  const authority = sandbox
    ? "https://api.sandbox.push.apple.com"
    : "https://api.push.apple.com";
  const jwt = getApnsJwt();
  const data = Buffer.from(JSON.stringify(payload), "utf8");

  return new Promise((resolve, reject) => {
    const client = http2.connect(authority);
    let settled = false;
    const finish = (err, result) => {
      if (settled) return;
      settled = true;
      client.close();
      if (err) reject(err);
      else resolve(result);
    };

    client.on("error", (err) => finish(err));

    const req = client.request({
      ":method": "POST",
      ":path": `/3/device/${token}`,
      authorization: `bearer ${jwt}`,
      "apns-topic": APNS_BUNDLE_ID,
      "apns-push-type": "alert",
      "apns-priority": "10",
      "content-type": "application/json",
      "content-length": data.length,
    });

    req.setTimeout(10_000, () => {
      req.close(http2.constants.NGHTTP2_CANCEL);
      finish(new Error("apns_timeout"));
    });

    let status = 500;
    const chunks = [];
    req.on("response", (headers) => {
      status = Number(headers[":status"] || 500);
    });
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      finish(null, { status, body: Buffer.concat(chunks).toString("utf8") });
    });
    req.on("error", (err) => finish(err));
    req.end(data);
  });
}

function reply(res, status, obj) {
  const raw = JSON.stringify(obj);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(raw),
    "Cache-Control": "no-store",
  });
  res.end(raw);
}

function readJson(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(new Error("too_large"));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
      } catch {
        reject(new Error("invalid_json"));
      }
    });
    req.on("error", reject);
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || "/", "http://localhost");
  if (req.method === "GET" && url.pathname === "/health") {
    return reply(res, 200, {
      ok: true,
      configured: Boolean(APNS_KEY_ID && APNS_TEAM_ID && APNS_BUNDLE_ID && APNS_PRIVATE_KEY),
    });
  }
  if (req.method !== "POST" || url.pathname !== "/v1/push") {
    return reply(res, 404, { error: "not_found" });
  }
  if (!APNS_KEY_ID || !APNS_TEAM_ID || !APNS_BUNDLE_ID || !APNS_PRIVATE_KEY) {
    return reply(res, 503, { error: "apns_not_configured" });
  }

  let body;
  try {
    body = await readJson(req);
  } catch (err) {
    return reply(res, err.message === "too_large" ? 413 : 400, { error: err.message });
  }

  const token = typeof body?.deviceToken === "string" ? body.deviceToken.trim() : "";
  if (!/^[0-9a-fA-F]{32,256}$/.test(token)) {
    return reply(res, 400, { error: "invalid_device_token" });
  }

  const title = String(body?.title || "Remote CLI").slice(0, 120);
  const message = String(body?.body || "").slice(0, 240);
  const serverId = typeof body?.serverId === "string" ? body.serverId.slice(0, 128) : "";
  const sessionId = typeof body?.sessionId === "string" ? body.sessionId.slice(0, 256) : "";
  const sandbox = body?.sandbox === true;
  const interruption =
    body?.interruptionLevel === "time-sensitive" ? "time-sensitive" : "active";

  try {
    const result = await sendApns(
      token,
      {
        aps: {
          alert: { title, body: message },
          sound: "default",
          "interruption-level": interruption,
        },
        serverId,
        sessionId,
      },
      sandbox,
    );
    if (result.status < 200 || result.status >= 300) {
      return reply(res, result.status === 410 ? 410 : 502, {
        error: "apns_rejected",
        status: result.status,
        reason: result.body.slice(0, 200),
      });
    }
    return reply(res, 200, { ok: true });
  } catch {
    return reply(res, 502, { error: "apns_unreachable" });
  }
});

server.listen(PORT, HOST, () => {
  console.log(`remote-cli push-relay listening on http://${HOST}:${PORT}`);
});

for (const sig of ["SIGTERM", "SIGINT"]) {
  process.on(sig, () => {
    server.close(() => process.exit(0));
  });
}
