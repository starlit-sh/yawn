import test from "node:test";
import assert from "node:assert/strict";
import { macAccepts } from "./mac.js";
import { limitKey, macId, networkKey, parseRequest, proof, replyText, requestText } from "../src/protocol.js";
import { RelayCore } from "../src/core.js";
import { waitingRoom } from "../../tests/server-wake/waiting-room.mjs";

const K = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
let count = 0;
async function message(over = {}, now = 1_800_000_000_000) {
  const m = { v: 1, type: "wake", ts: Math.floor(now / 1000), nonce: (++count).toString(16).padStart(32, "0"), lane: "main", ...over };
  return { ...m, proof: over.proof || (await proof(K, requestText(m))) };
}
function relay({ connected = true, answer = true, testMode = true, wait = 30, gap = 1 } = {}) {
  const store = new Map();
  const r = { store, clock: 1_800_000_000_000, sent: [], alarms: [], puts: 0, is: { connected, answer }, lines: [] };
  r.core = new RelayCore({
    ...waitingRoom(wait, gap),
    get: async (k) => structuredClone(store.get(k)),
    put: async (k, v) => { r.puts++; store.set(k, structuredClone(v)); },
    clear: async () => store.clear(),
    connected: () => r.is.connected,
    lines: () => r.lines,
    setAlarm: async (ms) => void r.alarms.push(ms),
    now: () => r.clock,
    testMode,
    send(lane, text) {
      if (!r.is.connected) return false;
      const m = JSON.parse(text);
      r.sent.push({ lane, ...m });
      if (r.is.answer && m.t === "msg") queueMicrotask(() => r.core.fromMac(lane, JSON.stringify({ t: "reply", nonce: m.nonce, body: "{}", proof: "p" })));
      return true;
    },
  });
  r.post = async (over) => {
    const out = await r.core.send(JSON.stringify(await message(over, r.clock)));
    return out.waiting ?? out;
  };
  return r;
}

test("proof matches the vector in the protocol document", async () => {
  const m = { type: "wake", ts: 1800000000, nonce: "00112233445566778899aabbccddeeff", lane: "main" };
  assert.equal(await proof(K, requestText(m)), "f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d");
});
test("a wake reaches the Mac and its reply comes back", async () => {
  const r = relay();
  const out = await r.post();
  assert.equal(out.status, 200);
  assert.equal(out.body.reply.body, "{}");
  assert.equal(r.sent.length, 1);
});
test("only wake exists", async () => {
  const r = relay();
  for (const type of ["shell", "sleep", "presence", "status", "", null, "WAKE", "SLEEP"]) assert.equal((await r.post({ type })).body.error, "bad_request");
  assert.equal(r.sent.length, 0);
});
test("junk is refused and extra fields are dropped", async () => {
  for (const bad of ["", "{", "[]", "null", "x".repeat(2000), '{"v":1}']) assert.equal(parseRequest(bad), null);
  const m = await message();
  for (const wrong of [{ v: 2 }, { v: undefined }, { ts: 1.5 }, { ts: String(m.ts) }, { nonce: "0".repeat(31) }, { nonce: "G".repeat(32) }, { nonce: 7 }, { proof: "A".repeat(64) },
    { proof: "" }, { lane: "" }, { lane: "a\nb" }, { lane: "a".repeat(33) }, { extra: "x".repeat(1024) }]) assert.equal(parseRequest(JSON.stringify({ ...m, ...wrong })), null, JSON.stringify(wrong));
  assert.equal("extra" in parseRequest(JSON.stringify({ ...m, extra: "run me" })), false);
});
test("old, future and repeated messages never reach the Mac", async () => {
  const r = relay();
  const now = r.clock / 1000;
  assert.equal((await r.post({ ts: now - 61 })).body.error, "stale");
  assert.equal((await r.post({ ts: now + 61 })).body.error, "stale");
  const nonce = "f".repeat(32);
  assert.equal((await r.post({ nonce })).status, 200);
  assert.equal((await r.post({ nonce })).body.error, "replayed");
  assert.equal(r.sent.length, 1);
  // A message from an iPhone whose clock is a minute ahead stays valid for two minutes.
  const early = { nonce: "e".repeat(32), ts: now + 60 };
  assert.equal((await r.post(early)).status, 200);
  r.clock += 119_000;
  assert.equal((await r.post(early)).body.error, "replayed");
  assert.equal(r.sent.length, 2);
});
test("messages are limited to 6 a minute and 60 an hour", async () => {
  const r = relay();
  for (let i = 0; i < 6; i++) assert.equal((await r.post()).status, 200);
  assert.equal((await r.post()).body.error, "rate_limited");
  let ok = 6;
  for (let i = 0; i < 100; i++) { r.clock += 15_000; if ((await r.post()).status === 200) ok++; }
  assert.equal(ok, 60);
});
test("a missing or silent Mac gives a clear error", async () => {
  assert.equal((await relay({ connected: false }).post()).body.error, "mac_not_connected");
  assert.equal((await relay({ answer: false }).post()).body.error, "mac_timeout");
  const r = relay();
  r.core.p.send = () => false;      // it went away just now
  assert.equal((await r.post()).body.error, "mac_not_connected");
});
test("the Mac refuses bad keys, repeats and old messages", async () => {
  const now = 1_800_000_000_000;
  const seen = { newest: 0, seen: new Map() };
  const m = await message();
  assert.equal(await macAccepts({ ...m, proof: "0".repeat(64) }, K, seen, now, now), false);
  assert.equal(await macAccepts({ ...m, nonce: "0".repeat(32) }, K, seen, now, now), false);
  const other = { ...m, type: "sleep" };
  other.proof = await proof(K, requestText(other));
  assert.equal(await macAccepts(other, K, seen, now, now), false, "a good proof doesn't help an unknown type");
  assert.equal(await macAccepts(m, K, seen, now, now), true);
  assert.equal(await macAccepts(m, K, seen, now, now), false);
  const old = await message({}, now - 120_000);
  assert.equal(await macAccepts(old, K, seen, now, now), false);
  assert.equal(await macAccepts(await message(), K, seen, now + 3600_000, now), true, "clock wrong just after a wake");
  assert.equal(await macAccepts(await message({}, now + 90_000), K, seen, now + 90_000, now + 90_000), true);
  assert.equal(await macAccepts(m, K, seen, now + 86_400_000, now), false, "a lying relay sends an old wake again");
  assert.notEqual(replyText("a", "b"), requestText(m));
});
test("the pass maps to a private name and bad passes are refused", async () => {
  const id = await macId("Bearer " + K);
  assert.match(id, /^[0-9a-f]{64}$/);
  assert.ok(!id.includes(K));
  for (const bad of [null, "", K, "Bearer short", "Bearer " + "g".repeat(64)]) assert.equal(await macId(bad), null);
});
test("timed test wakes go out once, on time, and record the answer", async () => {
  const r = relay();
  const at = r.clock + 60_000;
  assert.equal((await r.core.plan(JSON.stringify([{ id: "r2", lane: "plain", at: at + 60_000 }, { id: "r1", lane: "plain", at }]))).status, 200);
  assert.deepEqual(r.alarms, [at]);
  r.clock = at;
  await r.core.alarm();
  assert.deepEqual(r.sent.map((s) => s.id), ["r1"]);
  assert.equal(r.alarms.at(-1), at + 60_000);
  r.clock += 1500;
  await r.core.fromMac("plain", JSON.stringify({ t: "ack", id: "r1" }));
  const { rounds } = (await r.core.results()).body;
  assert.equal(rounds[0].replied - rounds[0].forwarded, 1500);
  assert.equal(rounds[1].forwarded, undefined);
});
test("timed wakes are off unless test mode is on, and bad plans are refused", async () => {
  assert.equal((await relay({ testMode: false }).core.plan("[]")).status, 404);
  assert.equal((await relay({ testMode: false }).core.results()).status, 404);
  const r = relay();
  for (const bad of ["", "[]", "{}", '[{"id":"a","lane":"plain","at":1}]']) assert.equal((await r.core.plan(bad)).status, 400);
});
test("a timed wake with no connection is recorded as such", async () => {
  const r = relay({ connected: false });
  await r.core.plan(JSON.stringify([{ id: "r1", lane: "plain", at: r.clock }]));
  await r.core.alarm();
  assert.equal((await r.core.results()).body.rounds[0].notConnected, true);
});

test("an offline Mac uses up no wakes, and only leaves behind that the iPhone was told", async () => {
  const r = relay({ connected: false });
  for (let i = 0; i < 100; i++) {
    const { status, body } = await r.post({ lane: i < 50 ? "main" : "other" });
    assert.deepEqual([status, body], [503, { ok: false, error: "mac_not_connected", ...(i % 50 && { again: true }), t: { received: r.clock } }]);
  }
  assert.deepEqual([...r.store], [["missed", { lane: "other", told: r.clock, asked: r.clock }]]);
});

// What the iPhone's automation shows: it is quiet when `again` is there.
const MINUTE = 60_000, HOUR = 60 * MINUTE, DAY = 24 * HOUR;
async function opens(r, how, after = 0) {
  r.clock += after;
  Object.assign(r.is, { on: { connected: true, answer: true }, off: { connected: false }, silent: { connected: true, answer: false } }[how]);
  const { status, body } = await r.post();
  if (status !== 504) return body.ok ? "" : body.again ? "quiet" : "says so";
  return (await r.core.missed("main", "mac_timeout", {})).again ? "quiet" : "says so";       // the worker asks this once the wait is over
}
test("each time the Mac goes away the iPhone hears it once", async () => {
  const r = relay({ testMode: false });
  for (const [how, after, shows] of [["on", 0, ""], ["off", HOUR, "says so"], ["off", MINUTE, "quiet"], ["silent", MINUTE, "quiet"], ["off", 6 * DAY, "quiet"],
    ["on", HOUR, ""], ["on", HOUR, ""], ["silent", HOUR, "says so"], ["off", HOUR, "quiet"], ["silent", DAY, "quiet"], ["on", MINUTE, ""], ["off", MINUTE, "says so"]]) {
    assert.equal(await opens(r, how, after), shows, `${how} after ${after / MINUTE} minutes`);
  }
});
test("a Mac on bad Wi-Fi is no news every minute, but it is once it stays away", async () => {
  const r = relay({ testMode: false });
  const shown = [];
  for (let i = 0; i < 60; i++) shown.push(await opens(r, i % 2 ? "on" : "silent", MINUTE));
  assert.equal(shown.filter((x) => x === "says so").length, 6);
  for (let i = 0; i < 60; i++) shown.push(await opens(r, "off", MINUTE));
  assert.equal(shown.slice(60).filter((x) => x === "says so").length, 1);
});
test("connecting alone is no answer", async () => {
  const r = relay({ testMode: false });
  assert.equal(await opens(r, "off"), "says so");
  r.core.macConnected("main");
  await r.core.fromMac("main", JSON.stringify({ t: "reply", nonce: "0".repeat(32), body: "{}", proof: "p" }));
  assert.equal(await opens(r, "off", HOUR), "quiet");
});
// The user takes the Mac along: no network on the way, and at the desk nobody opens Claude on the iPhone.
test("a Mac that was back for a while and is away again is news, also if nobody pressed meanwhile", async () => {
  const r = relay({ testMode: false });
  assert.equal(await opens(r, "off"), "says so");
  for (let day = 0; day < 5; day++) {
    for (const minutes of [2, 9]) {                         // the Mac wakes in the bag and finds a network for a moment
      await r.core.left("main", { from: r.clock, to: r.clock + minutes * MINUTE });
      assert.equal(await opens(r, "off", minutes * MINUTE), "quiet");
    }
    const from = r.clock, to = from + 8 * HOUR;             // at the desk
    if (day % 2) await r.core.left("main", { from, to }); else r.lines = [{ from, to }];     // the server may not know yet that it's gone
    assert.equal(await opens(r, day % 2 ? "off" : "silent", 9 * HOUR), "says so");
    assert.equal(await opens(r, "off", MINUTE), "quiet");
    r.lines = [];
  }
});
test("an old or refused press doesn't count as told", async () => {
  const r = relay({ connected: false });
  assert.equal((await r.post({ ts: r.clock / 1000 - 61 })).body.error, "stale");
  assert.equal(r.store.size, 0);
  assert.equal(await opens(r, "off"), "says so");
});
test("a Mac that never comes back is said once, and forgotten a week after the iPhone last asked", async () => {
  const r = relay({ testMode: false });
  assert.equal(await opens(r, "off"), "says so");
  // Moves the clock on and runs the alarm whenever it is due.
  const pass = async (ms) => {
    for (const end = r.clock + ms; ;) {
      if (r.alarms.length && r.alarms.at(-1) <= end) { r.clock = Math.max(r.clock, r.alarms.at(-1)); r.alarms.length = 0; await r.core.alarm(); } else { r.clock = end; return; }
    }
  };
  for (let day = 0; day < 40; day++) { await pass(25 * HOUR); assert.equal(await opens(r, "off"), "quiet"); }
  assert.deepEqual([...r.store.keys()], ["missed"]);
  await pass(6 * DAY);
  assert.equal(r.store.size, 1);
  await pass(DAY);
  assert.equal(r.store.size, 0);
  assert.equal(r.alarms.length, 0);
});
test("a press for a made-up Mac is written once and looked at only after a week", async () => {
  const r = relay({ testMode: false, connected: false });
  for (let i = 0; i < 5; i++) await r.post();
  assert.deepEqual([r.puts, r.alarms], [1, [r.clock + 7 * DAY]]);
  r.clock = r.alarms.pop();
  await r.core.alarm();
  assert.deepEqual([r.puts, r.alarms, r.store.size], [1, [], 0]);
});
test("a wake is forgotten an hour later, also if the Mac went away since", async () => {
  const r = relay({ testMode: false });
  const wake = r.clock;
  await opens(r, "on");
  await opens(r, "off", 50 * MINUTE);
  assert.equal(r.alarms.at(-1), wake + HOUR);
  r.clock = r.alarms.at(-1);
  await r.core.alarm();
  assert.deepEqual([...r.store.keys()], ["missed"]);
  // The same for a wake that comes while only the "missed" note is stored.
  await opens(r, "on", HOUR);
  assert.equal(r.alarms.at(-1), r.clock + HOUR);
});
test("a press that works is saved once, whether or not the Mac was away before", async () => {
  const r = relay({ testMode: false });
  await opens(r, "off");
  await opens(r, "on", HOUR);
  const put = r.puts;
  for (let i = 0; i < 5; i++) await opens(r, "on", HOUR);
  assert.equal(r.puts - put, 5);
});
test("everything is deleted after an idle hour", async () => {
  const r = relay({ testMode: false });
  await r.post();
  assert.equal(r.store.size, 1);
  assert.equal(r.alarms.at(-1), r.clock + 3600_000);
  await r.core.alarm();
  assert.equal(r.store.size, 0);
});
test("turning test mode off stops wakes that were already planned", async () => {
  const r = relay({ testMode: false });
  r.store.set("rounds", [{ id: "r1", lane: "plain", at: r.clock }]);
  await r.core.alarm();
  assert.equal(r.sent.length, 0);
});
test("a flooding connection is cut off", async () => {
  const r = relay();
  let ok = 0;
  for (let i = 0; i < 30; i++) if (await r.core.fromMac("main", "junk")) ok++;
  assert.equal(ok, 20);
  r.clock += 61_000;
  assert.equal(await r.core.fromMac("main", "junk"), true);
});
test("one IPv6 home counts as one address", () => {
  assert.equal(limitKey("203.0.113.7"), "203.0.113.7");
  assert.equal(limitKey("2001:db8:1:2:aaaa::1"), limitKey("2001:0DB8:1:2::ffff"));
  assert.notEqual(limitKey("2001:db8:1:2::1"), limitKey("2001:db8:1:3::1"));
  assert.equal(limitKey("2001:db8::1"), "2001:db8:0:0");
  assert.equal(limitKey(null), "local");
  assert.equal(networkKey("2001:db8:1:2::1"), networkKey("2001:0DB8:1:ffff::1"));
  assert.notEqual(networkKey("2001:db8:1::1"), networkKey("2001:db8:2::1"));
  assert.deepEqual([networkKey("203.0.113.7"), networkKey(null)], [null, null]);
});

// A connection that is dead without the relay knowing: messages are sent and nothing comes back.
// Time only passes when a test says so, however slow this computer is.
function deadRelay(t) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  return Object.assign(relay({ answer: false, wait: 1000 }), { pass: (ms) => t.mock.timers.tick(ms) });
}
const reply = (m, body = "{}") => JSON.stringify({ t: "reply", nonce: m.nonce, body, proof: "p" });
// Sends a wake request, and returns once the Mac got it or the relay refused it.
async function press(r, over) {
  const count = r.sent.length, waiting = r.post(over);
  let refused = false;
  waiting.finally(() => { refused = true; });
  while (r.sent.length === count && !refused) await new Promise(setImmediate);
  return { waiting };
}

test("a Mac that reconnects gets the waiting request again, unchanged", async (t) => {
  const r = deadRelay(t);
  const { waiting } = await press(r);
  r.clock += 2000;
  r.core.macConnected("main");
  assert.equal(r.sent.length, 2);
  assert.deepEqual(r.sent[1], r.sent[0]);
  await r.core.fromMac("main", reply(r.sent[1]));
  const { status, body } = await waiting;
  assert.equal(status, 200);
  assert.equal(body.t.replied - body.t.forwarded, 2000);
});
test("two reconnects send it twice more, and only the first answer counts", async (t) => {
  const r = deadRelay(t);
  const { waiting } = await press(r);
  r.core.macConnected("main");
  r.core.macConnected("main");
  assert.equal(r.sent.length, 3);
  await r.core.fromMac("main", reply(r.sent[0], "first"));
  await r.core.fromMac("main", reply(r.sent[0], "second"));
  assert.equal((await waiting).body.reply.body, "first");
  r.core.macConnected("main");
  assert.equal(r.sent.length, 3, "nothing is sent once it was answered");
});
test("only requests on the same lane are sent again, and they use up no wakes", async (t) => {
  const r = deadRelay(t);
  // One after the other, as Cloudflare lets them in.
  const all = [await press(r), await press(r), await press(r, { lane: "other" })];
  r.core.macConnected("main");
  assert.deepEqual(r.sent.slice(3).map((m) => m.lane), ["main", "main"]);
  r.pass(1000);
  await Promise.all(all.map((one) => one.waiting));
  assert.equal(r.store.get("guard").times.length, 3);
});
test("a request whose wait just ended is not sent again", async (t) => {
  const r = deadRelay(t);
  const { waiting } = await press(r);
  const ended = waiting.then((out) => {
    r.core.macConnected("main");
    return out;
  });
  r.pass(1000);
  assert.equal((await ended).body.error, "mac_timeout");
  assert.equal(r.sent.length, 1);
  assert.equal(await r.core.fromMac("main", reply(r.sent[0])), true, "a late answer is harmless");
});
test("reconnecting does not make the iPhone wait longer", async (t) => {
  const r = deadRelay(t);
  const { waiting } = await press(r);
  let ended = false;
  waiting.then(() => { ended = true; });
  r.pass(999);
  r.core.macConnected("main");
  await new Promise(setImmediate);
  assert.equal(ended, false);
  r.pass(1);
  assert.equal((await waiting).body.error, "mac_timeout");
});
test("the waiting request is never stored", async (t) => {
  const r = deadRelay(t);
  const { waiting } = await press(r);
  r.core.macConnected("main");
  r.pass(1000);
  await waiting;
  assert.deepEqual([...r.store.keys()], ["guard"]);
  assert.ok(!JSON.stringify([...r.store]).includes(r.sent[0].proof));
});

// The Mac's connection has just ended, and a new one isn't there yet.
const back = (r) => { r.is.connected = true; return r.core.macConnected("main"); };
// `post` ends with the answer, so this only starts it.
const start = (r, over) => { const one = { answer: r.post(over) }; return new Promise((done) => setTimeout(done, 5, one)); };
test("a press in a gap goes out once the Mac is back, and only counts then", async () => {
  const r = relay({ connected: false, gap: 5000 });
  const one = await start(r);
  assert.deepEqual([r.sent.length, r.store.has("guard")], [0, false]);
  r.clock += 900;
  await back(r);
  const { status, body } = await one.answer;
  assert.deepEqual([status, body.t.forwarded - body.t.received], [200, 900]);
  assert.deepEqual([r.sent.length, r.store.get("guard").times.length], [1, 1]);
  await r.core.macConnected("main");
  assert.equal(r.sent.length, 1);
});
test("a press that waited in a gap is sent again like any other if the next connection dies too", async () => {
  const r = relay({ connected: false, answer: false, wait: 5000, gap: 5000 });
  const one = await start(r);
  await back(r);
  await r.core.macConnected("main");
  assert.deepEqual([r.sent.length, r.sent[1]], [2, r.sent[0]]);
  assert.equal(r.store.get("guard").times.length, 1);
  await r.core.fromMac("main", reply(r.sent[1]));
  assert.equal((await one.answer).status, 200);
});
test("repeats, old presses and too many get no further because of a gap", async () => {
  const r = relay({ gap: 5000 }), nonce = "d".repeat(32);
  assert.equal((await r.post({ nonce })).status, 200);
  r.is.connected = false;
  const now = r.clock / 1000, twice = "c".repeat(32);
  const all = [await start(r, { nonce }), await start(r, { ts: now - 58 }), await start(r, { nonce: twice }), await start(r, { nonce: twice })];
  const others = [];
  for (let i = 0; i < 6; i++) others.push(await start(r));
  const elsewhere = await start(r, { lane: "other" });
  r.clock += 3000;
  await back(r);
  const said = async (list) => (await Promise.all(list.map((one) => one.answer))).map(({ status, body }) => body.ok ? status : `${status} ${body.error}`);
  assert.deepEqual(await said(all), ["403 replayed", "403 stale", 200, "403 replayed"]);
  assert.deepEqual(await said(others), [200, 200, 200, 200, "429 rate_limited", "429 rate_limited"]);
  assert.equal(r.sent.length, 6);
  assert.ok(r.sent.every((m) => m.lane === "main"));
  await r.core.macConnected("other");
  assert.equal((await elsewhere.answer).status, 429, "the limit is for all lanes together");
});
test("once the iPhone heard that the Mac is away, that press is never sent", async () => {
  const r = relay({ connected: false, gap: 20 });
  assert.equal((await r.post()).body.error, "mac_not_connected");
  await back(r);
  assert.equal(r.sent.length, 0);
});
test("a press that a gap only delayed doesn't count as told", async () => {
  for (const answer of [true, false]) {
    const r = relay({ connected: false, answer, wait: 100, gap: 100 });
    const one = await start(r);
    await back(r);
    assert.equal((await one.answer).status, answer ? 200 : 504);
    r.clock += 60_000;
    r.is.connected = false;
    // The worker asks the first one once the wait for the Mac's answer is over.
    const { again } = answer ? (await r.post()).body : await r.core.missed("main", "mac_timeout", {});
    assert.equal(again, undefined, "this is the first time that the iPhone hears of trouble");
    assert.equal((await r.post()).body.again, true);
  }
});
