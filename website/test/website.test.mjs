// node --test website/test/    (Cloudflare's own server for such files, on this Mac only, with a copy of the website)
import test, { after, before } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const site = fileURLToPath(new URL("..", import.meta.url));
const wrangler = path.join(site, "../relay/node_modules/.bin/wrangler");
const finished = fs.readFileSync(path.join(site, "../scripts/install.sh"), "utf8").replace("@VERSION@", "9.9.9").replace("@SHA256@", "a".repeat(64));
let lab, server, url;
if (!fs.existsSync(wrangler)) {
  console.error("These tests need Cloudflare's server. Run `npm ci` in relay/ first.");
  process.exit(1);
}

before(async () => {
  lab = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-website-"));
  fs.cpSync(path.join(site, "public"), path.join(lab, "public"), { recursive: true });
  fs.copyFileSync(path.join(site, "wrangler.jsonc"), path.join(lab, "wrangler.jsonc"));
  fs.writeFileSync(path.join(lab, "public/install"), finished);
  server = spawn(wrangler, ["dev", "--ip", "127.0.0.1", "--port", "0"], { cwd: lab,
    env: { ...process.env, CI: "1", WRANGLER_SEND_METRICS: "false", WRANGLER_HIDE_BANNER: "true", CLOUDFLARE_CF_FETCH_ENABLED: "false", WRANGLER_LOG_PATH: lab } });
  let said = "";
  url = await new Promise((done, fail) => {
    for (const stream of [server.stdout, server.stderr]) stream.on("data", (data) => {
      const at = /Ready on (http:\/\/127\.0\.0\.1:\d+)/.exec(said += data);
      if (at) done(at[1]);
    });
    server.on("exit", () => fail(new Error(said)));
  });
}, { timeout: 60_000 });
after(async () => {
  if (server?.exitCode === null) await new Promise((done) => { server.on("exit", done); server.kill(); });
  fs.rmSync(lab, { recursive: true, force: true });
});

test("the page and a plain 404, both with the security headers", async () => {
  for (const [at, status] of [["/", 200], ["/nope", 404], ["/_headers", 404], ["/install", 200], ["/icon.png", 200], ["/pictures/menu.png", 200], ["/pictures/logo-dots.svg", 200]]) {
    const r = await fetch(url + at);
    assert.equal(r.status, status, at);
    const policy = r.headers.get("content-security-policy");
    assert.match(policy, /^default-src 'none';/);
    assert.doesNotMatch(policy, /https?:|\*/);          // nothing from other servers
    assert.equal(r.headers.get("x-content-type-options"), "nosniff");
    assert.match(r.headers.get("cache-control"), /^public, max-age=0, must-revalidate, no-transform$/);
    assert.equal(r.headers.get("set-cookie"), null);
  }
});
const page = async () => (await fetch(url + "/")).text();
const attribute = (tag, name) => new RegExp(` ${name}="([^"]*)"`).exec(tag)?.[1];
test("every picture is there, in the size that the page says", async () => {
  const html = await page(), used = new Set();
  for (const [tag, kind] of html.matchAll(/<(img|source) [^>]*>/g)) {
    const at = attribute(tag, kind === "img" ? "src" : "srcset");
    used.add(at);
    const r = await fetch(`${url}/${at}`);
    assert.equal(r.status, 200, at);
    const width = Number(attribute(tag, "width")), height = Number(attribute(tag, "height"));
    assert.ok(width && height, tag);
    if (at.endsWith(".svg")) { assert.equal(r.headers.get("content-type"), "image/svg+xml"); continue; }
    assert.equal(r.headers.get("content-type"), "image/png");
    const file = Buffer.from(await r.arrayBuffer());
    assert.deepEqual([file.readUInt32BE(16), file.readUInt32BE(20)], [width, height], at);
    assert.ok(file.length < 100_000, `${at} is large`);
  }
  for (const [, at] of html.matchAll(/url\((pictures\/[^)]*)\)/g)) {
    used.add(at);
    assert.equal((await fetch(`${url}/${at}`)).status, 200, at);
  }
  assert.deepEqual(fs.readdirSync(path.join(site, "public/pictures")).map((name) => `pictures/${name}`).sort(), [...used].sort());
});
test("each picture of Yawn has words, and drawings for phones and dark mode", async () => {
  const html = await page(), pictures = [...html.matchAll(/<picture>[^]*?<\/picture>/g)].map(([all]) => all);
  assert.equal(pictures.length, 4);
  for (const all of pictures) {
    const name = /src="pictures\/(.*)\.png"/.exec(all)[1];
    assert.ok(attribute(/<img [^>]*>/.exec(all)[0], "alt").length > 40, name);
    assert.deepEqual([...all.matchAll(/<source [^>]*>/g)].map(([tag]) => [attribute(tag, "media"), attribute(tag, "srcset")]), [
      ["(max-width: 640px) and (prefers-color-scheme: dark)", `pictures/${name}-phone-dark.png`],
      ["(max-width: 640px)", `pictures/${name}-phone.png`],
      ["(prefers-color-scheme: dark)", `pictures/${name}-dark.png`],
    ]);
  }
  for (const [tag] of html.matchAll(/<img [^>]*logo-[^>]*>/g)) assert.equal(attribute(tag, "alt"), "", tag);     // its name stands beside it
});
test("the page loads nothing from other servers", async () => {
  const html = await page();
  assert.deepEqual([...new Set([...html.matchAll(/https?:\/\/[^"'\s<)]*/g)].map(([at]) => at))].sort(), ["http://www.w3.org/2000/svg", "https://getyawn.dev/install",
    "https://github.com/starlit-sh/yawn", "https://github.com/starlit-sh/yawn/releases/latest", "https://starlit.sh"]);
  for (const [, at] of html.matchAll(/ (?:src|srcset)="([^"]*)"/g)) assert.match(at, /^pictures\/[\w-]+\.(png|svg)$/);
});
test("an agent's name goes with its lines", async () => {
  const html = await page();
  for (const name of ["Dots", "Grok Bot", "Duet", "Codex", "Grok Build", "Antigravity", "OpenCode", "T3 Code", "Orca"]) {
    const is = (line) => line.replaceAll("&nbsp;", " ").replace(/ alt="[^"]*"/, "").includes(name);
    const lines = html.split("\n").filter(is);
    assert.ok(lines.length >= 1 && lines.length <= 2, name);
    for (const line of lines) assert.match(line, /^ *<(span|li)><img [^>]*>[^<]*<\/\1>$/, name);    // the whole element, so the line can go
  }
});
test("a phone gets GitHub instead of the install line", async () => {
  const html = await page();
  const rule = /\n@media \(max-width: 400px\), \(hover: none\) and \(pointer: coarse\) \{([^]*?)\n\}/.exec(html)[1];
  assert.match(rule, /header a, \.install, \.get \.download \{ display: none \}/);
  assert.match(rule, /\.get \.github \{ display: block;/);
  assert.match(html, /<noscript><style>button \{ display: none \}<\/style><\/noscript>/);
});
test("Copy copies the install line, or marks it", async () => {
  const html = await page(), script = /<script>([^]*?)<\/script>/.exec(html)[1];
  const line = { textContent: /<code>(.*?)<\/code>/.exec(html)[1].replace(/<[^>]*>/g, "") };
  assert.equal(line.textContent, "curl -fsSL https://getyawn.dev/install | bash");
  for (const allowed of [true, false]) {
    let press, copied, marked;
    const button = { textContent: "Copy", addEventListener: (_, job) => { press = job; } }, later = [];
    Function("document", "navigator", "getSelection", "setTimeout", "clearTimeout", script)(
      { querySelector: (name) => ({ button, code: line })[name] },
      { clipboard: { writeText: async (text) => { if (!allowed) throw new Error(); copied = text; } } },
      () => ({ selectAllChildren: (element) => { marked = element; } }), (job) => later.push(job), () => {});
    await press();
    assert.deepEqual([copied, marked, button.textContent], allowed ? [line.textContent, undefined, "Copied"] : [undefined, line, "Copy"]);
    later.forEach((job) => job());
    assert.equal(button.textContent, "Copy");
  }
});
test("the install line gets the whole script, with and without -L", () => {
  for (const flags of ["-fsSL", "-fsS"]) {
    const r = spawnSync("curl", [flags, url + "/install"], { encoding: "utf8" });
    assert.equal(r.status, 0);
    assert.equal(r.stdout, finished);
  }
  const type = spawnSync("curl", ["-fsSo", "/dev/null", "-w", "%{content_type}", url + "/install"], { encoding: "utf8" });
  assert.equal(type.stdout, "text/plain; charset=utf-8");
});
test("before the first release the install line runs nothing", () => {
  const r = spawnSync("bash", ["-c", `set -o pipefail; curl -fsSL ${url}/not-there-yet | bash`], { encoding: "utf8" });
  assert.equal(r.status, 22);
  assert.equal(r.stdout, "");
});
test("a script that goes online is a finished one", { skip: !fs.existsSync(path.join(site, "public/install")) && "no release yet" }, () => {
  const file = path.join(site, "public/install");
  const text = fs.readFileSync(file, "utf8");
  assert.match(text, /^version=\d+\.\d+(\.\d+)?$/m);
  assert.match(text, /^checksum=[0-9a-f]{64}$/m);
  assert.equal(spawnSync("bash", ["-n", file]).status, 0);
});
test("check-install.sh notices a changed script and a missing release", () => {
  const bin = path.join(lab, "bin");
  fs.mkdirSync(bin);
  // Stands in for curl, so nothing leaves this Mac: gives out the files `release` and `website`.
  fs.writeFileSync(path.join(bin, "curl"), `#!/bin/bash
while [ "$1" != -o ]; do shift; done
case $3 in https://github.com/starlit-sh/yawn/releases/latest/download/install.sh) from=release;; https://getyawn.dev/install) from=website;; *) exit 9;; esac
cp "${lab}/$from" "$2" 2>/dev/null || exit 22
`, { mode: 0o755 });
  const check = (...args) => spawnSync(path.join(site, "check-install.sh"), args, { encoding: "utf8", env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  assert.equal(check().status, 2);                      // nothing there: never "the same"
  fs.writeFileSync(path.join(lab, "release"), finished);
  assert.equal(check().status, 2);
  fs.writeFileSync(path.join(lab, "website"), finished);
  assert.equal(check().status, 0);
  fs.writeFileSync(path.join(lab, "website"), finished + "echo more\n");
  const changed = check();
  assert.equal(changed.status, 1);
  assert.match(changed.stdout, /^NOT the same[^]*> echo more/);
  assert.equal(check(path.join(lab, "release")).status, 0);
  assert.equal(check(path.join(lab, "website")).status, 1);
});

test("www.getyawn.dev leads to the same page on getyawn.dev", async () => {
  const { default: www } = await import("../www/redirect.js");
  for (const [from, to] of [["https://www.getyawn.dev/", "https://getyawn.dev/"], ["http://www.getyawn.dev/install?a=b", "https://getyawn.dev/install?a=b"]]) {
    const answer = www.fetch(new Request(from));
    assert.equal(answer.status, 301);
    assert.equal(answer.headers.get("location"), to);
  }
});
