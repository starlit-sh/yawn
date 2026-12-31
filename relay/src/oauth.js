// How an agent's platform (Claude, ChatGPT, Grok Bot) gets its key: the sign-in. See "Agents" in docs/relay-protocol.md.
// This server decides nothing. It sends the browser on to Yawn, and Yawn on the Mac asks the user. Nothing is saved and
// no address from a request is ever opened.
// Each function gets (request, url, server). server: { crowded(limit, key) -> whether there were too many,
//   ask(id, question) -> what the object of that Mac answers, see agents.js, address: the sender's, only for limits }
import { CHALLENGE } from "./agents.js";
import { sha256hex, smallBody } from "./protocol.js";

const MOST = { register: 16_384, address: 8192, token: 8192 };
const LASTS = 30 * 86_400;
const SCOPE = "wake offline_access";
// Only these get a code, and only with exactly this text. Yawn has the same rules, and its rules are the ones that protect.
const PLATFORMS = {
  claude: { name: "Claude", returns: ["https://claude.ai/api/mcp/auth_callback"] },
  // ChatGPT's guide says that it uses the first address for servers that put `iss` into each answer, as this one does. The
  // second one is for the others, with an id for each connector. One maker reports getting it although their server sends `iss`.
  chatgpt: { name: "ChatGPT", returns: ["https://chatgpt.com/connector_platform_oauth_redirect"], also: /^https:\/\/chatgpt\.com\/connector\/oauth\/[A-Za-z0-9_-]{1,64}$/ },
  // Its document also names two addresses on the computer itself. They are left out on purpose: any program on the Mac
  // could wait there for the code.
  grok: { name: "Grok Bot", returns: ["https://www.cursor.com/agents/mcp/oauth/callback", "https://www.cursor.com/bot/mcp/oauth/callback", "https://grok.com/connectors-oauth-exchange-code/"] },
};
const platformOf = (address) => Object.keys(PLATFORMS).find((p) => PLATFORMS[p].returns.includes(address) || PLATFORMS[p].also?.test(address));

export const ABOUT_TOOL = "/.well-known/oauth-protected-resource/mcp";
const HEADERS = { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" };
export const json = (status, body, headers) => new Response(body === undefined ? null : JSON.stringify(body),
  { status, headers: { ...HEADERS, ...(body !== undefined && { "Content-Type": "application/json" }), ...headers } });
const refuse = (error, status = 400) => json(status, { error });
export const busy = (status) => json(status, { error: "temporarily_unavailable" }, status === 429 ? { "Retry-After": "60" } : {});

const isText = (x, most) => typeof x === "string" && x.length > 0 && x.length <= most && /^[\x20-\x7e]*$/.test(x);
// This server has one tool, so a key is always for that. Any other address means a key for somebody else.
const isOurs = (resource, origin) => resource === undefined || ["", "/"].some((end) => resource === origin + end) || typeof resource === "string" && resource.startsWith(origin) && OURS.test(resource.slice(origin.length));
// The address of the tool may end with a ticket: a random number that Yawn made for this one sign-in. The platform sends the
// address back when somebody signs in, and so Yawn sees that it is the connector that its own user has just added. For this
// server a ticket means nothing.
const OURS = /^\/mcp(?:\/([0-9a-f]{32}))?\/?$/;
const ticketOf = (resource, origin) => OURS.exec(resource?.slice(origin.length) ?? "")?.[1];
// The fields by name. One that came twice is null, one that is missing is undefined.
const read = (form, names) => Object.fromEntries(names.map((name) => [name, form.getAll(name).length > 1 ? null : form.get(name) ?? undefined]));

const aboutTool = (request, { origin, pathname }) => json(200, {
  resource: `${origin}/mcp${pathname.slice(ABOUT_TOOL.length)}`, authorization_servers: [origin], bearer_methods_supported: ["header"], scopes_supported: ["wake"], resource_name: "Wake Mac",
});
const aboutSignIn = (request, { origin }) => json(200, {
  issuer: origin, authorization_endpoint: `${origin}/authorize`, token_endpoint: `${origin}/token`, registration_endpoint: `${origin}/register`,
  response_types_supported: ["code"], response_modes_supported: ["query"], grant_types_supported: ["authorization_code", "refresh_token"],
  code_challenge_methods_supported: ["S256"], token_endpoint_auth_methods_supported: ["none"], scopes_supported: ["wake", "offline_access"],
  client_id_metadata_document_supported: true, authorization_response_iss_parameter_supported: true,
  yawn_agents: 1,     // Yawn looks at this to see whether the server can do all this
  yawn_ticket: 1,     // and at this for the tickets
});

// For platforms that introduce themselves here first. The answer depends only on the platform, so nothing has to be saved.
async function register(request) {
  const text = await smallBody(request, MOST.register);
  if (text === null) return refuse("invalid_request", 413);
  let list;
  try { list = JSON.parse(text)?.redirect_uris; } catch { /* refused below */ }
  if (!Array.isArray(list) || !list.length || list.length > 20 || !list.every((x) => typeof x === "string")) return refuse("invalid_client_metadata");
  // One list can name several programs of the same maker. Those we don't know are left out without an error.
  const platform = platformOf(list.find(platformOf));
  if (!platform) return refuse("invalid_redirect_uri");
  return json(201, {
    client_id: `yawn-${platform}`, redirect_uris: list.filter((x) => platformOf(x) === platform), token_endpoint_auth_method: "none",
    grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], scope: SCOPE,
  });
}

const escape = (text) => text.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const page = (status, body, headers, opens) => new Response(`<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">${opens ? `<meta http-equiv="refresh" content="0;url=${escape(opens)}">` : ""}
<title>Wake Mac</title><style>
:root { color-scheme: light dark }
body { font: 16px/1.5 system-ui, sans-serif; max-width: 32rem; margin: 3rem auto; padding: 0 1.25rem }
h1 { font-size: 1.4rem }
a { display: inline-block; font-weight: 600; padding: .55rem 1.6rem; border-radius: .5rem; background: #1463d8; color: #fff; text-decoration: none }
.quiet { opacity: .7 }
</style><body>${body}
`, { status, headers: { ...HEADERS, "Content-Type": "text/html; charset=utf-8", "Referrer-Policy": "no-referrer", "X-Frame-Options": "DENY", "X-Robots-Tag": "noindex",
  "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'", ...headers } });
const didntWork = (status, text, headers) => page(status, `<h1>This didn't work</h1><p>${text}</p>`, headers);
export const goBack = (status, headers) => didntWork(status, "Go back and connect again.", headers);

// The page that opens Yawn. Its link is the only thing in it that comes from the request. The browser asks before it opens
// Yawn, and Yawn asks before anything happens. Any other page could open this link too, so a click here would protect nobody.
async function authorize(request, url, { crowded, address }) {
  if (request.url.length > MOST.address) return goBack(414);
  if (await crowded("SIGN_INS_PER_ADDRESS", address)) return goBack(429, { "Retry-After": "60" });
  const f = read(url.searchParams, ["response_type", "client_id", "redirect_uri", "state", "code_challenge", "code_challenge_method", "resource"]);
  const platform = platformOf(f.redirect_uri);
  if (!platform) return didntWork(400, "Yawn doesn't know the app that sent you here.");
  const state = isText(f.state, 2048) ? f.state : null;
  const error = f.response_type && f.response_type !== "code" ? "unsupported_response_type"
    : !isOurs(f.resource, url.origin) ? "invalid_target"
    : !f.response_type || !state || !isText(f.client_id, 512) || f.code_challenge_method !== "S256" || !CHALLENGE.test(f.code_challenge ?? "") ? "invalid_request" : null;
  const query = (fields) => Object.entries(fields).map(([name, value]) => `${name}=${encodeURIComponent(value)}`).join("&");
  if (error) return new Response(null, { status: 303, headers: { ...HEADERS, "Referrer-Policy": "no-referrer", Location: `${f.redirect_uri}?${query({ error, ...(state && { state }), iss: url.origin })}` } });
  const ticket = ticketOf(f.resource, url.origin);
  const link = `sh.starlit.yawn://agent?${query({ v: "1", server: url.origin, return: f.redirect_uri, client: f.client_id, challenge: f.code_challenge, state, ...(ticket && { ticket }) })}`;
  return page(200, `<h1>Go on in Yawn</h1><p>Yawn on this Mac asks whether ${PLATFORMS[platform].name} may wake it.</p>
<p>If it didn't open:</p>
<p><a href="${escape(link)}">Open Yawn</a></p>
<p class="quiet">Only go on if you just started this in Yawn on this Mac. If somebody sent you this page, close it.</p>`, {}, link);
}

const keys = (id, secret) => json(200, { access_token: `yawn1.${id}.${secret}`, token_type: "Bearer", expires_in: LASTS, refresh_token: `yawn1r.${id}.${secret}`, scope: SCOPE });
const isForm = (request) => request.headers.get("Content-Type")?.split(";")[0].trim().toLowerCase() === "application/x-www-form-urlencoded";

async function token(request, url, server) {
  if (!isForm(request)) return refuse("invalid_request");
  const text = await smallBody(request, MOST.token);
  if (text === null) return refuse("invalid_request", 413);
  const f = read(new URLSearchParams(text), ["grant_type", "code", "client_id", "redirect_uri", "code_verifier", "refresh_token", "resource"]);
  if (Object.values(f).includes(null) || !f.grant_type) return refuse("invalid_request");
  if (!["authorization_code", "refresh_token"].includes(f.grant_type)) return refuse("unsupported_grant_type");
  if (!isOurs(f.resource, url.origin)) return refuse("invalid_target");
  return f.grant_type === "refresh_token" ? renew(f, server) : swap(f, server);
}

// "limit", or what the object says. Counted for each code or key, for the reason in mcp.js.
async function question({ crowded, ask, address }, id, q) {
  if (await crowded("AGENTS_PER_ADDRESS", address) || await crowded("AGENTS_PER_MAC", `token:${q.h}`)) return { agent: "limit" };
  return ask(id, q);
}

// The one-time code from Yawn becomes the key. The Mac made the key already. It gave the browser one half of what it is
// made of (the code) and this server the other (the salt).
async function swap(f, server) {
  if (!f.code || f.redirect_uri === "" || !isText(f.client_id, 512) || !/^[A-Za-z0-9._~-]{43,128}$/.test(f.code_verifier ?? "")) return refuse("invalid_request");
  const id = /^yawn1c\.([0-9a-f]{64})\.[0-9a-f]{64}$/.exec(f.code)?.[1];
  if (!id) return refuse("invalid_grant");
  const verifier = (await sha256hex(f.code_verifier)).match(/../g).map((x) => parseInt(x, 16));
  const { agent, salt } = await question(server, id, {
    ask: "code", h: await sha256hex(`yawn-agent-code\n${f.code}`), client: await sha256hex(`yawn-agent-client\n${f.client_id}`),
    // OAuth 2.1 leaves the return address out here, older platforms send it. The proof (PKCE) is always needed.
    ...(f.redirect_uri && { back: await sha256hex(`yawn-agent-return\n${f.redirect_uri}`) }),
    challenge: btoa(String.fromCharCode(...verifier)).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", ""),
  });
  if (agent === "swapped") return keys(id, await sha256hex(`yawn-agent-key\n${f.code}\n${salt}`));
  return agent === "refused" ? refuse("invalid_grant") : busy(agent === "limit" ? 429 : 503);
}

// Gives back the same key. Only the Mac can make keys, and it may be asleep. So this says no only if the Mac's list is
// there and the key isn't on it. Whoever asks gets nothing that they didn't send.
async function renew(f, server) {
  if (!f.refresh_token) return refuse("invalid_request");
  const [, id, secret] = /^yawn1r\.([0-9a-f]{64})\.([0-9a-f]{64})$/.exec(f.refresh_token) ?? [];
  if (!id) return refuse("invalid_grant");
  const { agent } = await question(server, id, { ask: "key", h: await sha256hex(`yawn-agent\nyawn1.${id}.${secret}`) });
  return agent === "unknown" ? refuse("invalid_grant") : keys(id, secret);
}

export const SIGN_IN = {
  [`GET ${ABOUT_TOOL}`]: aboutTool,
  "GET /.well-known/oauth-protected-resource": aboutTool,
  "GET /.well-known/oauth-authorization-server": aboutSignIn,
  "POST /register": register,
  "GET /authorize": authorize,
  "POST /token": token,
};
