// The real worker in Cloudflare's own runtime, on this Mac only. It comes with wrangler.
import test, { after, before } from "node:test";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { frame, readFrames } from "../ws.mjs";
import { macId } from "../src/protocol.js";
import { check } from "../check.mjs";

if (!fs.existsSync(new URL("../node_modules/wrangler", import.meta.url))) {
  console.error("These tests need Cloudflare's server. Run `npm ci` in relay/ first.");
  process.exit(1);
}
const { Miniflare, convertV4MiniflareOptions } = await import("miniflare");
const { unstable_readConfig: readConfig } = await import("wrangler");

const src = fileURLToPath(new URL("../src/", import.meta.url));
// "public" is Yawn's own server. Anything else is the configuration that people get for their own server.
const config = (which) => readConfig({ config: fileURLToPath(new URL(which === "public" ? "../../scripts/wake-server.jsonc" : "../wrangler.jsonc", import.meta.url)) }, { hideWarnings: true });
const running = [];
let mf, url, count = 0;

// The worker with one of the two settings. `vars` is what a deploy adds with --var.
async function start(which, { vars = {}, spy = "", wait = "20_000", gap = "5_000", soon = "10 * 60_000", minute = "60_000" } = {}) {
  const { ratelimits, vars: own } = config(which);
  const module = (path, contents) => ({ type: "ESModule", path: src + path, contents });
  const mf = new Miniflare(convertV4MiniflareOptions({
    name: "relay", host: "127.0.0.1", cf: false, compatibilityDate: "2026-12-01", modulesRoot: src,
    modules: [...(spy ? [module("spy.js", spy)] : []), ...["worker.js", "core.js", "protocol.js", "agents.js", "oauth.js", "mcp.js"].map((name) => module(name, fs.readFileSync(src + name, "utf8").replace("REPLY_WAIT = 20_000", `REPLY_WAIT = ${wait}`).replace("GAP_WAIT = 5_000", `GAP_WAIT = ${gap}`).replace("SOON = 10 * 60_000", `SOON = ${soon}`).replaceAll(" 60_000", ` ${minute}`)))],
    durableObjects: { MAC: { className: "MacObject", useSQLite: true } },
    ratelimits: Object.fromEntries(ratelimits.map(({ name, ...rest }) => [name, rest])),
    bindings: { ...own, ...vars },
  }));
  running.push(mf);
  return { mf, url: await mf.ready };
}
const pass = (n) => "Bearer " + n.toString(16).padStart(64, "0");

before(async () => ({ mf, url } = await start("public")));
after(() => Promise.all(running.map((mf) => mf.dispose())));

// A Mac with a pass of its own, and its iPhone. Each call makes a new pair.
function pair() {
  const authorization = pass(++count);
  const mac = {
    press: async (signal) => {
      const m = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: (++count).toString(16).padStart(32, "0"), lane: "main", proof: "b".repeat(64) };
      return (await fetch(new URL("/send", url), { method: "POST", headers: { authorization }, body: JSON.stringify(m), signal })).json();
    },
    // A plain socket that answers nothing by itself, not even a goodbye, like a connection that has died.
    connect: () => new Promise((done) => {
      const socket = net.connect(url.port, "127.0.0.1");
      const c = { got: [], closed: [], pongs: 0, ended: false, end: () => socket.destroy(), say: (text) => socket.write(frame(1, text, true)), answer: (m, body) => socket.write(frame(1, JSON.stringify({ t: "reply", nonce: m.nonce, body, proof: "p" }), true)) };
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
        buffer = readFrames(buffer, (op, data) => op === 8 ? c.closed.push(data.readUInt16BE(0)) : String(data) === "yawn-pong" ? c.pongs++ : c.got.push(JSON.parse(data)));
      });
      socket.write(["GET /mac?lane=main HTTP/1.1", "Host: relay", "Connection: Upgrade", "Upgrade: websocket", "Sec-WebSocket-Version: 13",
        "Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==", "Authorization: " + authorization, "", ""].join("\r\n"));
    }),
    hibernate: async () => mf.unsafeEvictDurableObject("relay", "MacObject", { name: ":" + (await macId(authorization)), webSockets: "hibernate" }),
  };
  return mac;
}
async function until(check) {
  for (const end = Date.now() + 3000; !check();) {
    assert.ok(Date.now() < end, "nothing happened for 3 s");
    await new Promise((done) => setTimeout(done, 5));
  }
}

test("a waiting wake arrives on the new connection while the dead one still looks open", async () => {
  const mac = pair();
  const old = await mac.connect();
  const answer = mac.press();
  await until(() => old.got.length);
  const fresh = await mac.connect();
  await until(() => fresh.got.length);
  assert.deepEqual(fresh.got, old.got);
  fresh.answer(fresh.got[0], "new");
  assert.equal((await answer).reply.body, "new");
});
test("an answer that comes late on the old connection still counts", async () => {
  const mac = pair();
  const old = await mac.connect();
  const answer = mac.press();
  await until(() => old.got.length);
  const fresh = await mac.connect();
  await until(() => fresh.got.length && old.closed.length);
  assert.deepEqual(old.closed, [4000]);
  old.answer(old.got[0], "old");
  assert.equal((await answer).reply.body, "old");
});
test("two reconnects during one wait", async () => {
  const mac = pair();
  const first = await mac.connect();
  const answer = mac.press();
  await until(() => first.got.length);
  const second = await mac.connect();
  await until(() => second.got.length);
  const third = await mac.connect();
  await until(() => third.got.length);
  third.answer(third.got[0], "third");
  assert.equal((await answer).reply.body, "third");
});
test("it also works after the object has hibernated, and nothing old is sent afterwards", async () => {
  const mac = pair();
  const old = await mac.connect();
  await mac.hibernate();
  const answer = mac.press();
  await until(() => old.got.length);
  const fresh = await mac.connect();
  await until(() => fresh.got.length);
  fresh.answer(fresh.got[0], "awake");
  assert.equal((await answer).reply.body, "awake");

  await mac.hibernate();
  const last = await mac.connect();
  const next = mac.press();
  await until(() => last.got.length);
  assert.notEqual(last.got[0].nonce, old.got[0].nonce);
  last.answer(last.got[0], "next");
  assert.equal((await next).reply.body, "next");
});

// Cloudflare or the network may end the Mac's connection at any time, and the Mac needs a moment to make a new one.
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
for (const back of [300, 900, 3000]) for (const asleep of [false, true]) {
  test(`a press waits for a Mac that is back ${back / 1000} s later${asleep ? ", also while the object sleeps" : ""}`, async () => {
    const mac = pair(), old = await mac.connect();
    old.end();
    await pause(100);
    const began = Date.now(), answer = mac.press();
    await pause(back / 2);
    if (asleep) await mac.hibernate();
    await pause(back / 2);
    const fresh = await mac.connect();
    await until(() => fresh.got.length);
    if (asleep) await mac.hibernate();
    fresh.answer(fresh.got[0], "here");
    const { ok, reply, t } = await answer;
    assert.deepEqual([ok, reply?.body], [true, "here"]);
    assert.ok(t.forwarded - t.received >= back - 100 && Date.now() - began < back + 1000, JSON.stringify(t));
    assert.equal(fresh.got.length, 1);
    const later = await mac.connect();
    await pause(200);
    assert.deepEqual(later.got, [], "it never arrives twice");
  });
}
test("a Mac that is only back after 10 s is said to be away, and never gets that press", async () => {
  const mac = pair();
  (await mac.connect()).end();
  await pause(100);
  const began = Date.now(), { ok, error, again } = await mac.press(), took = Date.now() - began;
  assert.deepEqual([ok, error, again], [false, "mac_not_connected", undefined]);
  assert.ok(took >= 4900 && took < 6000, `after ${took} ms`);
  await pause(10_000 - took);
  const line = await mac.connect();
  await pause(300);
  assert.deepEqual(line.got, []);
  const answer = mac.press();
  await until(() => line.got.length);
  line.answer(line.got[0], "here");
  assert.equal((await answer).ok, true);
});

// Yawn asks after every sleep and gives up a connection that doesn't answer.
test("a Mac that asks whether the line still works gets an answer, also while the object sleeps", async () => {
  const mac = pair(), line = await mac.connect();
  line.say("yawn-ping");
  await until(() => line.pongs === 1);
  await mac.hibernate();
  // More than a Mac may say in a minute. These don't count, because Cloudflare answers them itself.
  for (let i = 0; i < 25; i++) line.say("yawn-ping");
  await until(() => line.pongs === 26);
  assert.deepEqual([line.got, line.closed], [[], []]);
});
test("a Mac that says too much is cut off, and hears why", async () => {
  const line = await pair().connect();
  for (let i = 0; i < 21; i++) line.say("junk");
  await until(() => line.closed.length);
  assert.deepEqual(line.closed, [4008]);
});

// Cloudflare charges for as long as an object can't sleep. If each waiting request kept its object awake, a stranger
// could use up what everybody shares with requests that no Mac answers.
test("the object can sleep while an iPhone waits, and still passes the answer on", async () => {
  const mac = pair();
  const line = await mac.connect();
  const answer = mac.press();
  await until(() => line.got.length);
  await mac.hibernate();
  line.answer(line.got[0], "late");
  assert.equal((await answer).reply.body, "late");
});
test("an object that slept sends a waiting press to a new connection as well", async () => {
  const mac = pair();
  const old = await mac.connect();
  const answer = mac.press();
  await until(() => old.got.length);
  await mac.hibernate();
  const fresh = await mac.connect();
  await until(() => fresh.got.length);
  assert.deepEqual(fresh.got, old.got);
  await mac.hibernate();
  fresh.answer(fresh.got[0], "new");
  assert.equal((await answer).reply.body, "new");
});
test("a press still reaches a Mac that reconnects after the iPhone hung up", async () => {
  const mac = pair();
  const old = await mac.connect();
  const gone = new AbortController();
  const answer = mac.press(gone.signal).catch((error) => error.name);
  await until(() => old.got.length);
  gone.abort();
  assert.equal(await answer, "AbortError");
  const fresh = await mac.connect();
  await until(() => fresh.got.length);
  assert.deepEqual(fresh.got, old.got);
  fresh.answer(fresh.got[0], "nobody hears this");
  await until(() => old.closed.length);
  const next = mac.press();
  await until(() => fresh.got.length === 2);
  fresh.answer(fresh.got[1], "next");
  assert.equal((await next).reply.body, "next");
});

test("the server remembers that the iPhone was told, also after it slept, until the Mac answers", async () => {
  const usual = [mf, url];
  ({ mf, url } = await start("public", { wait: "300", gap: "100" }));
  try {
    const mac = pair();
    const press = async () => { const { error, again, t } = await mac.press(); assert.ok(t); return again ? error + " again" : error; };
    assert.equal(await press(), "mac_not_connected");
    await mac.hibernate();
    assert.equal(await press(), "mac_not_connected again");
    const line = await mac.connect();
    assert.equal(await press(), "mac_timeout again");
    const answer = mac.press();
    await until(() => line.got.length === 2);
    line.answer(line.got[1], "here");
    assert.equal((await answer).ok, true);

    // An old Wake Mac beside a new one, after "Replace Wake Mac". No Mac uses the old pass any more, and the answers to
    // the new Wake Mac must not change what the old one hears.
    const old = pair(), fresh = pair(), there = await fresh.connect();
    for (let i = 0; i < 4; i++) {
      assert.equal((await old.press()).again, i ? true : undefined);
      const works = fresh.press();
      await until(() => there.got.length === i + 1);
      there.answer(there.got[i], "here");
      assert.equal((await works).ok, true);
    }

    const other = pair();       // what other Macs do must not count
    await other.connect();
    const wait = async () => { const { error, again } = await other.press(); return [error, again]; };
    assert.deepEqual(await wait(), ["mac_timeout", undefined]);
    assert.deepEqual(await wait(), ["mac_timeout", true]);
    const outside = await fetch(new URL("/missed", url), { method: "POST", headers: { authorization: pass(count) }, body: "{}" });
    assert.equal(outside.status, 404, "only the worker itself may ask");
  } finally { [mf, url] = usual; }
});
test("a Mac that was back for a while is news when it's away again, a short visit isn't", async () => {
  const usual = [mf, url];
  ({ mf, url } = await start("public", { wait: "100", gap: "100", soon: "500" }));
  try {
    const mac = pair();
    const press = async () => { const { error, again } = await mac.press(); return again ? error + " again" : error; };
    assert.equal(await press(), "mac_not_connected");
    const short = await mac.connect();
    short.say("junk");              // counting this message must not change since when the Mac is connected
    await pause(600);               // it is gone at once, but the server can't know
    assert.equal(await press(), "mac_timeout again");

    const visit = async () => {
      const line = await mac.connect();
      await pause(600);
      line.say("yawn-ping");
      await until(() => line.pongs);
      await mac.hibernate();
      return line;
    };
    await visit();
    assert.equal(await press(), "mac_timeout");
    assert.equal(await press(), "mac_timeout again");
    (await visit()).end();
    await pause(100);
    assert.equal(await press(), "mac_not_connected");
    assert.equal(await press(), "mac_not_connected again");
  } finally { [mf, url] = usual; }
});
// After a deploy, the worker and the object can run different code for a moment. The iPhone must not hear "bad_request"
// then, because Wake Mac would tell the user to delete it.
test("while the server changes, a press is only told to try again", async () => {
  const other = {
    object: `import { DurableObject } from "cloudflare:workers"; export { default } from "./worker.js";
      export class MacObject extends DurableObject { fetch() { return Response.json({ ok: false, error: "bad_request" }, { status: 400 }); } }`,
    worker: `export { MacObject } from "./worker.js"; export default { async fetch(r, env) {
      return env.MAC.get(env.MAC.idFromName("a")).fetch(r.url, { method: "POST", body: await r.text() }); } }`,
  };
  for (const [which, spy] of Object.entries(other)) {
    const { url } = await start("public", { spy });
    const m = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: "a".repeat(32), lane: "main", proof: "b".repeat(64) };
    const answer = await fetch(new URL("/send", url), { method: "POST", headers: { authorization: pass(++count) }, body: JSON.stringify(m) });
    assert.deepEqual([answer.status, (await answer.json()).error], [503, "unavailable"], `another ${which}`);
  }
});
// Connections stay open when the server gets new code. The ones that the first public version accepted have no count.
test("a Mac that connected before an update of the server can still answer", async () => {
  const usual = [mf, url];
  const spy = `import worker, { MacObject as Real } from "./worker.js"; export default worker;
    export class MacObject extends Real { async fetch(r) {
      const answer = await super.fetch(r);
      if (new URL(r.url).pathname === "/mac") for (const s of this.ctx.getWebSockets("main")) s.serializeAttachment(null);
      return answer;
    } }`;
  ({ mf, url } = await start("public", { spy, wait: "500" }));
  try {
    const mac = pair(), line = await mac.connect();
    await mac.hibernate();
    for (let i = 0; i < 2; i++) {
      const answer = mac.press();
      await until(() => line.got.length === i + 1);
      line.answer(line.got[i], "here");
      assert.equal((await answer).ok, true);
    }
    for (let i = 0; i < 100; i++) line.say("junk");
    await until(() => line.ended);
  } finally { [mf, url] = usual; }
});
test("the public server is a worker of its own, without test settings or a workers.dev address", () => {
  const [open, own] = [config("public"), config()];
  assert.notEqual(open.name, own.name);
  assert.equal(own.name, "yawn-relay");
  assert.deepEqual([open.workers_dev, open.preview_urls, own.workers_dev, own.preview_urls], [false, false, true, false]);
  assert.deepEqual([open.routes, own.routes], [[{ pattern: "wake.getyawn.dev", custom_domain: true }], undefined]);
  for (const c of [open, own]) {
    assert.equal("TEST_MODE" in c.vars, false);
    assert.equal(c.observability.enabled, false);
  }
  assert.equal(open.name, "yawn-relay-public");
  assert.equal(fs.realpathSync(open.main), fs.realpathSync(own.main));
  // Both files have these settings, so make sure they stay the same.
  for (const part of ["durable_objects", "migrations", "compatibility_date"]) assert.deepEqual(open[part], own[part]);
  assert.deepEqual(open.ratelimits.map((l) => [l.name, l.simple]), own.ratelimits.map((l) => [l.name, l.simple]));
  const all = [...open.ratelimits, ...own.ratelimits];
  assert.equal(new Set(all.map((l) => l.namespace_id)).size, all.length);
});
// "Deploy to Cloudflare" copies only relay/. So that folder must work alone, and must not contain anything of Yawn's
// own server.
test("a server of one's own is complete without the rest of the project, and has nothing of ours in it", () => {
  const relay = new URL("../", import.meta.url), read = (name) => fs.readFileSync(new URL(name, relay), "utf8");
  for (const name of ["wrangler.jsonc", "package.json", "src/worker.js", "src/core.js", "src/protocol.js", "src/agents.js", "src/oauth.js", "src/mcp.js"]) {
    assert.doesNotMatch(read(name), /getyawn|account_id|\.workers\.dev/, name);
    for (const [, from] of read(name).matchAll(/^import .* from "(.*)";$/gm)) assert.match(from, /^(\.\/[a-z]+\.js|cloudflare:workers)$/);
  }
  const own = config();
  assert.deepEqual([own.vars, own.routes, own.kv_namespaces, own.d1_databases, own.r2_buckets], [{}, undefined, [], [], []]);
  assert.deepEqual(own.migrations.flatMap((m) => Object.keys(m)), ["tag", "new_sqlite_classes"], "the free plan has no other kind");
});
test("a browser shows that a server of one's own runs, and what to do with its address", async () => {
  const own = await start();
  const read = async (url) => (await fetch(url, { headers: { Accept: "text/html" } })).text();
  assert.match(await read(own.url), /^Yawn relay\n\nIt's running\. In Yawn's Settings on your Mac, click "Use your own server" and paste this address\.\n$/);
  assert.equal(await read(url), "Yawn relay\n");
});
// Yawn sends such a request to a new server before it moves there, see Sources/YawnLink/Server.swift.
test("a made-up press on a server without that Mac gets an answer only a Yawn server gives", async () => {
  const own = await start();
  const m = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: "a".repeat(32), lane: "main", proof: "b".repeat(64) };
  const answer = await fetch(new URL("/send", own.url), { method: "POST", headers: { authorization: pass(++count) }, body: JSON.stringify(m) });
  const { ok, error } = await answer.json();
  assert.deepEqual([answer.status, ok, error], [503, false, "mac_not_connected"]);
});
test("the check after a deploy finds nothing wrong, and notices test mode or no server", async () => {
  const bad = async (url) => (await check(url)).filter((r) => !r.ok).map((r) => r.what);
  assert.deepEqual(await bad(url), []);
  const own = await start(undefined, { vars: { TEST_MODE: "1" } });
  assert.deepEqual(await bad(own.url), ["Test mode is off"]);
  const gone = await bad("http://127.0.0.1:9");
  assert.equal(gone.length, 7);
});
test("the check also runs in a copy of this folder alone, as everybody with a server of their own has it", async () => {
  const copy = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-relay-"));
  try {
    for (const name of ["package.json", "check.mjs", "ws.mjs", "src"]) {
      const from = fileURLToPath(new URL("../" + name, import.meta.url));
      if (fs.existsSync(from)) fs.cpSync(from, path.join(copy, name), { recursive: true });
    }
    const { stdout } = await promisify(execFile)(process.execPath, ["check.mjs", url.href], { cwd: copy });
    assert.equal(stdout.match(/^ok /gm)?.length, 7, stdout);
  } finally {
    fs.rmSync(copy, { recursive: true });
  }
});
test("test mode can't be turned on for the public server", async () => {
  const status = async (url, path) => (await fetch(new URL(path, url), { headers: { authorization: pass(++count) } })).status;
  const open = await start("public", { vars: { TEST_MODE: "1" } });
  const own = await start(undefined, { vars: { TEST_MODE: "1" } });
  for (const path of ["/time", "/rounds"]) {
    assert.equal(await status(open.url, path), 404);
    assert.equal(await status(own.url, path), 200);
  }
});
test("one Mac's limit leaves the others in the office alone, and one address can't try passes forever", async () => {
  const { url } = await start("public");
  const send = async (n) => (await fetch(new URL("/send", url), { method: "POST", headers: { authorization: pass(n) }, body: "{}" })).status;
  // A new minute can begin while this runs, so up to twice the limit may get through.
  const allowed = async (limit, n) => { let i = 0; while (i <= 2 * limit && (await send(n(i))) !== 429) i++; return i; };
  const mac = await allowed(30, () => 1);
  assert.ok(mac >= 30 && mac <= 60, `${mac} for one Mac`);
  assert.equal(await send(2), 400);
  const others = await allowed(60, (i) => 100 + i);
  assert.ok(others >= 20 && others <= 120, `${others} more for the address`);
});
// Any web page can make a browser send requests here, but not with a pass.
test("requests without a pass don't use up the address's presses", async () => {
  const { url } = await start("public");
  const send = async (headers) => (await fetch(new URL("/send", url), { method: "POST", headers, body: "{}" })).status;
  for (let i = 0; i < 130; i++) assert.equal(await send({ Origin: "https://example.com" }), 401);
  assert.equal(await send({ authorization: pass(1) }), 400);
});
test("a body that is too big, an unknown place and an odd name are refused", async () => {
  const send = async (path, body) => (await fetch(new URL(path, url), { method: "POST", headers: { authorization: pass(++count) }, body })).status;
  assert.equal(await send("/send", "x".repeat(32_768)), 400);
  assert.equal(await send("/send", "x".repeat(32_769)), 413);
  for (const path of ["/send?region=moon", "/send?lane=a%20b", "/send?lane=" + "a".repeat(33)]) assert.equal(await send(path, "{}"), 400);
  // A correct /mac address gets 426 here, so the 400 is really about the place or the name.
  const ask = async (query) => (await fetch(new URL("/mac" + query, url), { headers: { authorization: pass(++count) } })).status;
  for (const [query, status] of [["?region=weur", 426], ["?region=moon", 400], ["?lane=main", 426], ["?lane=a%20b", 400]]) assert.equal(await ask(query), status, query);
});
test("many Macs that connect again don't use up an office's presses", async () => {
  const { url } = await start("public");
  const ask = async (path, n, method) => (await fetch(new URL(path, url), { method, headers: { authorization: pass(n) }, body: method && "{}" })).status;
  let macs = 0, presses = 0;
  while (macs <= 120 && (await ask("/mac", 1000 + macs)) === 426) macs++;
  assert.ok(macs >= 60 && macs <= 120, `${macs} Macs`);
  while (presses <= 120 && (await ask("/send", 2000 + presses, "POST")) === 400) presses++;
  assert.ok(presses >= 60 && presses <= 120, `${presses} presses`);
});
test("one customer with very many IPv6 addresses can't ask as often as they like", async () => {
  const { url } = await start("public");
  const send = async (i, ip) => (await fetch(new URL("/send", url), { method: "POST", headers: { authorization: pass(i), "CF-Connecting-IP": ip }, body: "{}" })).status;
  let through = 0;
  while (through <= 1200 && (await send(3000 + through, `2001:db8:1:${through.toString(16)}::1`)) === 400) through++;
  assert.ok(through >= 600 && through <= 1200, `${through} went through`);
  assert.equal(await send(1, "2001:db8:2::1"), 400);
});
// Cloudflare charges for each message, and its spending limit doesn't stop those on a line that is open already.
test("who ignores being cut off is hung up on, also after the object slept", async () => {
  const spy = `import worker, { MacObject as Real } from "./worker.js"; let got = 0;
    export default { fetch: (r, env, ctx) => new URL(r.url).pathname === "/got" ? new Response(String(got)) : worker.fetch(r, env, ctx) };
    export class MacObject extends Real { webSocketMessage(...x) { got++; return super.webSocketMessage(...x); } }`;
  const { mf, url } = await start("public", { spy });
  const got = async () => Number(await (await fetch(new URL("/got", url))).text());
  const line = (n) => new Promise((done) => {
    const socket = net.connect(url.port, "127.0.0.1"), l = { gone: false, say: (n) => socket.write(Buffer.concat(Array(n).fill(frame(1, "x", true)))) };
    socket.on("error", () => {});
    socket.on("close", () => { l.gone = true; });
    socket.once("data", () => done(l));       // reads on, but never answers a goodbye
    socket.write(["GET /mac HTTP/1.1", "Host: relay", "Connection: Upgrade", "Upgrade: websocket", "Sec-WebSocket-Version: 13",
      "Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==", "Authorization: " + pass(n), "", ""].join("\r\n"));
  });
  const heard = async (count) => { for (let i = 0; i < 300 && await got() < count; i++) await new Promise((done) => setTimeout(done, 10)); assert.equal(await got(), count); };
  const sleep = async (n) => mf.unsafeEvictDurableObject("relay", "MacObject", { name: ":" + (await macId(pass(n))), webSockets: "hibernate" });

  const flood = await line(901);
  flood.say(5000);
  await until(() => flood.gone);
  assert.ok(await got() < 100, `${await got()} messages reached the object`);

  const before = await got(), slow = await line(902);
  for (const all of [20, 40, 60]) { slow.say(20); await heard(before + all); await sleep(902); }
  assert.equal(slow.gone, false);
  slow.say(20);
  await until(() => slow.gone);
  assert.ok(await got() < before + 80);
});
// A Mac only answers presses. A line that stays just under the limit costs something every minute, and many can be opened.
test("a line that says a little forever, but answers nothing, is hung up on too", async () => {
  const usual = [mf, url];
  ({ mf, url } = await start("public", { minute: "200" }));
  try {
    const line = await pair().connect();
    for (let i = 0; i < 8 && !line.ended; i++) {
      for (let j = 0; j < 15; j++) line.say("junk");
      await new Promise((done) => setTimeout(done, 300));
    }
    assert.ok(line.ended, "it stayed for 120 useless messages");
    assert.deepEqual(line.closed, [], "it was never told to go: this is under the limit for a minute");

    // A real one can stay for as long as it likes.
    const mac = pair(), real = await mac.connect();
    for (let i = 0; i < 5; i++) {
      for (let j = 0; j < 15; j++) real.say("late");
      const answer = mac.press();
      await until(() => real.got.length === i + 1);
      real.answer(real.got[i], "here");
      assert.equal((await answer).ok, true);
      if (i === 2) await mac.hibernate();
      await new Promise((done) => setTimeout(done, 300));
    }
    assert.equal(real.ended, false);
  } finally { [mf, url] = usual; }
});
test("the object learns nothing about the sender", async () => {
  const spy = `import worker from "./worker.js"; export default worker;
    import { DurableObject } from "cloudflare:workers";
    export class MacObject extends DurableObject { fetch(r) { return Response.json([[...r.headers], r.cf ?? null]); } }`;
  const { url } = await start("public", { spy });
  const press = { v: 1, type: "wake", ts: 1, nonce: "a".repeat(32), lane: "main", proof: "b".repeat(64) };
  const sender = { authorization: pass(1), "CF-Connecting-IP": "192.0.2.1", "X-Real-IP": "192.0.2.1", "X-Forwarded-For": "192.0.2.1", "CF-IPCountry": "XX", "User-Agent": "someone" };
  const response = await fetch(new URL("/send", url), { method: "POST", body: JSON.stringify({ ...press, name: "someone" }), headers: sender });
  assert.deepEqual(await response.json(), [[["upgrade", "websocket"], ["yawn-away", "wait"], ["yawn-press", JSON.stringify(press)]], null]);
  // The Mac's own connection goes through other code than a request from the iPhone.
  assert.deepEqual(await (await fetch(new URL("/mac", url), { headers: sender })).json(), [[], null]);
});
