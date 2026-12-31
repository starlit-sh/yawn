#!/usr/bin/env node
// Is a server up, and does a press reach a Mac through it?
//
//   node check.mjs https://<server>
//
// It plays both the Mac and the iPhone, with keys made up for this one run. It reaches nobody's real Mac.
import crypto from "node:crypto";
import { pathToFileURL } from "node:url";
import { connect } from "./ws.mjs";
import { proof, replyText, requestText } from "./src/protocol.js";

const LIMIT = 10_000;
const PHONE = { "User-Agent": "Yawn", "Accept-Language": "*" }; // what Wake Mac says, see iphone/make-shortcuts.py

// Returns one { what, ok, detail } for each step.
export async function check(server) {
  const random = (size = 32) => crypto.randomBytes(size).toString("hex");
  const key = random(), pass = random();
  const ask = async (path, { body, authorization = `Bearer ${pass}` } = {}) => {
    const answer = await fetch(new URL(path, server), {
      method: body ? "POST" : "GET", body, redirect: "error", signal: AbortSignal.timeout(LIMIT),
      headers: { ...(authorization && { authorization }), ...PHONE },
    });
    const text = await answer.text();
    let json;
    try { json = JSON.parse(text); } catch { /* a page, for example from Cloudflare itself */ }
    return { status: answer.status, text, json, headers: answer.headers };
  };
  const press = async () => {
    const m = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: random(16), lane: "main" };
    return [m, await ask("/send", { body: JSON.stringify({ ...m, proof: await proof(key, requestText(m)) }) })];
  };

  const results = [];
  const step = async (what, work) => {
    try { results.push({ what, ok: true, detail: await work() }); } catch (error) {
      results.push({ what, ok: false, detail: [error.message, error.cause?.code].filter(Boolean).join(" ") });
    }
  };
  const expect = (answer, status, error) => {
    if (answer.status !== status || answer.json?.error !== error) throw new Error(`answered ${answer.status} ${answer.json?.error ?? answer.text.slice(0, 60)}`);
  };

  await step("The server answers", async () => {
    const { status, text } = await ask("/", { authorization: null });
    if (status !== 200 || !text.startsWith("Yawn relay\n")) throw new Error(`answered ${status} ${text.slice(0, 60)}`);
  });
  await step("Without a key it refuses", async () => expect(await ask("/send", { body: "{}", authorization: null }), 401, "unauthorized"));
  await step("Test mode is off", async () => expect(await ask("/time"), 404, "not_found"));
  await step("Agents find the sign-in, and can't wake without it", async () => {
    const { origin } = new URL(server), about = await ask("/.well-known/oauth-authorization-server", { authorization: null });
    expect(about, 200, undefined);
    if (about.json?.issuer !== origin || about.json.yawn_agents !== 1) throw new Error(`it says that it is ${about.json?.issuer}`);
    for (const path of ["/mcp", `/mcp/${random(16)}`]) {
      const wake = await ask(path, { body: "{}", authorization: null });
      expect(wake, 401, "unauthorized");
      if (!wake.headers.get("WWW-Authenticate")?.includes(`"${origin}/.well-known/oauth-protected-resource${path}"`)) throw new Error("it doesn't say where to sign in");
    }
  });
  await step("ChatGPT can sign in with both of its return addresses, and nobody with a similar one", async () => {
    const own = `https://chatgpt.com/connector/oauth/${random(6)}`, register = (back) => ask("/register", { body: JSON.stringify({ redirect_uris: [back] }), authorization: null });
    for (const back of ["https://chatgpt.com/connector_platform_oauth_redirect", own]) {
      const answer = await register(back);
      expect(answer, 201, undefined);
      if (answer.json?.client_id !== "yawn-chatgpt" || String(answer.json.redirect_uris) !== back) throw new Error("it takes it for somebody else's");
    }
    for (const back of [`${own}/x`, `${own}?x`, own.replace("chatgpt.com", "chatgpt.com.example.com")]) expect(await register(back), 400, "invalid_redirect_uri");
  });
  await step("It says so when the Mac isn't connected", async () => expect((await press())[1], 503, "mac_not_connected"));
  await step("A press reaches the Mac, and the answer the iPhone", async () => {
    const url = new URL("/mac?lane=main", server);
    url.protocol = url.protocol.replace("http", "ws");
    let link, timer;
    try {
      await new Promise((done, failed) => {
        timer = setTimeout(() => failed(new Error("the Mac couldn't connect")), LIMIT);
        link = connect(url.href, {
          headers: { Authorization: `Bearer ${pass}` },
          onOpen: done,
          onClose: (why) => failed(new Error(`the Mac couldn't connect: ${why}`)),
          onText: async (text) => {
            const m = JSON.parse(text), body = '{"awake":true}';
            if (m.proof === await proof(key, requestText(m))) link.send(JSON.stringify({ t: "reply", nonce: m.nonce, body, proof: await proof(key, replyText(m.nonce, body)) }));
          },
        });
      });
      const began = Date.now();
      const [m, answer] = await press();
      expect(answer, 200, undefined);
      if (answer.json.reply?.proof !== await proof(key, replyText(m.nonce, answer.json.reply?.body))) throw new Error("the answer was changed on the way");
      return `${Date.now() - began} ms`;
    } finally {
      clearTimeout(timer);
      link?.close();
    }
  });
  return results;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  if (!process.argv[2]) {
    console.error("Which server? node check.mjs https://<server>");
    process.exit(2);
  }
  const results = await check(process.argv[2]);
  for (const { what, ok, detail } of results) console.log(`${ok ? "ok   " : "WRONG"}  ${what}${detail ? ` (${detail})` : ""}`);
  process.exit(results.every((r) => r.ok) ? 0 : 1);
}
