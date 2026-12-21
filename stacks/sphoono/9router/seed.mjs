// Seeds a fresh 9router: registers NINEROUTER_API_KEY, the key the user's
// other stacks call it with, turns on the token savers Headroom, Caveman and
// Ponytail and REA allow, and creates the factory-coding combo from the
// OpenCode free models 9router offers without any provider. It does nothing
// once 9router has an API key, so what users change in the dashboard
// afterwards stays theirs.
const base = process.env.NINEROUTER_URL ?? "http://9router:20128";
const { INITIAL_PASSWORD: password, NINEROUTER_API_KEY: apiKey } = process.env;
const comboName = "factory-coding";

if (!password || !apiKey) {
  console.error("INITIAL_PASSWORD and NINEROUTER_API_KEY must be set");
  process.exit(1);
}

async function call(
  path,
  { cookie, bearer, body, method, headers: extra } = {},
) {
  const headers = { "content-type": "application/json", ...extra };
  if (cookie) headers.cookie = cookie;
  if (bearer) headers.authorization = `Bearer ${bearer}`;
  const res = await fetch(base + path, {
    method: method ?? (body ? "POST" : "GET"),
    headers,
    body: body && JSON.stringify(body),
  });
  if (!res.ok)
    throw new Error(
      `${method ?? (body ? "POST" : "GET")} ${path}: HTTP ${res.status} ${await res.text()}`,
    );
  return res;
}

// Logging in works only while the dashboard still has INITIAL_PASSWORD; once
// someone sets their own password, 9router is set up and seeding is skipped.
const login = await fetch(base + "/api/auth/login", {
  method: "POST",
  headers: { "content-type": "application/json" },
  body: JSON.stringify({ password }),
});
if (login.status === 401) {
  console.log(
    "The dashboard password was changed, so 9router is already set up",
  );
  process.exit(0);
}
if (!login.ok)
  throw new Error(`login: HTTP ${login.status} ${await login.text()}`);
const cookie = login.headers
  .getSetCookie()
  .map((c) => c.split(";")[0])
  .join("; ");

const { keys } = await (await call("/api/keys", { cookie })).json();
if (keys.length > 0) {
  console.log(`9router already has ${keys.length} API key(s); nothing to seed`);
  process.exit(0);
}

// OpenCode's free models change often, and 9router's built-in list of them
// goes stale, so ask OpenCode Zen which are free now, the way 9router's own
// live catalog does, and keep those that can call tools, which agents need.
// Do it before changing anything, so a failure here leaves 9router unseeded
// and the next run tries again.
const zen = await fetch("https://opencode.ai/zen/v1/models", {
  headers: { "x-opencode-client": "desktop" },
});
if (!zen.ok) throw new Error(`OpenCode Zen's model list: HTTP ${zen.status}`);
const free = (await zen.json()).data
  .filter(
    (m) =>
      (m.id.endsWith("-free") || m.id === "big-pickle") &&
      m.capabilities?.tools?.supported,
  )
  .map((m) => `oc/${m.id}`);
if (free.length === 0)
  throw new Error("OpenCode Zen lists no free models that can call tools");

// API keys get random values when created through the API, so the key goes in
// through a database import, which keeps the value it is given. The import
// replaces the whole database, so start from an export of it, and add the
// combo in the same import, so the seed is applied whole or not at all.
const db = await (
  await call("/api/settings/database", {
    cookie,
    headers: { "x-9r-password": password },
  })
).json();
db.apiKeys.push({
  id: crypto.randomUUID(),
  key: apiKey,
  name: "stacks",
  isActive: true,
});
db.combos.push({ id: crypto.randomUUID(), name: comboName, models: free });
// Headroom compresses requests, Caveman asks for terse output, and Ponytail
// for minimal code; each keeps 9router's default level.
db.settings = {
  ...db.settings,
  headroomEnabled: true,
  cavemanEnabled: true,
  ponytailEnabled: true,
  // The user does reverse engineering on their own software, so agents get
  // REA's guidance in place of Claude Code's security-policy paragraph.
  reaAllowEnabled: true,
};
await call("/api/settings/database", { cookie, body: { ...db, password } });
console.log(
  `Registered the stacks' API key, enabled Headroom, Caveman, Ponytail and REA allow, and created the ${comboName} combo from ${free.length} models: ${free.join(", ")}`,
);
