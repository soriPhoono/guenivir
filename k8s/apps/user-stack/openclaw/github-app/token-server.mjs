// Serves short-lived GitHub App installation tokens on 127.0.0.1:18790/token.
// Runs in its own container, the only one that mounts the App's private key,
// so the agents' shell can obtain tokens that expire within the hour but never
// the key itself.
import { createSign } from "node:crypto";
import { readFileSync } from "node:fs";
import http from "node:http";

const appId = process.env.GITHUB_APP_ID;
const installationId = process.env.GITHUB_APP_INSTALLATION_ID;
const key = readFileSync("/var/run/github-app/private-key.pem", "utf8");
let cached = null; // { token, expires }

const b64 = (v) => Buffer.from(JSON.stringify(v)).toString("base64url");

function appJwt() {
  const now = Math.floor(Date.now() / 1000);
  const data = `${b64({ alg: "RS256", typ: "JWT" })}.${b64({ iat: now - 60, exp: now + 540, iss: appId })}`;
  return `${data}.${createSign("RSA-SHA256").update(data).sign(key, "base64url")}`;
}

async function installationToken() {
  // Reuse a token while it has more than ten minutes left.
  if (cached && cached.expires - Date.now() > 10 * 60 * 1000)
    return cached.token;
  const res = await fetch(
    `https://api.github.com/app/installations/${installationId}/access_tokens`,
    {
      method: "POST",
      headers: {
        Authorization: `Bearer ${appJwt()}`,
        Accept: "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "openclaw-foundry-token-server",
      },
    },
  );
  if (!res.ok)
    throw new Error(`GitHub answered ${res.status}: ${await res.text()}`);
  const body = await res.json();
  cached = { token: body.token, expires: Date.parse(body.expires_at) };
  return cached.token;
}

http
  .createServer(async (req, res) => {
    if (req.url === "/healthz") return res.writeHead(200).end("ok\n");
    if (req.url !== "/token") return res.writeHead(404).end();
    try {
      const token = await installationToken();
      res.writeHead(200, { "Content-Type": "text/plain" }).end(token);
    } catch (err) {
      console.error(err.message);
      res.writeHead(502).end("token unavailable\n");
    }
  })
  .listen(18790, "127.0.0.1", () =>
    console.log("serving installation tokens on 127.0.0.1:18790"),
  );
