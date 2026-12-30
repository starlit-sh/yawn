// Message rules shared by the relay, the counter and the tests. See docs/relay-protocol.md.
// The relay refuses every type that isn't in this list.
export const TYPES = ["wake"];
// All the places Cloudflare accepts as a location hint.
export const REGIONS = ["wnam", "enam", "sam", "weur", "eeur", "apac", "apac-ne", "apac-se", "oc", "afr", "me"];
export const WINDOW = 60;
// How long the iPhone waits for the Mac's answer.
export const REPLY_WAIT = 20_000;
// How long a press waits for a Mac that isn't connected. Most Macs that lose their connection are back within a second.
export const GAP_WAIT = 5_000;
// How long an agent waits for it. Some platforms give up after 60 s.
export const AGENT_WAIT = 45_000;
export const HEX64 = /^[0-9a-f]{64}$/;
export const HEX32 = /^[0-9a-f]{32}$/;
export const LANE = /^[a-z0-9-]{1,32}$/;

export async function sha256hex(text) {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(hash)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// Always looks at the whole text, so the time it takes doesn't tell how much of a guess was right.
export function sameText(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let different = 0;
  for (let i = 0; i < a.length; i++) different |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return different === 0;
}

// Reads a request's body but gives up (null) as soon as it is too big, whatever length the sender claims.
export async function smallBody(request, most) {
  if (!request.body) return "";
  const decoder = new TextDecoder();
  let text = "";
  let size = 0;
  for await (const chunk of request.body) {
    size += chunk.byteLength;
    if (size > most) return null;
    text += decoder.decode(chunk, { stream: true });
  }
  return text + decoder.decode();
}

export const proof = async (key, text) => sha256hex(key + (await sha256hex(key + text)));
export const requestText = (m) => `yawn1\n${m.type}\n${m.ts}\n${m.nonce}\n${m.lane}`;
export const replyText = (nonce, body) => `yawn1-reply\n${nonce}\n${body}`;

// "Bearer <pass>" -> the private name of that Mac's object, or null. The pass itself is never stored.
export async function macId(authorization) {
  const pass = /^Bearer (\S+)$/.exec(authorization || "")?.[1];
  return pass && HEX64.test(pass) ? sha256hex("yawn-id\n" + pass) : null;
}

// Returns a clean copy holding only the known fields, or null.
export function parseRequest(text) {
  if (typeof text !== "string" || text.length > 1024) return null;
  let m;
  try { m = JSON.parse(text); } catch { return null; }
  if (!m || typeof m !== "object" || m.v !== 1) return null;
  if (!TYPES.includes(m.type) || !Number.isSafeInteger(m.ts)) return null;
  for (const [value, rule] of [[m.nonce, HEX32], [m.proof, HEX64], [m.lane, LANE]]) {
    if (typeof value !== "string" || !rule.test(value)) return null;
  }
  return { type: m.type, ts: m.ts, nonce: m.nonce, lane: m.lane, proof: m.proof };
}

// One home or phone gets a whole IPv6 /64, so the limit counts that, not each address in it.
export function limitKey(ip) {
  if (!ip || !ip.includes(":")) return ip || "local";
  const [head, tail] = ip.toLowerCase().split("::");
  const left = head ? head.split(":") : [];
  const right = tail ? tail.split(":") : [];
  const all = tail === undefined ? left : [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  return all.slice(0, 4).map((x) => parseInt(x || "0", 16).toString(16)).join(":");
}

// Many providers give one customer up to a whole /48, which is 65,536 of these /64. So all requests from one /48 share
// a second, higher limit. Null for IPv4.
export const networkKey = (ip) => ip?.includes(":") ? limitKey(ip).split(":").slice(0, 3).join(":") : null;
