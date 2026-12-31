// The one tool that agents see, "Wake Mac", and the messages (MCP) around it. See "Agents" in docs/relay-protocol.md.
// Two kinds of MCP are in use. Since 2026-07-28 each request says its version. Before that, a program said hello first
// ("initialize"). Platforms use both.
import { KEY } from "./agents.js";
import { ABOUT_TOOL, json, SIGN_IN } from "./oauth.js";
import { sha256hex, smallBody } from "./protocol.js";

const MAX_BODY = 32_768;
const MODERN = "2026-07-28";
const OLDER = ["2025-11-25", "2025-06-18", "2025-03-26"];
const META = "io.modelcontextprotocol/";
const SERVER = { name: "wake-mac", title: "Wake Mac", version: "1.0.0" };
// For the model behind the agent. ChatGPT reads this. Nobody knows about the others, so the description of the tool says
// the same.
export const INSTRUCTIONS = "When a task needs the user's Mac and the Mac doesn't answer, use Wake Mac first. Then wait until the Mac is online, which can take a few minutes, and try again.";
// Never change any of this after the release: Claude then asks its users again whether the tool may be used.
export const TOOL = {
  name: "wake_mac",
  title: "Wake Mac",
  description: "Wakes the user's Mac and keeps it awake for 15 minutes. When a task needs the Mac and it is offline or doesn't answer, use this first, then wait and try again. The Mac can take a few minutes to come online. If it is still offline after 10 minutes, or the work needs longer, use this again. This uses its battery, so use it only when a task needs the Mac. It can't do anything else on the Mac.",
  inputSchema: { type: "object", properties: {}, additionalProperties: false },
  annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
};

// Everything an agent can hear about the Mac.
const SAYS = { awake: "The Mac is awake.", limit: "Too many wakes. Try again later.", late: "The Mac hasn't answered yet. Wait a minute, then try again." };
const wakeResult = (said) => ({
  content: [{ type: "text", text: Object.hasOwn(SAYS, said) ? SAYS[said] : "The Mac couldn't be woken." }],
  isError: said !== "awake",
});
const failed = (status, id, code, message, data) => ({ status, body: { jsonrpc: "2.0", ...(id !== undefined && { id }), error: { code, message, ...(data && { data }) } } });

// A name that isn't plain ASCII comes as =?base64?...?=
function plain(value) {
  const packed = /^=\?base64\?(.*)\?=$/.exec(value ?? "")?.[1];
  if (packed === undefined) return value;
  try { return new TextDecoder().decode(Uint8Array.from(atob(packed), (c) => c.charCodeAt(0))); } catch { return null; }
}

// Answers one message. `wake` is called for a wake and nothing else. Returns { status, body }, or null if the key
// doesn't count any more.
export async function answer(m, headers, wake) {
  if (!m || typeof m !== "object" || m.jsonrpc !== "2.0" || typeof m.method !== "string") return failed(400, undefined, -32600, "Invalid Request");
  if (m.id === undefined) return { status: 202 };       // only tells us something, so it can't wake either
  if (typeof m.id !== "string" && !Number.isSafeInteger(m.id)) return failed(400, undefined, -32600, "Invalid Request");
  const { id, method } = m, params = m.params ?? {}, meta = params._meta ?? {};
  const said = headers.get("MCP-Protocol-Version"), version = meta[META + "protocolVersion"];
  const modern = method !== "initialize" && (version !== undefined || said === MODERN);

  if (modern) {
    if (said !== version || headers.get("Mcp-Method") !== method || method === "tools/call" && plain(headers.get("Mcp-Name")) !== params.name) return failed(400, id, -32020, "Header mismatch");
    if (version !== MODERN) return failed(400, id, -32022, "Unsupported protocol version", { supported: [MODERN], requested: version.slice(0, 40) });
    const able = meta[META + "clientCapabilities"];
    if (!able || typeof able !== "object") return failed(400, id, -32602, "Invalid params: clientCapabilities is missing");
  } else if (method !== "initialize" && said !== null && !OLDER.includes(said)) return failed(400, id, -32600, "Unsupported protocol version");

  const result = (body, lasts) => ({ status: 200, body: { jsonrpc: "2.0", id, result: modern
    ? { resultType: "complete", ...body, ...(lasts && { ttlMs: 86_400_000, cacheScope: "private" }), _meta: { [META + "serverInfo"]: SERVER } } : body } });
  if (method === "initialize") return result({ protocolVersion: OLDER.includes(params.protocolVersion) ? params.protocolVersion : OLDER[0], capabilities: { tools: {} }, serverInfo: SERVER, instructions: INSTRUCTIONS });
  if (method === "server/discover" && modern) return result({ supportedVersions: [MODERN], capabilities: { tools: {} }, instructions: INSTRUCTIONS }, true);
  if (method === "ping") return result({});
  if (method === "tools/list") return result({ tools: [TOOL] }, true);
  if (method !== "tools/call") return failed(modern ? 404 : 200, id, -32601, "Method not found");
  if (params.name !== TOOL.name) return failed(200, id, -32602, "Unknown tool");
  // Whatever else came along, for example the arguments, is neither read nor passed on.
  const heard = await wake();
  return heard === "unknown" ? null : result(wakeResult(heard));
}

// The address /mcp, with or without a ticket (see oauth.js). server: { crowded, address } as in oauth.js, wake(id, key) -> what the Mac says }
async function tool(request, url, { crowded, wake, address }) {
  const signIn = (error) => json(401, { error: error ?? "unauthorized" },
    { "WWW-Authenticate": `Bearer ${error ? `error="${error}", ` : ""}resource_metadata="${url.origin}${ABOUT_TOOL}${url.pathname.slice("/mcp".length)}", scope="wake"` });
  const key = /^Bearer +(\S.*)$/i.exec(request.headers.get("Authorization") ?? "")?.[1], id = KEY.exec(key ?? "")?.[1];
  if (!id) return signIn(key && "invalid_token");
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "POST" });
  const text = await smallBody(request, MAX_BODY);
  if (text === null) return json(413, { error: "invalid_request" });
  const isJson = request.headers.get("Content-Type")?.split(";")[0].trim().toLowerCase() === "application/json";
  let message;
  try { message = JSON.parse(isJson ? text : ""); } catch { return json(400, failed(400, undefined, -32700, "Parse error").body); }
  // Counted for each key, not for the Mac. Otherwise one agent, or a stranger with a made-up key, could keep the others out.
  const done = await answer(message, request.headers, async () =>
    await crowded("AGENTS_PER_ADDRESS", address) || await crowded("AGENTS_PER_MAC", `call:${await sha256hex(`yawn-agent\n${key}`)}`) ? "limit" : wake(id, key));
  return done ? json(done.status, done.body) : signIn("invalid_token");
}

// Which function answers this address, or undefined if it has nothing to do with agents.
export const forAgents = (method, path) => {
  const plain = path.replace(/(?<=^(?:\/\.well-known\/oauth-protected-resource)?\/mcp)\/[0-9a-f]{32}$/, "");
  return plain === "/mcp" ? tool : SIGN_IN[`${method} ${plain}`];
};
