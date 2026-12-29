// Agents that wake the Mac: the rules of one Mac's object alone.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import v8 from "node:v8";
import { Agents, readList } from "../src/agents.js";
import { RelayCore } from "../src/core.js";
import { sameText, sha256hex } from "../src/protocol.js";

const v = JSON.parse(fs.readFileSync(new URL("agent-vectors.json", import.meta.url)));
const s = v.signIn, H = "ab".repeat(32), H2 = "cd".repeat(32), NONCE = "0".repeat(32);
const list = (keys, more = {}) => ({ t: "agents", v: 1, keys: keys.map((k) => typeof k === "string" ? { h: k, rest: 0 } : k), ...more });

// One Mac's object without Cloudflare. `m.up()` is a new connection of the Mac.
function object() {
  const m = { clock: 1_800_000_000_000, now: null, waiting: [] };
  m.agents = new Agents({
    now: () => m.clock, line: () => m.now, waiting: () => [...m.waiting],
    hold: (one) => {
      const w = { ...one, said: [], say: (text) => w.said.push(text), end: (text) => { w.said.push(text); m.waiting.splice(m.waiting.indexOf(w), 1); } };
      m.waiting.push(w);
      return w;
    },
  });
  m.up = () => {
    if (m.now) m.now.open = false;
    const line = { agents: undefined, sent: [], open: true, keep: (agents) => { line.agents = agents; }, send: (text) => line.sent.push(JSON.parse(text)) };
    return m.now = line;
  };
  m.ask = (question) => m.agents.answer(JSON.stringify({ v: 1, ...question }));
  m.wake = (h = H, nonce = NONCE) => m.ask({ ask: "wake", h, nonce });
  m.swap = (more) => m.ask({ ask: "code", h: s.codeHash, client: s.clientHash, back: s.returnHash, challenge: s.challenge, ...more });
  return m;
}

test("the fixed numbers fit together", async () => {
  assert.equal(await sha256hex("yawn-id\n" + v.pass), v.id);
  assert.equal(await sha256hex("yawn-agent\n" + s.key), s.keyHash);
  assert.equal(await sha256hex("yawn-agent\n" + v.wrong.otherKey), v.wrong.otherKeyHash);
});
test("a list with anything wrong in it is ignored as a whole", () => {
  const good = { ...s.list, keys: [{ h: H, rest: 0 }, { h: H2, rest: 86_400 }] };
  assert.deepEqual(readList({ ...good, extra: "sleep", minutes: 600 }, 5000), {
    keys: [{ h: H, until: 5000 }, { h: H2, until: 86_405_000 }],
    code: { h: s.codeHash, salt: s.salt, challenge: s.challenge, client: s.clientHash, back: s.returnHash, until: 125_000 },
  });
  assert.deepEqual(readList(list([]), 0), { keys: [] });
  const bad = [null, 7, [], {}, { ...good, v: 2 }, { ...good, v: "1" }, { ...good, v: undefined }, { ...good, keys: undefined }, { ...good, keys: {} }, list(Array(9).fill(H)), list([null]), list([[H, 0]])];
  for (const key of [{ h: H }, { rest: 0 }, { h: H.toUpperCase(), rest: 0 }, { h: H + "0", rest: 0 }, { h: [H], rest: 0 }, ...[-1, 0.5, 86_401, "0", null, true].map((rest) => ({ h: H, rest }))]) bad.push(list([H2, key]));
  for (const code of [null, "x", [], { ...s.list.code, left: 0 }, { ...s.list.code, left: 121 }, { ...s.list.code, left: 1.5 }, { ...s.list.code, challenge: s.challenge + "=" }, { ...s.list.code, challenge: 7 }]) bad.push({ ...good, code });
  for (const name of Object.keys(s.list.code)) bad.push({ ...good, code: { ...s.list.code, [name]: undefined } }, { ...good, code: { ...s.list.code, [name]: "x" } });
  for (const m of bad) assert.equal(readList(m, 0), null, JSON.stringify(m));
  const m = object(), line = m.up();
  m.agents.list(list([H]), line);
  for (const wrong of bad.slice(3)) m.agents.list(wrong, line);
  assert.ok(m.wake().waiting, "the last good list still counts");
  assert.deepEqual(line.sent, []);
});
test("the longest list fits into one message and beside the connection", () => {
  const m = list(Array(8).fill({ h: H, rest: 86_400 }), { code: s.list.code });
  assert.ok(JSON.stringify(m).length <= 2048);
  const kept = { from: Date.now(), count: 60, agents: { ...readList(m, Date.now()), used: H } };
  assert.ok(v8.serialize(kept).length < 2048, `${v8.serialize(kept).length} of 16,384 bytes`);
});
test("a key is compared whole and with every entry", () => {
  assert.equal(sameText(H, H), true);
  for (const other of [H2, H.slice(1), H + "a", "bb" + H.slice(2), H.slice(0, -1) + "a", "", null, undefined, [H]]) assert.equal(sameText(H, other), false);
  assert.equal(sameText(undefined, undefined), false);
  for (let at = 0; at < 8; at++) {
    const m = object(), all = Array.from({ length: 8 }, (_, i) => String(i).repeat(64));
    m.agents.list(list(all), m.up());
    assert.ok(m.wake(all[at]).waiting);
    assert.deepEqual(m.wake(H), { agent: "unknown" });
  }
  const twice = object();
  twice.agents.list(list([{ h: H, rest: 60 }, { h: H, rest: 0 }]), twice.up());
  assert.deepEqual(twice.wake(), { agent: "limit" });
});
test("no list is never the same as not being on it", () => {
  const m = object(), said = () => [m.wake().agent, m.ask({ ask: "key", h: H }).agent];
  assert.deepEqual(said(), ["offline", "offline"]);
  const line = m.up();
  assert.deepEqual(said(), ["offline", "offline"]);
  m.agents.list(list([]), line);
  assert.deepEqual(said(), ["unknown", "unknown"]);
  m.agents.list(list([H]), line);
  assert.equal(m.ask({ ask: "key", h: H }).agent, "known");
  m.up();
  assert.deepEqual(said(), ["offline", "offline"]);
});
test("an agent that has to rest is refused until its time is over", () => {
  const m = object();
  m.agents.list(list([{ h: H, rest: 100 }, H2]), m.up());
  m.clock += 99_999;
  assert.deepEqual(m.wake(), { agent: "limit" });
  assert.equal(m.ask({ ask: "key", h: H }).agent, "known", "it stays signed in");
  assert.ok(m.wake(H2).waiting);
  m.clock += 1;
  assert.ok(m.wake().waiting);
});
test("questions that this object doesn't know get no answer that could wake", () => {
  const m = object();
  m.agents.list(list([H]), m.up());
  const good = { v: 1, ask: "wake", h: H, nonce: NONCE };
  for (const x of [null, "", "{", "null", "[]", ...[{ v: 2 }, { ask: "sleep" }, { ask: undefined }, { h: "x" }, { h: [H] }, { nonce: "x" }, { nonce: undefined }, { nonce: [NONCE] }].map((more) => JSON.stringify({ ...good, ...more }))]) assert.deepEqual(m.agents.answer(x), {}, x);
  assert.deepEqual(m.waiting, []);
});
test("only a key goes on to the Mac, and only to a connection whose list has it", () => {
  const m = object(), first = m.up(), pass = (one, text = s.key) => m.agents.pass(one, text);
  m.agents.list(list([H]), first);
  for (const text of ["", "again", s.refresh, s.code, `${s.key}\n`, `{"t":"sleep"}`, new ArrayBuffer(8), null]) {
    const { waiting } = m.wake();
    pass(waiting, text);
    assert.deepEqual([first.sent, waiting.said], [[], ["no"]]);
  }
  const { waiting } = m.wake();
  pass(waiting);
  assert.deepEqual(first.sent, [{ t: "agent-wake", key: s.key, nonce: NONCE }]);
  const second = m.up();
  pass(waiting);
  assert.deepEqual(second.sent, [], "it has sent no list yet, so it may be an old Yawn");
  m.agents.list(list([{ h: H, rest: 500 }]), second);
  assert.deepEqual(waiting.said, ["again"], "a rest is for the next wake, not for this one");
  m.agents.list(list([H]), second);
  assert.deepEqual(waiting.said, ["again"], "only the first list of a connection");
  m.agents.list(list([H2]), second);
  assert.deepEqual(waiting.said, ["again", "unknown"], "removed while it waited");
  const late = m.wake(H2).waiting;
  second.agents = { keys: [] };
  pass(late);
  assert.deepEqual([second.sent, late.said], [[], ["unknown"]]);
});
test("a list that comes late on a replaced connection changes nothing", () => {
  const m = object(), old = m.up();
  m.agents.list(list([H]), old);
  const { waiting } = m.wake(), fresh = m.up();
  m.agents.list(list([]), old);
  assert.deepEqual(waiting.said, [], "the new connection decides");
  m.agents.list(list([]), fresh);
  assert.deepEqual(waiting.said, ["unknown"]);
  m.agents.list(list([H]), old);
  assert.deepEqual(m.wake(), { agent: "unknown" });
});
test("the Mac's answer is one of four words, for a wake that waits", () => {
  const m = object();
  m.agents.list(list([H]), m.up());
  const { waiting } = m.wake();
  for (const answer of [{}, { nonce: NONCE }, { nonce: NONCE, result: "sleep" }, { nonce: NONCE, result: ["awake"] }, { nonce: NONCE, result: "The Mac is awake." }, { nonce: "1".repeat(32), result: "awake" }]) assert.equal(m.agents.reply(answer), false);
  assert.deepEqual(waiting.said, []);
  assert.equal(m.agents.reply({ nonce: NONCE, result: "awake", battery: 5 }), true);
  assert.deepEqual(waiting.said, ["awake"]);
  assert.equal(m.agents.reply({ nonce: NONCE, result: "no" }), false);
});
test("a code works once, for two minutes, and only with all three proofs", () => {
  const fresh = () => { const m = object(), line = m.up(); m.agents.list(s.list, line); assert.deepEqual(line.sent, [s.saved]); return [m, line]; };
  const [m, line] = fresh();
  assert.deepEqual(m.swap(), { agent: "swapped", salt: s.salt });
  assert.deepEqual(line.sent, [s.saved, s.added]);
  assert.deepEqual(m.swap(), { agent: "refused" });
  m.agents.list(s.list, line);       // sent before the Mac heard that it was used
  assert.deepEqual([m.swap(), line.sent.length], [{ agent: "refused" }, 2]);
  assert.ok(m.wake(s.keyHash).waiting, "the key itself counts from now on");

  for (const wrong of [{ challenge: "a".repeat(43) }, { client: H }, { back: H }]) {
    const [m, line] = fresh();
    assert.deepEqual(m.swap(wrong), { agent: "refused" });
    assert.deepEqual(m.swap(), { agent: "refused" }, "a wrong proof ends it");
    m.agents.list(s.list, line);
    assert.deepEqual(m.swap(), { agent: "refused" }, "also if the Mac sends it again");
    assert.deepEqual(line.sent, [s.saved]);
  }
  const [other] = fresh();
  assert.deepEqual(other.swap({ h: H }), { agent: "refused" });
  assert.equal(other.swap().agent, "swapped", "a stranger's code doesn't end this one");
  const [late] = fresh();
  late.clock += 120_000;
  assert.deepEqual(late.swap(), { agent: "refused" });
  const [replaced, there] = fresh();
  replaced.agents.list(list([H]), there);
  assert.deepEqual(replaced.swap(), { agent: "refused" }, "a list without the code takes it back");
  const [gone] = fresh();
  gone.up();
  assert.deepEqual(gone.swap(), { agent: "refused" });
});
// The server lets 20 wakes a minute through for one Mac, and that is also how many messages a Mac may send.
test("an impatient agent doesn't get the Mac cut off", async () => {
  const agents = { list() {}, reply: (m) => m.nonce === NONCE };
  const core = new RelayCore({ agents, now: () => 1, testMode: false, waiting: () => [] });
  const say = (nonce) => core.fromMac("main", JSON.stringify({ t: "agent-reply", nonce, result: "awake" }), {});
  for (let i = 0; i < 100; i++) assert.equal(await say(NONCE), "answer");
  for (let i = 0; i < 20; i++) assert.equal(await say("made up"), true);
  assert.equal(await say("made up"), false, "answers that nobody waits for do count");
});
test("the core passes on only two messages, only from the lane `main`, and works without this part", async () => {
  const got = [], agents = { list: (m) => got.push(m.t), reply: (m) => { got.push(m.t); return m.result === "awake"; } };
  const core = (agents) => new RelayCore({ agents, now: () => 1, testMode: false, waiting: () => [], get: async () => undefined, put: async () => assert.fail("saved something") });
  const c = core(agents), say = (m, lane = "main") => c.fromMac(lane, typeof m === "string" ? m : JSON.stringify(m), {});
  assert.equal(await say(s.list), true);
  assert.equal(await say({ t: "agent-reply", result: "awake" }), "answer");
  assert.equal(await say({ t: "agent-reply", result: "no" }), true);
  assert.deepEqual(got.splice(0), ["agents", "agent-reply", "agent-reply"]);
  for (const m of [{ t: "agent-wake" }, { t: "agent" }, { t: ["agents"] }, { type: "agents" }, [s.list], "agents", "x".repeat(2049), { ...s.list, x: "x".repeat(2048) }]) assert.equal(await say(m), true);
  await say(s.list, "other");
  await say({ t: "agent-reply", result: "awake" }, "other");
  assert.deepEqual(got, []);
  for (const m of [s.list, v.wake.fromMac]) assert.equal(await core(undefined).fromMac("main", JSON.stringify(m)), true);
});
