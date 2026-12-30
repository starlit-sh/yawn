// What the object of one Mac does for the agents that may wake it, with no Cloudflare code in it so it can be tested
// anywhere. See "Agents" in docs/relay-protocol.md.
// An agent can cause one thing only, a wake. Its key passes through here and is never kept: the Mac sends hashes, and
// they stay with its open connection. Nothing in this file can reach the storage.
// platform: { now(), line() -> the Mac's open connection or null,
//   hold({ h, nonce }) -> whatever stands for the agent that waits for the Mac's answer,
//   waiting() -> [{ h, nonce, say(text), end(result) }], those that still wait }
// A connection is { agents, keep(agents), send(text), open }. `agents` is what the Mac last sent on it.
import { HEX32, HEX64, sameText } from "./protocol.js";

export const KEY = /^yawn1\.([0-9a-f]{64})\.[0-9a-f]{64}$/;
export const CHALLENGE = /^[A-Za-z0-9_-]{43}$/;
const RESULTS = ["awake", "no", "limit", "unknown"];
const MOST_KEYS = 8;
const LONGEST_REST = 86_400;
const CODE_LASTS = 120;

const isHex = (...all) => all.every((x) => typeof x === "string" && HEX64.test(x));
const isWhole = (x, least, most) => Number.isInteger(x) && x >= least && x <= most;

// A clean copy of the Mac's list, or null if anything in it has the wrong form. The Mac sends durations, because its
// clock may differ. Here they become times.
export function readList(m, now) {
  if (m?.v !== 1 || !Array.isArray(m.keys) || m.keys.length > MOST_KEYS) return null;
  if (!m.keys.every((k) => isHex(k?.h) && isWhole(k.rest, 0, LONGEST_REST))) return null;
  const keys = m.keys.map(({ h, rest }) => ({ h, until: now + rest * 1000 }));
  if (m.code === undefined) return { keys };
  const { h, salt, challenge, client, return: back, left } = m.code ?? {};
  if (!isHex(h, salt, client, back) || !isWhole(left, 1, CODE_LASTS)) return null;
  if (typeof challenge !== "string" || !CHALLENGE.test(challenge)) return null;
  return { keys, code: { h, salt, challenge, client, back, until: now + left * 1000 } };
}

// Never stops at a hit, so the time it takes doesn't tell where in the list a key is.
function find({ keys }, h) {
  let found = null;
  for (const key of keys) if (sameText(key.h, h)) found = { until: Math.max(key.until, found?.until ?? 0) };
  return found;
}

export class Agents {
  constructor(platform) { this.p = platform; }

  // The worker's questions. It only sends hashes. Whatever this can't read gets an answer that the worker doesn't know
  // either, and then nobody is woken.
  answer(text) {
    let q;
    try { q = JSON.parse(text); } catch { return {}; }
    if (q?.v !== 1 || !isHex(q.h)) return {};
    if (q.ask === "wake" && typeof q.nonce === "string" && HEX32.test(q.nonce)) return this.wake(q);
    if (q.ask === "key") return this.has(q);
    if (q.ask === "code" && isHex(q.client) && (q.back === undefined || isHex(q.back)) && typeof q.challenge === "string") return this.swap(q);
    return {};
  }

  // Without a list it isn't known whether the key still counts, so that must never sound like "unknown".
  has({ h }) {
    const agents = this.p.line()?.agents;
    return { agent: !agents ? "offline" : find(agents, h) ? "known" : "unknown" };
  }

  wake({ h, nonce }) {
    const agents = this.p.line()?.agents;
    if (!agents) return { agent: "offline" };
    const key = find(agents, h);
    if (!key) return { agent: "unknown" };
    if (key.until > this.p.now()) return { agent: "limit" };
    return { waiting: this.p.hold({ h, nonce }) };
  }

  // The key itself, from the worker that waits. It goes on to the Mac and isn't kept. If the Mac isn't there now, the
  // worker is asked again as soon as the Mac's next list arrives.
  pass(one, key) {
    if (typeof key !== "string" || !KEY.test(key)) return one.end("no");
    const line = this.p.line();
    if (!line?.agents) return;
    if (!find(line.agents, one.h)) return one.end("unknown");
    line.send(JSON.stringify({ t: "agent-wake", key, nonce: one.nonce }));
  }

  // Swaps the one-time code for the salt, which the worker needs to work out the key. Nothing in here waits for
  // anything, so two requests can't both get it. A wrong proof ends the code too, because then somebody else has it.
  // `back` may be missing, see `swap` in oauth.js.
  swap({ h, challenge, client, back }) {
    const line = this.p.line(), { code, ...rest } = line?.agents ?? {};
    if (!code || code.until <= this.p.now() || !sameText(code.h, h)) return { agent: "refused" };
    line.keep({ ...rest, used: code.h });
    if (![[code.challenge, challenge], [code.client, client], [code.back, back ?? code.back]].every(([a, b]) => sameText(a, b))) return { agent: "refused" };
    line.send(JSON.stringify({ t: "agent-added", code: code.h }));
    return { agent: "swapped", salt: code.salt };
  }

  // The Mac's list. It replaces the one before.
  list(m, line) {
    const agents = readList(m, this.p.now()), before = line.agents;
    if (!agents) return;
    // The Mac may have sent this before it heard that the code was used.
    if (before?.used) {
      agents.used = before.used;
      if (agents.code?.h === before.used) delete agents.code;
    }
    line.keep(agents);
    if (agents.code) line.send(JSON.stringify({ t: "agents-ok", code: agents.code.h }));
    if (!line.open) return;
    for (const one of this.p.waiting()) {
      if (!find(agents, one.h)) one.end("unknown");
      // The connection that got the wake may have died without anyone noticing. The Mac counts a repeat only once.
      else if (!before) one.say("again");
    }
  }

  // True if an agent waited for this answer.
  reply({ nonce, result }) {
    const one = RESULTS.includes(result) && this.p.waiting().find((w) => w.nonce === nonce);
    if (one) one.end(result);
    return !!one;
  }
}
