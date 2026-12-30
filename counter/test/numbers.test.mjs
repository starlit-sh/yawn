// node --test counter/test/    (the real counter in Cloudflare's own runtime, on this Mac only. It comes with wrangler.)
import test, { after } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { fromCounter, fromGitHub, latest, page, text } from "../src/show.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));
if (!fs.existsSync(root + "relay/node_modules/wrangler")) {
  console.error("These tests need Cloudflare's server. Run `npm ci` in relay/ first.");
  process.exit(1);
}
const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(createRequire(root + "relay/").resolve("miniflare")));
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), "numbers-test-")), real = fetch;
after(() => { globalThis.fetch = real; fs.rmSync(temporary, { recursive: true }); });

// What the counter really stores, packed the way Cloudflare's guide describes it: two files, not compressed.
async function copyOfACounter() {
  const module = (path) => ({ type: "ESModule", path: root + path, contents: fs.readFileSync(root + path, "utf8") });
  const kept = fs.mkdtempSync(path.join(temporary, "counter-")), limit = { namespace_id: "1", simple: { limit: 1000, period: 60 } };
  const mf = new Miniflare(convertV4MiniflareOptions({
    name: "yawn-counter", host: "127.0.0.1", cf: false, compatibilityDate: "2026-12-01", modulesRoot: root, modules: ["counter/src/worker.js", "relay/src/protocol.js"].map(module),
    durableObjects: { COUNTS: { className: "Counts", useSQLite: true } }, resourcePersistencePath: kept, unsafeInspectDurableObjects: true, ratelimits: { PER_ADDRESS: limit, PER_NETWORK: limit },
  }));
  const url = await mf.ready;
  for (const body of ['{"version":"1.0.0","first":true}', '{"version":"1.0.0"}', '{"version":"1.0.1"}']) assert.equal((await real(url, { method: "POST", body })).status, 204);
  const storage = await mf.unsafeGetDurableObjectStorage("yawn-counter", "Counts", { name: "all" });
  await storage.exec("UPDATE counts SET day = '2030-01-31'");
  await storage.exec("INSERT INTO counts VALUES ('2030-01-29', '1.0.0', 7, 5)");
  const files = fs.readdirSync(kept, { recursive: true }).filter((name) => /yawn-counter-Counts\/[0-9a-f]{64}\.sqlite(-wal)?$/.test(name)), folder = path.join(kept, "zip");
  fs.mkdirSync(folder);
  // Copied while it runs. When it ends, it puts the second file into the first one.
  for (const name of files) fs.copyFileSync(path.join(kept, name), path.join(folder, name.endsWith("-wal") ? "main.sqlite-wal" : "main.sqlite"));
  await mf.dispose();
  await mf.dispose();
  assert.ok(fs.statSync(path.join(folder, "main.sqlite-wal")).size > 0, "the newest rows are only in the second file");
  return folder;
}
const pack = (folder) => { const { stdout, status } = spawnSync("/usr/bin/zip", ["-q", "-0", "-r", "-", "."], { cwd: folder, maxBuffer: 1e9 }); assert.equal(status, 0); return stdout; };
const folder = await copyOfACounter(), zip = pack(folder);
const days = [
  { day: "2030-01-29", macs: 7, new: 5, versions: { "1.0.0": 7 } },
  { day: "2030-01-31", macs: 3, new: 1, versions: { "1.0.0": 2, "1.0.1": 1 } },
];

// Cloudflare and GitHub, played by this function. Anything else fails, so a test never asks the real ones.
const namespaces = [{ id: "n1", script: "yawn-counter", class: "Counts", preview: {} }, { id: "n2", script: "other", class: "Counts" }, { id: "n3", script: "yawn-counter", class: "Counts" }];
const releases = [{ tag_name: "v1.0.1", assets: [{ name: "Yawn-1.0.1.zip", download_count: 2 }] }, { tag_name: "v1.0.0", assets: [
  { name: "Yawn-1.0.0.zip", download_count: 12 }, { name: "Yawn-1.0.0.zip.sha256", download_count: 1 }, { name: "install.sh", download_count: 7 }, { name: "appcast.xml", download_count: 900 }] }];
const gitHub = { "https://api.github.com/repos/starlit-sh/yawn": () => Response.json({ stargazers_count: 3 }), "https://api.github.com/repos/starlit-sh/yawn/releases?per_page=100": () => Response.json(releases) };
const cloud = "https://api.cloudflare.com/client/v4", objects = `${cloud}/accounts/mine/workers/durable_objects/namespaces`;
const cloudflare = {
  [`${cloud}/accounts`]: () => Response.json({ result: [{ id: "empty" }, { id: "mine" }] }),
  [`${cloud}/accounts/empty/workers/durable_objects/namespaces?per_page=1000`]: () => Response.json({ result: [] }),
  [`${objects}?per_page=1000`]: () => Response.json({ result: namespaces }),
  [`${objects}/n3/export?durable_object_name=all&jurisdiction=none`]: () => new Response(zip),
};
let asked = [];
function online(answers) {
  asked = [];
  globalThis.fetch = async (address, init = {}) => {
    asked.push([init.method ?? "GET", address, init.headers?.Authorization]);
    if (!answers[address]) throw new TypeError("fetch failed");
    return answers[address]();
  };
}

test("the numbers, day by day, from Cloudflare's copy", async () => {
  online(cloudflare);
  assert.deepEqual(await fromCounter("made-up"), days);
  assert.deepEqual(asked, Object.keys(cloudflare).map((address) => ["GET", address, "Bearer made-up"]), "it only reads, and only from Cloudflare");
  online({ ...cloudflare, [`${objects}/n3/export?durable_object_name=all&jurisdiction=none`]: () => new Response(null, { status: 404 }) });
  assert.deepEqual(await fromCounter("made-up"), [], "before the first Mac");
});
test("what GitHub shows, without a login", async () => {
  online(gitHub);
  assert.deepEqual(await fromGitHub(), { stars: 3, downloads: { "v1.0.1/Yawn-1.0.1.zip": 2, "v1.0.0/Yawn-1.0.0.zip": 12, "v1.0.0/install.sh": 7 } });
  assert.deepEqual(asked.map(([, , login]) => login), [undefined, undefined]);
  for (const bad of [{}, { ...gitHub, "https://api.github.com/repos/starlit-sh/yawn": () => new Response("{}", { status: 403 }) }]) { online(bad); assert.equal(await fromGitHub(), null); }
});
test("if it can't get the numbers, it says why and shows the last ones", async () => {
  const exported = `${objects}/n3/export?durable_object_name=all&jurisdiction=none`, home = path.join(temporary, "last");
  const half = path.join(temporary, "half");
  fs.cpSync(folder, half, { recursive: true });
  fs.writeFileSync(path.join(half, "INCOMPLETE.txt"), "");
  const bad = {
    "can't be reached": {}, "refused this login": { ...cloudflare, [`${cloud}/accounts`]: () => new Response("{}", { status: 403 }) }, "answered 429": { ...cloudflare, [exported]: () => new Response(null, { status: 429 }) },
    "isn't complete": { ...cloudflare, [exported]: () => new Response(pack(half)) }, "can't be read": { ...cloudflare, [exported]: () => new Response(zip.subarray(0, 5000)) },
    "no worker called": { ...cloudflare, [`${objects}?per_page=1000`]: () => Response.json({ result: [] }) },
  };
  for (const [why, answers] of Object.entries(bad)) { online(answers); await assert.rejects(latest(home, fromCounter("made-up"), null), (error) => error.message.includes(why) && error.message.includes("no numbers from an earlier time")); }
  online(cloudflare);
  const good = await latest(home, fromCounter("made-up"), null);
  assert.deepEqual([good.days, good.problem], [days, undefined]);
  for (const [why, answers] of Object.entries(bad)) {
    online(answers);
    const { problem, ...old } = await latest(home, fromCounter("made-up"), null);
    assert.deepEqual(old, good);
    assert.ok(problem.includes(why), problem);
  }
  assert.deepEqual(fs.readdirSync(os.tmpdir()).filter((name) => name.startsWith("yawn-numbers-")), [], "no copy is left behind");
});
test("GitHub's last answer of each day stays", async () => {
  const home = path.join(temporary, "history"), file = path.join(home, "numbers.json"), today = new Date().toISOString().slice(0, 10), github = (stars) => ({ stars, downloads: { "v1.0.0/Yawn-1.0.0.zip": stars * 10 } });
  await latest(home, Promise.resolve(days), github(1));
  fs.writeFileSync(file, fs.readFileSync(file, "utf8").replaceAll(today, "2020-01-01"));
  for (const answer of [github(2), github(3), null]) await latest(home, Promise.resolve(days), answer);
  const { history, ...now } = await latest(home, Promise.resolve(days), null);
  assert.deepEqual([history, now.github], [{ "2020-01-01": github(1), [today]: github(3) }, null]);
  assert.match(text({ ...now, history }), /^2020-01-01 +10 +1$/m);
});
test("the page has the numbers in it and can't ask anybody for anything", () => {
  const numbers = { at: Date.parse("2030-01-31T12:00:00Z"), days: [{ ...days[0], versions: { "</script>": 1 } }], github: null }, html = page(numbers);
  const [, saved] = /\nconst saved = (.*);\n/.exec(html);
  assert.deepEqual(JSON.parse(saved), { at: numbers.at, days: numbers.days, downloads: null });
  assert.equal(html.match(/<\/script>/g).length, 1);
  assert.match(html, /<meta http-equiv="Content-Security-Policy" content="default-src 'none';/);
  assert.doesNotMatch(html, /fetch\(|localStorage|https?:\/\/(?!www\.w3\.org\/2000\/svg)/);
});
test("the numbers as text", () => {
  const words = text({ at: Date.parse("2030-01-31T12:00:00Z"), days, github: { stars: 3, downloads: { "v1.0.0/Yawn-1.0.0.zip": 12, "v1.0.0/install.sh": 7 } } });
  for (const line of ["Macs set up with Yawn: 6, 1 of them that day", "Macs that used it: 3 that day, 0 the day before", "GitHub: 12 downloads with updates, 7 of install.sh, 3 stars", "2030-01-31     3     1  1.0.0: 2, 1.0.1: 1"]) assert.ok(words.split("\n").includes(line), words);
});
test("the command: text or a page, and the login is in nothing it writes", { skip: process.platform !== "darwin" && "needs macOS" }, () => {
  const home = path.join(temporary, "home"), bin = path.join(temporary, "bin"), login = "made-up-login-1234567890", say = (value) => JSON.stringify(value);
  fs.mkdirSync(home); fs.mkdirSync(bin);
  fs.writeFileSync(path.join(bin, "open"), `#!/bin/sh\necho "opened $1"\nprintf %s "$1" > "${home}/opened"\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(temporary, "copy.zip"), zip);
  // In place of the internet.
  fs.writeFileSync(path.join(temporary, "internet.mjs"), `import fs from "node:fs"; globalThis.fetch = async (address, init) => {
    if (process.env.OFFLINE) throw new TypeError("fetch failed");
    if (address.startsWith("${cloud}") !== (init.headers.Authorization === "Bearer ${login}")) throw new Error("the login went to the wrong place");
    if (address.includes("/export?")) return new Response(fs.readFileSync(${say(path.join(temporary, "copy.zip"))}));
    if (address.endsWith("/accounts")) return Response.json({ result: [{ id: "mine" }] });
    if (address.endsWith("per_page=1000")) return Response.json({ result: ${say(namespaces)} });
    return Response.json(address.includes("/releases") ? ${say(releases)} : { stargazers_count: 3 }); };`);
  const start = (args, env) => spawnSync(root + "counter/show-numbers.command", args, { encoding: "utf8", env: { HOME: home, PATH: `${bin}:${process.env.PATH}`, CLOUDFLARE_API_TOKEN: login, NODE_OPTIONS: `--import=${pathToFileURL(path.join(temporary, "internet.mjs"))}`, ...env } });
  const none = start(["--text"], { OFFLINE: "1" });
  assert.deepEqual([none.status, none.stdout], [1, ""], none.stderr);
  const words = start(["--text"]);
  assert.equal(words.status, 0, words.stderr);
  assert.match(words.stdout, /^Macs set up with Yawn: 6, /m);
  assert.ok(!fs.existsSync(path.join(home, "opened")), "text opens nothing");
  const shown = start([]);
  assert.equal(shown.status, 0, shown.stderr);
  const file = fs.readFileSync(path.join(home, "opened"), "utf8");
  assert.match(fs.readFileSync(file, "utf8"), /"day":"2030-01-31","macs":3/);
  assert.deepEqual([fs.statSync(file).mode & 0o777, fs.statSync(path.dirname(file)).mode & 0o777], [0o600, 0o700]);
  const offline = start(["--text"], { OFFLINE: "1" });
  assert.equal(offline.stdout, words.stdout.replace(/^Numbers from .*/, /^Numbers from .*/.exec(offline.stdout)[0]));
  assert.match(offline.stderr, /can't be reached.*from the last time/);
  const written = fs.readdirSync(home, { recursive: true }).map((name) => path.join(home, name)).filter((name) => fs.statSync(name).isFile());
  for (const name of written) assert.ok(!fs.readFileSync(name, "utf8").includes(login), name);
  for (const { stdout, stderr } of [none, words, shown, offline]) assert.ok(!(stdout + stderr).includes(login));
});
