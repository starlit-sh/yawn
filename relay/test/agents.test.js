// Agents that wake the Mac: first the rules of one Mac's object alone, then the real worker in Cloudflare's own runtime.
import test, { after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import net from "node:net";
import v8 from "node:v8";
import { fileURLToPath } from "node:url";
import { connect, frame, readFrames } from "../ws.mjs";
import { Agents, readList } from "../src/agents.js";
import { RelayCore } from "../src/core.js";
import { AGENT_WAIT, REPLY_WAIT, sameText, sha256hex } from "../src/protocol.js";
import { startLocal } from "../../tests/server-wake/local-server.mjs";

if (!fs.existsSync(new URL("../node_modules/wrangler", import.meta.url))) {
  console.error("These tests need Cloudflare's server. Run `npm ci` in relay/ first.");
  process.exit(1);
}
const { Miniflare, convertV4MiniflareOptions } = await import("miniflare");
const { unstable_readConfig: readConfig } = await import("wrangler");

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
  const [newer] = fresh();
  assert.equal(newer.swap({ back: undefined }).agent, "swapped", "OAuth 2.1 leaves the return address out");
  for (const wrong of [{ challenge: "a".repeat(43) }, { client: H }]) assert.deepEqual(fresh()[0].swap({ back: undefined, ...wrong }), { agent: "refused" });
  assert.deepEqual(fresh()[0].swap({ back: "x" }), {});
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
  for (let i = 0; i < 100; i++) assert.equal(await say("made up"), true);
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
test("no new file writes a log, opens an address or touches the storage", () => {
  for (const name of ["agents.js", "oauth.js", "mcp.js"]) {
    const code = fs.readFileSync(new URL(`../src/${name}`, import.meta.url), "utf8").replace(/^\s*\/\/.*$/gm, "");
    assert.doesNotMatch(code, /console|fetch\(|storage|\.put\(|setAlarm|connect\(/, name);
  }
  assert.doesNotMatch(fs.readFileSync(new URL("../src/worker.js", import.meta.url), "utf8"), /console/);
});

// The Mac's own tests use this one, see tests/YawnLinkTests/LocalRelay.swift.
test("the local server for the Mac's tests does the same", async () => {
  const server = await startLocal(), ours = (text) => text.replaceAll(encodeURIComponent(v.server), encodeURIComponent(server.url)), got = [];
  const post = async (path, body, headers) => { const a = await fetch(server.url + path, { method: "POST", headers, body }); return { status: a.status, body: await a.json() }; };
  const call = (authorization) => post("/mcp", JSON.stringify(v.wake.call), { Authorization: authorization, "Content-Type": "application/json" }), token = (body) => post("/token", new URLSearchParams(ours(body)));
  let link;
  try {
    assert.equal((await (await fetch(server.url + "/.well-known/oauth-authorization-server")).json()).issuer, server.url);
    assert.ok((await (await fetch(server.url + ours(s.authorize.slice(v.server.length)))).text()).includes(ours(s.link).replaceAll("&", "&#38;")));
    await new Promise((done) => {
      link = connect(server.url.replace("http", "ws") + "/mac?lane=main", { headers: { Authorization: `Bearer ${v.pass}` }, onOpen: done, onText: (text) => {
        const m = JSON.parse(text);
        got.push(m.t);
        if (m.t === "agent-wake") link.send(JSON.stringify({ ...v.wake.fromMac, nonce: m.nonce }));
      } });
    });
    link.send(JSON.stringify(s.list));
    for (let i = 0; i < 200 && !got.length; i++) await new Promise((done) => setTimeout(done, 10));
    assert.deepEqual(await token(s.tokenBody), { status: 200, body: s.token });
    assert.equal((await token(s.tokenBody)).status, 400);
    assert.deepEqual(await call(v.wake.authorization), { status: 200, body: v.wake.answer });
    assert.equal((await call(`Bearer ${v.wrong.otherKey}`)).status, 401);
    assert.deepEqual(got, ["agents-ok", "agent-added", "agent-wake"]);
  } finally { link?.close(); server.stop(); }
});

// From here on the real worker.
const src = fileURLToPath(new URL("../src/", import.meta.url)), running = [];
// What the object keeps: with its connections, and in its storage.
const LOOK = `import worker, { MacObject as Real } from "./worker.js"; export default worker;
  export class MacObject extends Real { async fetch(r) {
    if (!r.headers.has("Look")) return super.fetch(r);
    const all = this.ctx.getWebSockets();
    return Response.json({ lines: all.map((s) => [this.ctx.getTags(s)[0], s.deserializeAttachment()]), stored: [...await this.ctx.storage.list()] });
  } }`;
async function start({ own = false, spy = LOOK, wait = "45_000", without = [] } = {}) {
  const { ratelimits, vars } = readConfig({ config: fileURLToPath(new URL(own ? "../wrangler.jsonc" : "../../scripts/wake-server.jsonc", import.meta.url)) }, { hideWarnings: true });
  const module = (name, contents) => ({ type: "ESModule", path: src + name, contents });
  const mf = new Miniflare(convertV4MiniflareOptions({
    name: "relay", host: "127.0.0.1", cf: false, compatibilityDate: "2026-12-01", modulesRoot: src,
    modules: [module("spy.js", spy), ...fs.readdirSync(src).map((name) => module(name, fs.readFileSync(src + name, "utf8").replace("AGENT_WAIT = 45_000", `AGENT_WAIT = ${wait}`)))],
    durableObjects: { MAC: { className: "MacObject", useSQLite: true } },
    ratelimits: Object.fromEntries(ratelimits.filter((l) => !without.includes(l.name)).map(({ name, ...rest }) => [name, rest])),
    bindings: vars,
  }));
  running.push(mf);
  return { mf, url: await mf.ready };
}
let usual;
before(async () => { usual = await start(); });
after(() => Promise.all(running.map((mf) => mf.dispose())));

const until = async (check) => {
  for (const end = Date.now() + 3000; !check();) {
    assert.ok(Date.now() < end, "nothing happened for 3 s");
    await new Promise((done) => setTimeout(done, 5));
  }
};
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
let count = 0;
// A Mac with one agent. Each call makes another one, unless it gets a pass.
async function pair({ mf, url } = usual, pass = (++count).toString(16).padStart(64, "0")) {
  const id = await sha256hex("yawn-id\n" + pass), key = `yawn1.${id}.${await sha256hex("agent" + pass)}`, h = await sha256hex("yawn-agent\n" + key), authorization = `Bearer ${pass}`;
  const p = { id, key, h };
  p.ask = (path, init) => mf.dispatchFetch(new URL(path, v.server), init);
  p.call = async (message = v.wake.call, { key = p.key, headers = {} } = {}) => {
    const answer = await p.ask("/mcp", { method: "POST", headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json", ...headers }, body: JSON.stringify(message) });
    return { status: answer.status, body: await answer.json() };
  };
  p.wake = async (key) => { const { status, body } = await p.call(undefined, { key }); return status === 200 ? body.result.content[0].text : status; };
  p.token = async (form) => { const a = await p.ask("/token", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: String(form) }); return { status: a.status, body: await a.json() }; };
  p.press = async () => {
    const m = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: (++count).toString(16).padStart(32, "0"), lane: "main", proof: "b".repeat(64) };
    return (await p.ask("/send", { method: "POST", headers: { authorization }, body: JSON.stringify(m) })).json();
  };
  p.object = async () => { const { MAC } = await mf.getBindings(); return MAC.get(MAC.idFromName(`:${id}`)); };
  p.look = async () => (await (await p.object()).fetch("http://object/", { headers: { Look: "1" } })).json();
  p.hibernate = () => mf.unsafeEvictDurableObject("relay", "MacObject", { name: `:${id}`, webSockets: "hibernate" });
  // `answers` is what the Mac says to each wake of an agent. Without it, it stays silent.
  p.connect = (answers, lane = "main") => new Promise((done) => {
    const socket = net.connect(url.port, "127.0.0.1"), c = { got: [], ended: false, say: (m) => socket.write(frame(1, typeof m === "string" ? m : JSON.stringify(m), true)) };
    let buffer = Buffer.alloc(0), open = false;
    socket.on("error", () => {});
    socket.on("close", () => { c.ended = true; });
    socket.on("data", (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      if (!open) {
        const end = buffer.indexOf("\r\n\r\n");
        if (end < 0) return;
        open = true;
        buffer = buffer.subarray(end + 4);
        done(c);
      }
      buffer = readFrames(buffer, (op, data) => {
        if (op !== 1) return;
        const m = JSON.parse(data);
        c.got.push(m);
        if (m.t === "agent-wake" && answers) c.say({ t: "agent-reply", nonce: m.nonce, result: answers });
        if (m.t === "msg") c.say({ t: "reply", nonce: m.nonce, body: "{}", proof: "p" });
      });
    });
    socket.write([`GET /mac?lane=${lane} HTTP/1.1`, "Host: relay", "Connection: Upgrade", "Upgrade: websocket", "Sec-WebSocket-Version: 13",
      "Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==", "Authorization: " + authorization, "", ""].join("\r\n"));
  });
  // The object handles a message before the next request only if it has arrived, so look until it has.
  p.sends = async (line, m) => {
    line.say(m);
    for (let i = 0; i < 300; i++) {
      if ((await p.look()).lines.some(([, kept]) => JSON.stringify(kept?.agents?.keys?.map((k) => k.h)) === JSON.stringify(m.keys.map((k) => k.h)))) return line;
      await pause(5);
    }
    assert.fail("the list didn't arrive");
  };
  p.up = async (answers) => p.sends(await p.connect(answers), list([p.h]));
  return p;
}
// The way ChatGPT goes, by its guide: each step only uses what the step before said.
async function asChatGPT(p, back, client) {
  const post = (path, body, headers = {}) => p.ask(path, { method: "POST", headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream", ...headers }, body: JSON.stringify(body) });
  const hello = { jsonrpc: "2.0", id: 0, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "openai-mcp", version: "1.0.0" } } };
  const connector = `${v.server}/mcp/${"0123456789abcdef".repeat(2)}`, first = await post(connector, hello);
  assert.equal(first.status, 401);
  const about = await (await p.ask(/resource_metadata="([^"]+)"/.exec(first.headers.get("WWW-Authenticate"))[1])).json();
  assert.equal(about.resource, connector);
  const [issuer] = about.authorization_servers, all = await (await p.ask(`${issuer}/.well-known/oauth-authorization-server`)).json();
  assert.deepEqual([all.issuer, all.authorization_response_iss_parameter_supported, all.code_challenge_methods_supported, all.client_id_metadata_document_supported], [issuer, true, ["S256"], true]);
  assert.ok(all.token_endpoint_auth_methods_supported.includes("none") && all.scopes_supported.includes("offline_access") && all.grant_types_supported.includes("refresh_token"));
  if (!client) {
    const made = await post(all.registration_endpoint, { client_name: "ChatGPT", redirect_uris: [back], grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], token_endpoint_auth_method: "none" }), body = await made.json();
    assert.deepEqual([made.status, body.redirect_uris], [201, [back]]);
    client = body.client_id;
  }
  const query = new URLSearchParams({ response_type: "code", client_id: client, redirect_uri: back, scope: "wake offline_access", state: s.state, code_challenge: s.challenge, code_challenge_method: "S256", resource: about.resource });
  const page = await p.ask(`${all.authorization_endpoint}?${query}`), link = /<a href="([^"]*)">Open Yawn/.exec(await page.text())?.[1].replaceAll("&#38;", "&");
  assert.equal(page.status, 200);
  const asked = Object.fromEntries(new URL(link).searchParams);
  assert.deepEqual([asked.return, asked.client, asked.state, asked.challenge, asked.ticket], [back, client, s.state, s.challenge, connector.slice(-32)]);
  // What Yawn does after "Allow", with what the link says and nothing else.
  const code = `yawn1c.${p.id}.${s.codeRandom}`, h = await sha256hex("yawn-agent-code\n" + code);
  const allow = { h, salt: s.salt, challenge: asked.challenge, client: await sha256hex("yawn-agent-client\n" + asked.client), return: await sha256hex("yawn-agent-return\n" + asked.return), left: 120 };
  const key = `yawn1.${p.id}.${await sha256hex(`yawn-agent-key\n${code}\n${s.salt}`)}`;
  const swap = async (more = {}) => { const { status, body } = await p.token(new URLSearchParams({ grant_type: "authorization_code", code, client_id: client, redirect_uri: back, code_verifier: s.verifier, resource: about.resource, ...more })); return [status, body]; };
  const use = async (access) => {
    const said = async (body, version) => { const a = await post(connector, body, { Authorization: `Bearer ${access}`, ...(version && { "MCP-Protocol-Version": version }) }); return [a.status, a.status === 202 ? "" : (await a.json()).result]; };
    assert.equal((await said(hello))[1].protocolVersion, "2025-11-25");
    assert.equal((await said({ jsonrpc: "2.0", method: "notifications/initialized" }, "2025-11-25"))[0], 202);
    assert.deepEqual((await said({ jsonrpc: "2.0", id: 1, method: "tools/list" }, "2025-11-25"))[1].tools.map((t) => [t.name, t.annotations.readOnlyHint, t.annotations.destructiveHint, t.annotations.openWorldHint]), [["wake_mac", false, false, false]]);
    return (await said({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "wake_mac", arguments: {} } }, "2025-11-25"))[1].content[0].text;
  };
  const renew = (refresh_token) => p.token(new URLSearchParams({ grant_type: "refresh_token", refresh_token, client_id: client, resource: about.resource }));
  return { allow, key, swap, use, renew };
}
const NO = "The Mac couldn't be woken.", MANY = "Too many wakes. Try again later.", AWAKE = "The Mac is awake.", LATE = "The Mac hasn't answered yet. Wait a minute, then try again.";

test("one whole sign-in, a renewal, a wake and a wrong key, with the fixed numbers", async () => {
  const p = await pair(usual, v.pass);
  assert.equal(p.id, v.id);
  const page = await (await p.ask(s.authorize.slice(v.server.length))).text();
  assert.ok(page.includes(`<a href="${s.link.replaceAll("&", "&#38;")}">Open Yawn</a>`));
  assert.equal(await p.wake(v.wrong.otherKey), NO, "no Mac, so nobody knows whether the key is wrong");
  assert.deepEqual(await p.token(s.refreshBody), { status: 200, body: s.token });

  const line = await p.connect();
  assert.equal(await p.wake(v.wrong.otherKey), NO, "a Mac without a list");
  assert.deepEqual(await p.token(s.tokenBody), { status: 400, body: { error: "invalid_grant" } });
  line.say(s.list);
  await until(() => line.got.length === 1);
  assert.deepEqual(line.got[0], s.saved);
  assert.deepEqual(await p.token(s.tokenBody), { status: 200, body: s.token });
  await until(() => line.got.length === 2);
  assert.deepEqual(line.got[1], s.added);
  assert.deepEqual(await p.token(s.tokenBody), { status: 400, body: { error: "invalid_grant" } });
  assert.deepEqual(await p.token(s.refreshBody), { status: 200, body: s.token });
  assert.deepEqual(await p.token(s.refreshBody.replace(s.refresh, v.wrong.otherKey.replace("yawn1.", "yawn1r."))), { status: 400, body: { error: "invalid_grant" } });

  const answer = p.call(v.wake.call, { key: s.key });
  await until(() => line.got.length === 3);
  const { nonce, ...wake } = line.got[2];
  assert.match(nonce, /^[0-9a-f]{32}$/);
  assert.deepEqual({ ...wake, nonce: v.wake.toMac.nonce }, v.wake.toMac);
  line.say({ ...v.wake.fromMac, nonce });
  assert.deepEqual(await answer, { status: 200, body: v.wake.answer });
  assert.equal(await p.wake(v.wrong.otherKey), 401);
  assert.equal(line.got.length, 3);
});
test("ChatGPT signs in, wakes the Mac and renews, with each address and each way to name itself", async () => {
  const fixed = "https://chatgpt.com/connector_platform_oauth_redirect", own = "https://chatgpt.com/connector/oauth/KN_DKHFAYhYX", { mf, url } = await start();
  for (const [back, client] of [[fixed, "https://chatgpt.com/oauth/client.json"], [fixed], [own, "https://chatgpt.com/oauth/KN_DKHFAYhYX/client.json"], [own]]) {
    const p = await pair({ mf, url }), g = await asChatGPT(p, back, client), line = await p.connect("awake"), sent = list([await sha256hex("yawn-agent\n" + g.key)], { code: g.allow });
    await p.sends(line, sent);
    const [status, body] = await g.swap();
    assert.deepEqual([status, body.access_token, body.token_type], [200, g.key, "Bearer"], back);
    assert.equal(await g.use(body.access_token), AWAKE);
    const renewed = await g.renew(body.refresh_token);
    assert.equal(renewed.status, 200);
    assert.equal(await g.use(renewed.body.access_token), AWAKE);
    assert.deepEqual(line.got.map((m) => m.t), ["agents-ok", "agent-added", "agent-wake", "agent-wake"]);
    assert.equal((await g.swap())[0], 400, "a code works once");
  }
});
test("a code for one of ChatGPT's connectors gives another one no key", async () => {
  const fixed = "https://chatgpt.com/connector_platform_oauth_redirect", own = "https://chatgpt.com/connector/oauth/KN_DKHFAYhYX";
  for (const [back, other] of [[own, own + "a"], [own, own.toLowerCase()], [own, fixed], [fixed, own]]) {
    const p = await pair(), g = await asChatGPT(p, back), line = await p.sends(await p.connect(), list([p.h], { code: g.allow }));
    assert.deepEqual(await g.swap({ redirect_uri: other }), [400, { error: "invalid_grant" }], other);
    assert.deepEqual(await g.swap(), [400, { error: "invalid_grant" }], "somebody else has the code, so it is over");
    assert.deepEqual(line.got.map((m) => m.t), ["agents-ok"]);
  }
});
test("whatever an agent sends, the Mac gets one kind of message with a key and a number", async () => {
  const p = await pair(), line = await p.up("awake");
  const more = { arguments: { minutes: 600, command: "rm" }, _meta: { conversation: "secret" } };
  assert.equal((await p.call({ ...v.wake.call, type: "sleep", url: "x", params: { ...more, name: "wake_mac" } }, { headers: { "Yawn-Agent": "x", "Yawn-Press": "x" } })).status, 200);
  for (const method of ["tools/list", "ping", "initialize", "wake_mac", "sleep"]) await p.call({ jsonrpc: "2.0", id: 1, method, params: { name: "wake_mac" } });
  await p.call({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { ...more, name: "sleep_mac" } });
  assert.deepEqual(line.got.map((m) => [Object.keys(m), m.t, m.key]), [[["t", "key", "nonce"], "agent-wake", p.key]]);
});
test("each answer of the Mac, a silent Mac, and one that has to rest", async () => {
  for (const [says, hears] of [["awake", AWAKE], ["no", NO], ["limit", MANY], ["unknown", 401]]) {
    const p = await pair();
    await p.up(says);
    assert.equal(await p.wake(), hears, says);
  }
  const p = await pair(await start({ wait: "300" })), line = await p.up();
  assert.equal(await p.wake(), LATE);
  line.say({ t: "agent-reply", nonce: line.got[0].nonce, result: "awake" });       // too late, and harmless
  line.say(list([{ h: p.h, rest: 2 }]));
  await until(() => line.got.length === 1);
  await pause(50);
  assert.equal(await p.wake(), MANY);
  assert.equal(line.got.length, 1, "it didn't reach the Mac");
  await pause(2000);
  assert.equal(await p.wake(), LATE);
  assert.equal(line.got.length, 2);
});
test("a slow Mac gets more time from an agent than from the iPhone, but less than the platforms' 60 s", () => {
  assert.ok(AGENT_WAIT > REPLY_WAIT && AGENT_WAIT <= 50_000);
});
test("a wake that waits comes again on a new connection, but only after its list", async () => {
  const p = await pair(), old = await p.up(), answer = p.wake();
  await until(() => old.got.length === 1);
  const fresh = await p.connect("awake");
  await pause(100);
  assert.deepEqual(fresh.got, [], "without a list it may be an old Yawn");
  fresh.say(list([{ h: p.h, rest: 500 }]));
  assert.equal(await answer, AWAKE);
  assert.deepEqual(fresh.got, old.got);
});
test("an answer that comes late on the old connection still counts", async () => {
  const p = await pair(), old = await p.up(), answer = p.wake();
  await until(() => old.got.length === 1);
  await p.up();
  old.say({ t: "agent-reply", nonce: old.got[0].nonce, result: "awake" });
  assert.equal(await answer, AWAKE);
});
test("a late list on the old connection doesn't end a wake that waits for the new one", async () => {
  const p = await pair(), old = await p.up(), answer = p.wake();
  await until(() => old.got.length === 1);
  const fresh = await p.connect("awake");
  old.say(list([]));
  await pause(100);
  fresh.say(list([p.h]));
  assert.equal(await answer, AWAKE);
});
test("an agent that was removed while it waited hears that its key is gone", async () => {
  const p = await pair(), line = await p.up(), answer = p.wake();
  await until(() => line.got.length === 1);
  line.say(list([]));
  assert.equal(await answer, 401);
  assert.equal(await p.wake(), 401);
});
test("the object can sleep at any time, and keeps neither key nor code", async () => {
  const p = await pair(usual), line = await p.connect();
  line.say(list([p.h], { code: s.list.code }));
  await until(() => line.got.length === 1);
  await p.hibernate();
  const answer = p.wake();
  await until(() => line.got.length === 2);
  const kept = await p.look();
  assert.deepEqual(kept.stored, []);
  assert.deepEqual(kept.lines.map(([tag]) => tag).sort(), ["/agent", "main"]);
  const { from, count, agents } = kept.lines.find(([tag]) => tag === "main")[1];
  assert.deepEqual([typeof from, count, Object.keys(agents)], ["number", 1, ["keys", "code"]], "what was there before stays");
  assert.deepEqual(kept.lines.find(([tag]) => tag === "/agent")[1], { h: p.h, nonce: line.got[1].nonce });
  for (const secret of [p.key, p.key.split(".")[2], s.code, s.codeRandom]) assert.ok(!JSON.stringify(kept).includes(secret));
  await p.hibernate();
  line.say({ t: "agent-reply", nonce: line.got[1].nonce, result: "awake" });
  assert.equal(await answer, AWAKE);
  assert.deepEqual((await p.look()).stored, []);
});
test("of two swaps at the same moment only one gets the key", async () => {
  const p = await pair(usual, "e".repeat(64)), code = `yawn1c.${p.id}.${s.codeRandom}`, line = await p.connect();
  const body = new URLSearchParams(s.tokenBody);
  body.set("code", code);
  line.say(list([p.h], { code: { ...s.list.code, h: await sha256hex("yawn-agent-code\n" + code) } }));
  await until(() => line.got.length === 1);
  const all = await Promise.all(Array.from({ length: 6 }, () => p.token(body)));
  assert.deepEqual(all.map((a) => a.status).sort(), [200, 400, 400, 400, 400, 400]);
  await pause(50);
  assert.deepEqual(line.got.map((m) => m.t), ["agents-ok", "agent-added"]);
});
test("a wrong proof ends the code, and time does too", async () => {
  for (const [seed, wrong, left] of [["c", { code_verifier: "a".repeat(43) }, 120], ["d", { client_id: "yawn-claude" }, 120], ["b", { redirect_uri: "https://chatgpt.com/connector_platform_oauth_redirect" }, 120], ["a", null, 1]]) {
    const p = await pair(usual, seed.repeat(64)), code = `yawn1c.${p.id}.${s.codeRandom}`, line = await p.connect(), body = new URLSearchParams(s.tokenBody);
    body.set("code", code);
    line.say(list([p.h], { code: { ...s.list.code, left, h: await sha256hex("yawn-agent-code\n" + code) } }));
    await until(() => line.got.length === 1);
    if (wrong) assert.equal((await p.token(new URLSearchParams({ ...Object.fromEntries(body), ...wrong }))).status, 400); else await pause(1100);
    assert.deepEqual(await p.token(body), { status: 400, body: { error: "invalid_grant" } });
    assert.equal(line.got.length, 1);
  }
});
test("agents and the iPhone don't touch each other's limits or notes", async () => {
  const p = await pair(await start()), line = await p.up("awake");
  let through = 0;
  while (through <= 40 && await p.wake() === AWAKE) through++;
  assert.ok(through >= 20 && through <= 40, `${through} wakes in a minute`);
  assert.deepEqual((await p.look()).stored, []);
  for (let i = 0; i < 6; i++) assert.equal((await p.press()).ok, true, "all six of the iPhone's are left");
  assert.equal((await p.press()).error, "rate_limited");
  const [[name, guard]] = (await p.look()).stored;
  assert.deepEqual([name, guard.times.length, (await p.look()).stored.length], ["guard", 6, 1]);

  // The other way round, and the "told once" note stays as it was.
  const q = await pair();
  await q.up("awake");
  for (let i = 0; i < 7; i++) await q.press();
  assert.equal(await q.wake(), AWAKE);
  const away = await pair();
  assert.equal((await away.press()).again, undefined);
  const before = (await away.look()).stored;
  assert.equal(await away.wake(), NO);
  assert.deepEqual((await away.look()).stored, before);
  assert.equal((await away.press()).again, true);
});
test("a stranger who knows only the name can't wake, and keeps nobody else out", async () => {
  const p = await pair(await start(), v.pass), line = await p.connect("awake"), secret = (i) => String(i).padStart(64, "0");
  await p.sends(line, { ...s.list, keys: [...s.list.keys, { h: p.h, rest: 0 }] });
  for (let i = 0; i < 45; i++) await p.wake(`yawn1.${p.id}.${secret(i)}`);
  for (let i = 0; i < 45; i++) await p.token(`grant_type=refresh_token&refresh_token=yawn1r.${p.id}.${secret(i)}`);
  assert.deepEqual(line.got, [s.saved]);
  assert.equal(await p.wake(), AWAKE);
  assert.equal((await p.token(s.tokenBody)).status, 200, "somebody can still sign in");
  assert.equal((await p.press()).ok, true);
});
test("an agent that asks all the time leaves the other agents their wakes", async () => {
  const p = await pair(await start()), line = await p.up("awake"), other = `yawn1.${p.id}.${H}`;
  await p.sends(line, list([p.h, await sha256hex("yawn-agent\n" + other)]));
  for (let i = 0; i < 45; i++) await p.wake();
  assert.equal(await p.wake(), MANY);
  assert.equal(await p.wake(other), AWAKE);
});
test("a key for one Mac does nothing at another", async () => {
  const a = await pair(), b = await pair(), line = await b.up("awake");
  await a.up("awake");
  assert.equal(await a.wake(a.key.replace(a.id, b.id)), 401);
  assert.equal(await b.wake(b.key.replace(b.id, a.id)), 401);
  assert.deepEqual(line.got, []);
  assert.equal(await a.wake(), AWAKE);
});
test("answers to agents keep a connection alive, and everything else still counts against it", async () => {
  const p = await pair(await start()), line = await p.up("awake"), kept = async () => (await p.look()).lines.find(([tag]) => tag === "main")[1];
  const { from } = await kept();
  for (let i = 0; i < 10; i++) line.say("junk");
  await p.wake();
  await pause(50);
  const now = await kept();
  assert.deepEqual([now.from, now.count, now.agents.keys.length], [from, 0, 1]);
  for (let i = 0; i < 100; i++) line.say(list([p.h]));
  await until(() => line.ended);
});
// The Mac was out of reach for longer than an agent waits, and then answers everything at once.
test("answers that come too late for an agent don't cut the iPhone off", async () => {
  const p = await pair(await start({ wait: "300" })), line = await p.up();
  for (let i = 0; i < 20; i++) assert.equal(await p.wake(), LATE);
  for (let i = 0; i < 2; i++) for (const { nonce } of line.got.slice(0, 20)) line.say({ t: "agent-reply", nonce, result: "awake" });
  assert.equal((await p.press()).ok, true);
  for (let i = 0; i < 61; i++) line.say({ t: "agent-reply", nonce: NONCE, result: "awake" });
  await until(() => line.ended);
});
test("an old Yawn gets nothing new, and other lanes can't speak for the agents", async () => {
  const p = await pair(), old = await p.connect("awake"), side = await p.connect("awake", "side");
  side.say(list([p.h], { code: s.list.code }));
  await pause(100);
  assert.equal(await p.wake(), NO);
  assert.equal((await p.token(s.refreshBody.replaceAll(v.id, p.id))).status, 200);
  assert.deepEqual([old.got, side.got], [[], []]);
  assert.equal((await p.press()).ok, true);
});
test("the way between worker and object can't be used from outside", async () => {
  const p = await pair(), line = await p.up("awake");
  const question = JSON.stringify({ v: 1, ask: "wake", h: p.h, nonce: NONCE });
  for (const path of ["/agent", "/agent/"]) for (const method of ["GET", "POST"]) {
    const answer = await p.ask(path, { method, headers: { Authorization: `Bearer ${count.toString(16).padStart(64, "0")}`, "Yawn-Agent": question } });
    assert.deepEqual([answer.status, await answer.json()], [404, { ok: false, error: "not_found" }]);
  }
  assert.deepEqual(line.got, []);
});
test("a server with older settings refuses agents and still wakes for the iPhone", async () => {
  for (const name of ["AGENTS_PER_MAC", "AGENTS_PER_ADDRESS", "SIGN_INS_PER_ADDRESS"]) {
    const p = await pair(await start({ own: true, without: [name] })), line = await p.up("awake");
    for (const path of ["/.well-known/oauth-authorization-server", "/.well-known/oauth-protected-resource/mcp", "/mcp", s.authorize.slice(v.server.length)]) assert.equal((await p.ask(path)).status, 503, path);
    assert.equal((await p.call()).status, 503);
    assert.equal((await p.token(s.refreshBody)).status, 503);
    assert.equal((await p.press()).ok, true);
    assert.deepEqual(line.got.map((m) => m.t), ["msg"]);
  }
});
test("a server of one's own does all this with the settings it comes with", async () => {
  const p = await pair(await start({ own: true }));
  await p.up("awake");
  assert.equal(await p.wake(), AWAKE);
});
test("while the server changes, a wake is only told that it didn't work, and nobody is signed out", async () => {
  const other = [`fetch() { return Response.json({ ok: false, error: "not_found" }, { status: 404 }); }`, `fetch() { return Response.json({ ok: true, rounds: [], events: [] }); }`, `fetch() { return new Response("<html>"); }`, `fetch() { throw new Error("secret"); }`,
    `fetch() { const [there, here] = Object.values(new WebSocketPair()); here.accept(); here.send("sleep"); return new Response(null, { status: 101, webSocket: there }); }`];
  for (const code of other) {
    const spy = `import { DurableObject } from "cloudflare:workers"; export { default } from "./worker.js"; export class MacObject extends DurableObject { ${code} }`;
    const p = await pair(await start({ spy }));
    assert.equal(await p.wake(), NO, code);
    assert.deepEqual(await p.token(s.tokenBody), { status: 503, body: { error: "temporarily_unavailable" } });
    assert.deepEqual(await p.token(s.refreshBody), { status: 200, body: s.token });
  }
});
test("an object that never answers costs no platform its patience", async () => {
  const spy = `import { DurableObject } from "cloudflare:workers"; export { default } from "./worker.js"; export class MacObject extends DurableObject { fetch() { return scheduler.wait(15_000).then(() => new Response("{}")); } }`;
  const p = await pair(await start({ spy, wait: "300" })), began = Date.now();
  assert.equal(await p.wake(), LATE);
  assert.equal((await p.token(s.tokenBody)).status, 503);
  assert.ok(Date.now() - began < 8000);
});
test("an object that answers only after the wait is over doesn't get the key any more", async () => {
  const spy = `import { DurableObject } from "cloudflare:workers"; import worker from "./worker.js"; let got = [];
    export default { fetch: (r, env, ctx) => { ctx.waitUntil(scheduler.wait(1500)); return new URL(r.url).pathname === "/got" ? Response.json(got) : worker.fetch(r, env, ctx); } };
    export class MacObject extends DurableObject { async fetch() {
      await scheduler.wait(700);
      const [there, here] = Object.values(new WebSocketPair());
      here.accept();
      got.push("asked");
      here.addEventListener("message", ({ data }) => got.push(data));
      return new Response(null, { status: 101, webSocket: there });
    } }`;
  const p = await pair(await start({ spy, wait: "300" }));
  assert.equal(await p.wake(), LATE);
  await pause(1000);
  assert.deepEqual(await (await p.ask("/got")).json(), ["asked"]);
});
test("the object learns nothing about the sender of a wake or a sign-in", async () => {
  const spy = `import worker from "./worker.js"; import { DurableObject } from "cloudflare:workers"; let got = [];
    export default { fetch: (r, env, ctx) => new URL(r.url).pathname === "/got" ? Response.json(got.splice(0)) : worker.fetch(r, env, ctx) };
    export class MacObject extends DurableObject { async fetch(r) { got.push([r.url, [...r.headers].filter(([k]) => k !== "yawn-agent"), Object.keys(JSON.parse(r.headers.get("Yawn-Agent"))), r.headers.get("Yawn-Agent"), r.cf ?? null, await r.text()]); return Response.json({}); } }`;
  const p = await pair(await start({ spy }));
  const headers = { "CF-Connecting-IP": "192.0.2.1", "User-Agent": "someone", Cookie: "a=b", "CF-IPCountry": "XX" };
  await p.call(undefined, { headers });
  await p.ask("/token?x=secret", { method: "POST", headers: { ...headers, "Content-Type": "application/x-www-form-urlencoded" }, body: s.tokenBody });
  const got = await (await p.ask("/got")).json();
  assert.deepEqual(got.map(([url, headers, names, , cf, body]) => [url, headers, names, cf, body]), [
    ["https://object/agent", [["upgrade", "websocket"]], ["v", "ask", "h", "nonce"], null, ""],
    ["https://object/agent", [], ["v", "ask", "h", "client", "back", "challenge"], null, ""],
  ]);
  for (const secret of [p.key.split(".")[2], s.codeRandom, s.verifier, s.client]) assert.ok(!JSON.stringify(got).includes(secret));
});
