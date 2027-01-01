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

const page = async () => (await fetch(url + "/")).text();
const attribute = (tag, name) => new RegExp(` ${name}="([^"]*)"`).exec(tag)?.[1];
const works = (html) => [...html.matchAll(/<li><svg [^\n]* href="#(\w+)" x=[^\n]*<\/svg>([^<]+)<\/li>/g)].map(([, id, name]) => [id, name]);

test("every address has the security headers, and what isn't there gets the page that says so", async () => {
  const [logo] = fs.readdirSync(path.join(site, "public/pictures"));
  for (const [at, status] of [["/", 200], ["/nope", 404], ["/a/b/nope", 404], ["/_headers", 404], ["/install", 200], ["/icon.png", 200], ["/icon.svg", 200], [`/pictures/${logo}`, 200]]) {
    const r = await fetch(url + at);
    assert.equal(r.status, status, at);
    const policy = r.headers.get("content-security-policy");
    assert.match(policy, /^default-src 'none';/);
    assert.doesNotMatch(policy, /https?:|data:|\*/);          // nothing from other servers
    assert.equal(r.headers.get("x-content-type-options"), "nosniff");
    assert.match(r.headers.get("cache-control"), /^public, max-age=0, must-revalidate, no-transform$/);
    assert.equal(r.headers.get("set-cookie"), null);
    if (status === 404) {
      const html = await r.text();
      assert.match(html, /<h1>Page not found<\/h1>\n<a href="\/">/);
      for (const [, to] of html.matchAll(/ (?:href|src)="([^"]*)"/g)) assert.match(to, /^[/#]/, "it has to work in a folder too");
    }
  }
});
test("every picture is there, small, and used", async () => {
  const html = await page(), used = new Set([...html.matchAll(/"(pictures\/[^"]*)"/g)].map(([, at]) => at));
  let all = Buffer.byteLength(html);
  for (const at of used) {
    const r = await fetch(`${url}/${at}`), file = Buffer.from(await r.arrayBuffer());
    assert.equal(r.status, 200, at);
    assert.equal(r.headers.get("content-type"), "image/webp");
    assert.deepEqual([file.toString("latin1", 0, 4), file.toString("latin1", 8, 12)], ["RIFF", "WEBP"]);
    assert.ok(file.length < 40_000, `${at} is large`);
    all += file.length;
  }
  assert.ok(all < 200_000, `${all} bytes`);
  assert.deepEqual(fs.readdirSync(path.join(site, "public/pictures")).map((name) => `pictures/${name}`).sort(), [...used].sort());
});
test("the page loads nothing from other servers", async () => {
  const html = await page();
  assert.deepEqual([...new Set([...html.matchAll(/https?:\/\/[^"'\s<)]*/g)].map(([at]) => at))].sort(), ["https://getyawn.dev", "https://getyawn.dev/", "https://getyawn.dev/install", "https://getyawn.dev/preview.png",
    "https://github.com/starlit-sh/yawn", "https://github.com/starlit-sh/yawn/releases/latest", "https://starlit.sh"]);
  for (const [tag] of html.matchAll(/<(?:image|img|link|script|source|use)[^>]*>/g)) {
    if (tag.includes('rel="canonical"') || tag === "<script>") continue;
    assert.match(attribute(tag, "href"), /^(#[\w-]+|pictures\/logo-\w+\.webp|icon\.(svg|png))$/, tag);
  }
  assert.doesNotMatch(html, /url\((?!#)|@import|@font-face/);
});
test("search engines and shared links get the page's own words", async () => {
  const html = await page(), text = /<p>(Yawn is a Mac app [^<]*)<\/p>/.exec(html)[1];
  assert.match(html, /<title>Yawn wakes up your closed MacBook<\/title>/);
  assert.equal(attribute(/<meta name="description"[^>]*>/.exec(html)[0], "content"), `${text} Free and open source.`);
  assert.match(html, /<link rel="canonical" href="https:\/\/getyawn\.dev\/">/);
  assert.ok(html.includes('<meta property="og:image" content="https://getyawn.dev/preview.png">'));
  const file = Buffer.from(await (await fetch(url + "/preview.png")).arrayBuffer());
  assert.deepEqual([file.readUInt32BE(16), file.readUInt32BE(20)], [1200, 630]);
  assert.ok(file.length < 1_000_000);
});
test("the page names the chip that the install script asks for", async () => {
  assert.match(fs.readFileSync(path.join(site, "public/install"), "utf8"), /It needs a Mac with Apple silicon \(M1 or newer\)/);
  assert.match(await page(), /M1 chip or newer/);
});
test("an agent has a sticker, a logo and a name, or none of them", async () => {
  const html = await page(), list = works(html), names = Object.fromEntries(list);
  for (const id of ["claude", "codex", "grokbuild", "antigravity"]) assert.ok(names[id], id);
  assert.deepEqual([...html.matchAll(/class="sticker" data-name="(\w+)"/g)].map(([, id]) => id).sort(), Object.keys(names).sort());
  assert.deepEqual([...html.matchAll(/<symbol id="(\w+)"/g)].map(([, id]) => id).sort(), [...Object.keys(names), "chatgpt"].sort());     // ChatGPT is on the iPhone
  const rest = html.replace(/<li><svg [^\n]*<\/li>/g, "");
  for (const name of ["Dots", "Grok Bot", "Duet", "Codex", "Grok Build", "Antigravity", "OpenCode", "T3 Code", "Orca"]) assert.ok(!rest.includes(name), `${name} is named outside "Works with"`);
  const waker = /"ring (\w+)": \[\[8,/.exec(html)?.[1];       // the cloud agent that wakes the Mac
  assert.equal(Boolean(waker), ["dots", "grokbot", "duet"].some((id) => names[id]));
  if (waker) assert.ok(names[waker]);
  assert.equal(html.includes("or when your agents need it"), Boolean(waker));
  assert.equal(html.includes("Your agents can wake it up too"), Boolean(waker));
});
test("the drawing is whole", async () => {
  const html = await page(), ids = [...html.matchAll(/ id="([^"]*)"/g)].map(([, id]) => id);
  assert.equal(new Set(ids).size, ids.length);
  for (const [, id] of html.matchAll(/href="#([^"]*)"/g)) assert.ok(ids.includes(id), id);
  for (const [, x, y, inside] of html.matchAll(/data-x="([^"]*)" data-y="([^"]*)" transform="([^"]*)"/g)) assert.equal(inside, `translate(${x} ${y})`);
});
test("a phone gets GitHub instead of the install line, a narrow window keeps it", async () => {
  const html = await page();
  const rule = /\n@media \(max-width: 400px\), \(hover: none\) and \(pointer: coarse\) \{([^]*?)\n\}/.exec(html)[1];
  assert.match(rule, /\.install, \.links \.download \{ display: none \}/);
  assert.equal(html.match(/\.install[^{}]*\{ display: none/g).length, 1);
});
test("on a phone the words come first, then the MacBook and its sentence, everything on the first screen", async () => {
  const html = await page(), at = ["<h1>", "<p>Yawn is a Mac app", '<div class="links">', '<svg class="scene"', '<div class="said">'].map((part) => html.indexOf(part));
  assert.deepEqual(at, [...at].sort((a, b) => a - b));
  assert.ok(at[0] > 0);
  assert.doesNotMatch(html, /[\s;{]order:/);         // nothing turns this around
  // The MacBook gets the height that is left. Heights as measured in WebKit: up to the button, and the sentence.
  const block = (rule) => { const from = html.indexOf(`\n@media ${rule} {`); assert.ok(from > 0, rule); return html.slice(from, html.indexOf("\n}", from)); };
  const rest = (rule) => Number(/--words: calc\(1\.88 \* clamp\(30px, 9\.3vw, 64px\) \+ var\(--more, 0px\) \+ (\d+)px\)/.exec(block(rule))[1]);
  assert.match(block("(max-width: 1080px)"), /width: clamp\(60%, \(100svh - var\(--words\)\) \* 390 \/ 330, 100%\);/);
  const touch = rest("(max-width: 400px), (hover: none) and (pointer: coarse)"), low = rest("(max-width: 600px) and (max-height: 600px)");
  const fifth = Number(/max-width: 386px\) and \(min-height: 601px\) \{ \.first \{ --more: (\d+)px/.exec(html)?.[1] ?? 0);       // the words need one more line there
  for (const [w, h, button, sentence, more = 0] of [[375, 629, 321, 67, fifth], [390, 664, 301, 70], [393, 659, 301, 70], [402, 681, 303, 72], [430, 740, 308, 73], [440, 763, 309, 62], [375, 553, 273, 67], [820, 1106, 324, 62]]) {
    const head = 1.88 * Math.min(64, Math.max(30, .093 * w)) + more, room = (h - head - (h <= 600 ? low : touch)) * 390 / 330, wide = Math.min(w, Math.max(.6 * w, room));
    assert.ok(button + wide * 330 / 390 + 8 + sentence <= h, `${w} x ${h}`);
    assert.ok(button < h * .52, `${w} x ${h}: the button is far down`);
  }
});
test("on a large screen the MacBook and its sentence stop growing with the first screen, or they meet", async () => {
  const html = await page(), most = Number(/\n\.first \{[^}]*max-height: (\d+)px/.exec(html)[1]);
  for (const at of [/\n\.scene \{[^}]*width: min\(57vw, (\d+)svh(?:, (\d+)px)?\)/, /\n\.said \{[^}]*width: min\(30\.5vw, (\d+)svh(?:, (\d+)px)?\)/]) {
    const [, share, width] = at.exec(html);
    assert.equal(Number(width), Math.round(most * share / 100));
  }
});
test("on a small MacBook the sentence is on the first screen from 600 pixels of height on", async () => {
  const low = /\n@media \(min-width: 1081px\) and \(max-height: 740px\) \{([^]*?)\n\}/.exec(await page())[1];
  assert.match(low, /\.first \{ min-height: 600px \}/);      // the sentence stands at its lower edge
});
test("without its script the page says everything and has no button that does nothing", async () => {
  const html = await page(), without = /<noscript><style>([^]*?)<\/style><\/noscript>/.exec(html)[1];
  assert.match(without, /\.copy \{ display: none \}/);
  assert.match(without, /\.said li \{ grid-area: auto; opacity: 1 \}/);
  const body = html.replace(/<script>[^]*<\/script>/, "");
  assert.match(body, /<li><h2>Open Claude or ChatGPT on your iPhone to wake it up<\/h2>/);
  for (const text of ["It stays awake while your agents are working, even with the lid closed", "It goes back to sleep when your agents are done"])
    assert.ok(body.includes(`>${text}<`), text);
});
test("keyboard and screen reader", async () => {
  const html = await page();
  assert.match(html, /<html lang="en">/);
  assert.equal(html.match(/<h1[ >]/g).length, 1);
  for (const [, tag, text] of html.matchAll(/<button([^>]*)>([^]*?)<\/button>/g)) assert.ok((attribute(tag, "aria-label") ?? text.replace(/<[^>]*>/g, "")).trim(), tag);
  assert.match(html, /<svg class="scene"[^>]* role="img" aria-label="[^"]{40,}">/);
  for (const [tag] of html.matchAll(/<svg [^>]*>/g)) assert.ok(/aria-hidden="true"|role="img"/.test(tag), tag);
  assert.match(html, /:focus-visible \{ outline: 3px solid var\(--ink\)/);
  assert.match(html, /\.install :focus-visible \{ outline-color: #fff/);     // black on black otherwise
  assert.doesNotMatch(html, /outline: (none|0)|user-scalable|maximum-scale|tabindex/);
});
test("every color and size that has a name is used", async () => {
  const html = await page();
  for (const name of new Set([...html.matchAll(/(--[\w-]+):/g)].map(([, name]) => name))) assert.ok(html.includes(`var(${name}`), name);
});
test("text can be read in light and dark", async () => {
  const html = await page(), [light, dark] = [/:root \{([^}]*)\}/, /prefers-color-scheme: dark\) \{\s*:root \{([^}]*)\}/].map((at) => Object.fromEntries([...at.exec(html)[1].matchAll(/--([\w-]+): (#\w+)/g)].map(([, k, v]) => [k, v])));
  const bright = (hex) => { const h = hex.length === 4 ? hex.replace(/\w/g, "$&$&") : hex; const [r, g, b] = [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).map((x) => x <= .04045 ? x / 12.92 : ((x + .055) / 1.055) ** 2.4); return .2126 * r + .7152 * g + .0722 * b; };
  const contrast = (a, b) => { const [x, y] = [bright(a), bright(b)].sort((p, q) => q - p); return (x + .05) / (y + .05); };
  for (const colours of [light, { ...light, ...dark }])
    for (const [text, on] of [[colours.ink, colours.page], [colours.soft, colours.page], [colours.ink, colours.quiet], ["#fff", colours.box], ["#000", colours.pink]]) assert.ok(contrast(text, on) >= 4.5, `${text} on ${on}`);
});

// The page and its script in a very small browser of our own: no layout, a clock that this test moves, a clipboard that isn't the real one.
function browser(html, { calm = false, mayCopy = true, share, touch = false } = {}) {
  const frames = new Map(), timers = [], script = /<script>([^]*?)<\/script>/.exec(html)[1];
  let watch, wrong = [], time = 0, id = 0, result = {};
  class Element {
    constructor(tag, at, parent) {
      this.tag = tag; this.at = at; this.parentNode = parent; this.children = []; this.text = ""; this.jobs = {};
      const set = (_, k, v) => { if (/NaN|undefined|Infinity/.test(String(v))) wrong.push(`${tag}.${at.class} ${String(k)}: ${v}`); _[k] = String(v); return true; };
      this.style = new Proxy({ setProperty: (k, v) => set(this.style, k, v) }, { set });
      this.dataset = Object.fromEntries(Object.entries(at).filter(([k]) => k.startsWith("data-")).map(([k, v]) => [k.slice(5), v]));
      this.classList = { add: (name) => { this.classes.push(name); }, toggle: (name, on) => { this.classes = this.classes.filter((c) => c !== name).concat(on ? name : []); } };
      this.classes = (at.class ?? "").split(" ");
    }
    get all() { return this.children.flatMap((e) => [e, ...e.all]); }
    get firstElementChild() { return this.children[0]; }
    get lastElementChild() { return this.children.at(-1); }
    get textContent() { return this.text; }
    set textContent(text) { this.text = text; }
    fits(one) { return one[0] === "." ? this.classes.includes(one.slice(1)) : this.tag === one; }
    querySelectorAll(words) { const [last, ...outer] = words.split(" ").reverse(); return this.all.filter((e) => { if (!e.fits(last)) return false; let up = e.parentNode; for (const one of outer) { while (up && !up.fits(one)) up = up.parentNode; if (!up) return false; } return true; }); }
    querySelector(words) { return this.querySelectorAll(words)[0] ?? null; }
    getAttribute(k) { return this.at[k] ?? null; }
    setAttribute(k, v) { if (/NaN|undefined/.test(v)) wrong.push(`${k}: ${v}`); this.at[k] = v; }
    removeAttribute(k) { delete this.at[k]; }
    addEventListener(what, job) { this.jobs[what] = job; }
    click() { return this.jobs.click({ target: this }); }
  }
  const root = new Element("html", {}), empty = /^(meta|link|br)$/;
  let here = root;
  for (const [, end, tag, rest, closed, text] of html.slice(html.indexOf("<body>")).replace(/<script>[^]*/, "").replace(/<!--[^]*?-->/g, "").matchAll(/<(\/?)([\w-]+)((?:\s+[\w:-]+="[^"]*")*)\s*(\/?)>|([^<]+)/g)) {
    if (text !== undefined) { for (let e = here; e; e = e.parentNode) e.text += text; continue; }
    if (end) { assert.equal(here.tag, tag); here = here.parentNode; continue; }
    const e = new Element(tag, Object.fromEntries([...rest.matchAll(/([\w:-]+)="([^"]*)"/g)].map(([, k, v]) => [k, v])), here);
    here.children.push(e);
    if (!closed && !empty.test(tag)) here = e;
  }
  const document = { querySelector: (w) => root.querySelector(w), querySelectorAll: (w) => root.querySelectorAll(w), documentElement: root };
  const less = { matches: calm, addEventListener(_, job) { less.changed = job; } }, media = (rule) => /reduce/.test(rule) ? less : { matches: touch };
  Function("document", "navigator", "getSelection", "setTimeout", "clearTimeout", "requestAnimationFrame", "matchMedia", "IntersectionObserver", "window", script)(
    document, { share, clipboard: { writeText: async (text) => { if (!mayCopy) throw new Error(); result.copied = text; } } }, () => ({ selectAllChildren: (e) => { result.marked = e; } }),
    (job) => timers.push(job), () => {}, (job) => { frames.set(++id, job); return id; }, media,
    class { constructor(job) { watch = job; } observe() {} }, undefined);
  return {
    $: (w) => root.querySelector(w), $$: (w) => root.querySelectorAll(w), root, result, wrong, timers, seen: (on) => watch([{ isIntersecting: on }]),
    lessMotion: (on) => { less.matches = on; less.changed(); },
    /** Lets it play. Gives back whether it still wants to. */
    play(seconds, each) { for (let i = 0; i < seconds * 50; i++) { time += 20; const now = [...frames.values()]; frames.clear(); for (const job of now) job(time); each?.(); } return frames.size > 0; },
  };
}
test("Copy copies the install line, or marks it", async () => {
  for (const mayCopy of [true, false]) {
    const b = browser(await page(), { mayCopy }), button = b.$(".copy"), line = b.$("code");
    assert.equal(line.textContent, "curl -fsSL https://getyawn.dev/install | bash");
    await button.click();
    assert.deepEqual([b.result.copied, b.result.marked, button.textContent], mayCopy ? [line.textContent, undefined, "Copied"] : [undefined, line, "Copy"]);
    b.timers.forEach((job) => job());
    assert.equal(button.textContent, "Copy");
  }
});
test("the story plays all of its scenes, again and again", async () => {
  const b = browser(await page()), texts = b.$$(".said li"), dark = b.$(".dark"), shown = [];
  assert.equal(texts.length, 4);
  b.play(41, () => {
    const full = texts.findIndex((t) => Number(t.style.opacity) > .95);
    if (full >= 0 && shown.at(-1)?.scene !== full) shown.push({ scene: full, lid: [] });
    if (full >= 0) shown.at(-1).lid.push(dark.style.opacity);
  });
  const order = texts.map((_, i) => i), twice = shown.slice(0, 2 * order.length);
  assert.deepEqual(twice.map(({ scene }) => scene), [...order, ...order]);
  for (const { scene, lid } of twice) {
    if (scene === order.length - 1) assert.equal(lid.at(-1), "0.62", "it sleeps at the end");
    else assert.ok(lid.includes("0"), `it's awake in scene ${scene + 1}`);
    if (scene === order.length - 2) assert.ok(lid.every((v) => v === "0"), "it stays awake while agents work");
  }
  assert.deepEqual(b.wrong, []);
});
test("it stops when it isn't seen and for people who want less motion", async () => {
  const html = await page(), b = browser(html);
  assert.ok(b.play(2));
  b.seen(false);
  assert.ok(!b.play(1), "it plays although nobody sees it");
  b.seen(true);
  assert.ok(b.play(1));
  b.lessMotion(true);
  assert.ok(!b.play(4));
  b.lessMotion(false);
  assert.ok(b.play(1));

  const calm = browser(html, { calm: true });
  assert.ok(!calm.play(1));
  assert.deepEqual([calm.$(".said li").style.opacity, calm.$(".dark").style.opacity], ["1", "0"]);
  assert.deepEqual([...b.wrong, ...calm.wrong], []);
});
test("people who want less motion can read all four sentences", async () => {
  const html = await page(), all = (b) => b.$$(".said li").map((t) => t.style.opacity).join();
  const calm = browser(html, { calm: true });
  assert.equal(all(calm), "1,1,1,1");
  for (const app of calm.$$(".app")) { app.click(); calm.play(3); assert.equal(all(calm), "1,1,1,1"); }
  for (let at = .5; at < 20; at += .5) {
    const b = browser(html);
    b.play(at); b.lessMotion(true); b.play(3);
    assert.deepEqual([all(b), b.$(".dark").style.opacity], ["1,1,1,1", "0"], `stopped after ${at} s`);
  }
  // They stand below each other, not in one place, as without the script.
  const still = /<style media="\(prefers-reduced-motion: reduce\)">\n([^]*?)<\/style>/.exec(html)[1], without = /<noscript><style>\n([^]*?)<\/style>/.exec(html)[1];
  assert.equal(still, without.replace(/^\.(copy|install) .*\n/gm, ""));
});
test("a phone that can share sends the address to the Mac, everything else doesn't show the button", async () => {
  const html = await page(), sent = [], share = async (what) => { sent.push(what); throw new Error("the menu was closed"); };
  const shows = (b) => b.$(".links").classes.includes("sends");
  assert.match(html, /\n\.send \{\s*display: none;/);
  assert.match(html, /\n\.sends \.send \{ display: flex \}/);
  assert.deepEqual([{ share }, { touch: true }, {}].map((o) => shows(browser(html, o))), [false, false, false]);
  const b = browser(html, { share, touch: true });
  assert.ok(shows(b));
  assert.equal(b.$(".send").textContent.trim(), "Send to my Mac");
  await b.$(".send").click();
  assert.deepEqual(sent, [{ title: "Yawn", url: "https://getyawn.dev" }]);
});
test("opening an app on the iPhone wakes the MacBook", async () => {
  const b = browser(await page());
  assert.match(await page(), /\n\.finger, \.open, \.lock \{ pointer-events: none \}/, "something invisible lies on top of the apps");
  for (const app of b.$$(".app")) { b.play(.3); app.click(); b.play(1.6); assert.equal(b.$(".dark").style.opacity, "0"); }
});
test("the sticker that works belongs to the app that was opened, a cloud agent wakes the Mac, and then only agents on the Mac work", async () => {
  const b = browser(await page()), busy = () => b.$$(".sticker").filter((s) => Number(s.querySelector(".ring")?.style.opacity) > .5).map((s) => s.dataset.name), seen = [];
  b.play(40, () => { const now = busy().sort().join(); if (now !== seen.at(-1)) seen.push(now); });
  const both = ["grokbuild", "claude,grokbuild", "claude,codex,grokbuild", "claude,codex", "codex"];
  assert.deepEqual(seen, ["", "claude", "", "grokbot", "", ...both, "", "codex", "", "grokbot", "", ...both, ""]);
  for (const [i, sticker] of ["claude", "codex", "claude"].entries()) {
    const one = browser(await page()); one.play(.3); one.$$(".app")[i].click(); one.play(3.3);
    assert.equal(Number(one.$$(".sticker").find((s) => s.dataset.name === sticker).querySelector(".ring").style.opacity), 1, `app ${i + 1}`);
  }
});
test("only Yawn moves by itself, stickers stay where they are", async () => {
  const b = browser(await page()), bodies = b.$$(".sticker").filter((s) => s.dataset.name !== "yawn").map((s) => s.querySelector(".body")), seen = new Set();
  assert.ok(bodies.length >= 10);
  b.play(41, () => bodies.forEach((e) => seen.add(e.style.transform)));
  assert.deepEqual([...seen], ["translate(0px, 0px) rotate(0deg) scale(1)"]);
});
test("a sticker follows the mouse, also right after another one was let go and with less motion", async () => {
  const b = browser(await page(), { calm: true }), mouse = { pointerType: "mouse", button: 0, pointerId: 1, preventDefault() {} };
  for (const name of ["codex", "claude"]) {
    const { jobs, parentNode } = Object.assign(b.$$(".sticker").find((s) => s.dataset.name === name), { setPointerCapture() {}, removeEventListener() {} });
    Object.assign(parentNode, { append() {}, getScreenCTM: () => ({ inverse: () => ({ a: 1, b: 0, c: 0, d: 1 }) }) });
    jobs.pointerdown({ ...mouse, clientX: 0, clientY: 0 });
    b.timers.splice(0).forEach((job) => job());      // what the sticker before it left behind
    b.play(3);
    jobs.pointermove({ clientX: 50, clientY: 20 });
    b.play(.1);
    assert.match(b.$$(".sticker").find((s) => s.dataset.name === name).querySelector(".body").style.transform, /^translate\(50px, /, name);
    jobs.lostpointercapture();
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
