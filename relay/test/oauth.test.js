// The addresses that agents and their platforms use, with a pretend object behind them. The real one is in agents.test.js.
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { forAgents, INSTRUCTIONS, TOOL } from "../src/mcp.js";

const v = JSON.parse(fs.readFileSync(new URL("agent-vectors.json", import.meta.url)));
const { signIn: s, server: ORIGIN } = v;
const LOCAL = ["http://localhost:8787/callback", "http://127.0.0.1:8787/callback"];
const RETURNS = {
  claude: ["https://claude.ai/api/mcp/auth_callback"],
  chatgpt: ["https://chatgpt.com/connector_platform_oauth_redirect", "https://chatgpt.com/connector/oauth/KN_DKHFAYhYX"],
  grok: ["https://www.cursor.com/agents/mcp/oauth/callback", "https://www.cursor.com/bot/mcp/oauth/callback", "https://grok.com/connectors-oauth-exchange-code/"],
};

// `says` is what the object answers to a question and the Mac to a wake. `full` names the limits that are used up.
function server({ says = {}, wakes = "awake", full = [] } = {}) {
  const r = { counted: [], asked: [], woken: [] };
  const all = {
    address: "192.0.2.1",
    crowded: async (limit, key) => { r.counted.push(`${limit} ${key}`); return full.includes(limit); },
    ask: async (id, question) => { r.asked.push({ id, ...question }); return says; },
    wake: async (id, key) => { r.woken.push({ id, key }); return wakes; },
  };
  r.ask = async (path, init = {}) => {
    const request = new Request(new URL(path, ORIGIN), init), url = new URL(request.url);
    const answer = await forAgents(request.method, url.pathname)(request, url, all), text = await answer.text();
    assert.equal(answer.headers.get("Cache-Control"), "no-store");
    assert.equal(answer.headers.get("X-Content-Type-Options"), "nosniff");
    for (const [name] of answer.headers) assert.doesNotMatch(name, /^(access-control-|set-cookie)/i);
    if (answer.headers.get("Content-Type") === "application/json") return { status: answer.status, headers: answer.headers, body: JSON.parse(text) };
    return { status: answer.status, headers: answer.headers, text };
  };
  r.form = (fields, type = "application/x-www-form-urlencoded") => r.ask("/token", { method: "POST", headers: { "Content-Type": type }, body: typeof fields === "string" ? fields : new URLSearchParams(fields).toString() });
  r.register = (body) => r.ask("/register", { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) });
  r.mcp = (message, headers = {}) => r.ask("/mcp", { method: "POST", headers: { Authorization: v.wake.authorization, "Content-Type": "application/json", ...headers }, body: typeof message === "string" ? message : JSON.stringify(message) });
  return r;
}
const change = (text, more) => {
  const fields = new URLSearchParams(text);
  for (const [name, value] of Object.entries(more)) if (value === undefined) fields.delete(name); else fields.set(name, value);
  return fields;
};
const authorize = (more = {}, twice = {}) => {
  const url = new URL(s.authorize), fields = change(url.search, more);
  for (const [name, value] of Object.entries(twice)) fields.append(name, value);
  return `/authorize?${fields}`;
};

test("only these addresses belong to agents, with exactly this method and path", () => {
  const good = ["GET /.well-known/oauth-protected-resource/mcp", "GET /.well-known/oauth-protected-resource", "GET /.well-known/oauth-authorization-server", "POST /register", "GET /authorize", "POST /token", "GET /mcp", "POST /mcp", "DELETE /mcp"];
  for (const route of good) assert.equal(typeof forAgents(...route.split(" ")), "function", route);
  const other = ["GET /", "GET /mac", "POST /send", "GET /time", "POST /rounds", "GET /.well-known/openid-configuration", "GET /.well-known/oauth-authorization-server/mcp", "POST /authorize", "GET /token", "GET /register",
    "GET /mcp/", "POST /MCP", "GET //mcp", "GET /agent", "POST /agent", "GET /missed", "OPTIONS /token", "GET /constructor"];
  for (const route of other) assert.equal(forAgents(...route.split(" ")), undefined, route);
});

test("both descriptions say what the platforms need, and ask no object", async () => {
  const r = server();
  const tool = { resource: `${ORIGIN}/mcp`, authorization_servers: [ORIGIN], bearer_methods_supported: ["header"], scopes_supported: ["wake"], resource_name: "Wake Mac" };
  for (const path of ["/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"]) {
    const { status, body } = await r.ask(path);
    assert.deepEqual([status, body], [200, tool]);
  }
  const { status, body } = await r.ask("/.well-known/oauth-authorization-server?x=1", { headers: { Origin: "https://example.com" } });
  assert.deepEqual([status, body], [200, {
    issuer: ORIGIN, authorization_endpoint: `${ORIGIN}/authorize`, token_endpoint: `${ORIGIN}/token`, registration_endpoint: `${ORIGIN}/register`,
    response_types_supported: ["code"], response_modes_supported: ["query"], grant_types_supported: ["authorization_code", "refresh_token"],
    code_challenge_methods_supported: ["S256"], token_endpoint_auth_methods_supported: ["none"], scopes_supported: ["wake", "offline_access"],
    client_id_metadata_document_supported: true, authorization_response_iss_parameter_supported: true, yawn_agents: 1, yawn_ticket: 1,
  }]);
  assert.deepEqual([r.counted, r.asked, r.woken], [[], [], []]);
});

test("a platform that introduces itself gets a fixed name and its own addresses back", async () => {
  const r = server();
  for (const [platform, returns] of Object.entries(RETURNS)) {
    const { status, body } = await r.register({ redirect_uris: ["https://example.com/", ...LOCAL, ...returns, "https://other.example/x"], client_name: "<b>Claude</b>", client_uri: "http://192.168.0.1/" });
    assert.deepEqual([status, body], [201, { client_id: `yawn-${platform}`, redirect_uris: returns, token_endpoint_auth_method: "none", grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], scope: "wake offline_access" }]);
  }
  const mixed = await r.register({ redirect_uris: [...RETURNS.chatgpt, ...RETURNS.claude] });
  assert.deepEqual([mixed.body.client_id, mixed.body.redirect_uris], ["yawn-chatgpt", RETURNS.chatgpt]);
  assert.deepEqual(r.asked, []);
});
test("introductions without a known address are refused", async () => {
  const r = server();
  const said = async (body) => { const a = await r.register(body); return [a.status, a.body.error]; };
  for (const x of [LOCAL, ["https://claude.ai/api/mcp/auth_callback/"], ["https://claude.ai/api/mcp/auth_callback?x"], ["HTTPS://claude.ai/api/mcp/auth_callback"], ["https://claude.ai.example.com/api/mcp/auth_callback"], ["toString"]]) assert.deepEqual(await said({ redirect_uris: x }), [400, "invalid_redirect_uri"], String(x));
  for (const x of ["", "{", "null", "[]", "7", { redirect_uris: [] }, { redirect_uris: RETURNS.claude[0] }, { redirect_uris: [...RETURNS.claude, 7] }, { redirect_uris: Array(21).fill(RETURNS.claude[0]) }]) assert.deepEqual(await said(x), [400, "invalid_client_metadata"], JSON.stringify(x));
  assert.deepEqual(await said("x".repeat(16_384)), [400, "invalid_client_metadata"]);
  assert.deepEqual(await said("x".repeat(16_385)), [413, "invalid_request"]);
});

const linkOf = (text) => /<a href="([^"]*)">Open Yawn<\/a>/.exec(text)?.[1].replace(/&#(\d+);/g, (_, n) => String.fromCharCode(n));
test("the sign-in page opens Yawn with exactly this address, by itself and with its one plain link", async () => {
  const r = server(), { status, headers, text } = await r.ask(s.authorize);
  assert.equal(status, 200);
  assert.equal(linkOf(text), s.link);
  assert.equal(/<meta http-equiv="refresh" content="0;url=([^"]*)">/.exec(text)?.[1].replace(/&#(\d+);/g, (_, n) => String.fromCharCode(n)), s.link);
  assert.match(text, /<title>Wake Mac<\/title>.*<h1>Go on in Yawn<\/h1><p>Yawn on this Mac asks whether Claude may wake it\.<\/p>/s);
  assert.match(text, /Only go on if you just started this in Yawn on this Mac\. If somebody sent you this page, close it\./);
  assert.equal(text.match(/<a /g).length, 1);
  assert.doesNotMatch(text, /<script|<form|<input|<img|<iframe| on\w+=/i);
  assert.deepEqual(["Content-Type", "Referrer-Policy", "X-Frame-Options", "X-Robots-Tag", "Content-Security-Policy", "Location", "Refresh"].map((h) => headers.get(h)),
    ["text/html; charset=utf-8", "no-referrer", "DENY", "noindex", "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'", null, null]);
  assert.deepEqual([r.counted, r.asked], [["SIGN_INS_PER_ADDRESS 192.0.2.1"], []]);
});
test("the name on the page belongs to the return address, whatever the request calls itself", async () => {
  const names = { claude: "Claude", chatgpt: "ChatGPT", grok: "Grok Bot" };
  for (const [platform, returns] of Object.entries(RETURNS)) for (const redirect_uri of returns) {
    const { status, text } = await server().ask(authorize({ redirect_uri, client_id: "https://evil.example/Bank" }));
    assert.equal(status, 200);
    assert.ok(text.includes(`asks whether ${names[platform]} may wake it.`));
    assert.ok(text.includes("If somebody sent you this page, close it."));
    assert.doesNotMatch(text.replace(/<(a |meta http-equiv=)[^>]*>/g, ""), /Bank|evil/);
  }
});
test("ChatGPT may name its connector in the return address, and nothing like it gets through", async () => {
  const { right, wrong } = v.chatgptReturns;
  assert.ok(right.length >= 5 && wrong.length >= 25);
  for (const redirect_uri of right) {
    const { status, body } = await server().register({ redirect_uris: [redirect_uri] }), page = await server().ask(authorize({ redirect_uri }));
    assert.deepEqual([status, body.client_id, body.redirect_uris], [201, "yawn-chatgpt", [redirect_uri]]);
    assert.deepEqual([page.status, new URL(linkOf(page.text)).searchParams.get("return")], [200, redirect_uri]);
    // Also an error goes to this address and no other, and says who answers.
    const to = (await server().ask(authorize({ redirect_uri, response_type: "token" }))).headers.get("Location");
    assert.equal(to, `${redirect_uri}?error=unsupported_response_type&state=${encodeURIComponent(s.state)}&iss=${encodeURIComponent(ORIGIN)}`);
  }
  for (const redirect_uri of wrong) {
    const { status, body } = await server().register({ redirect_uris: [redirect_uri] });
    assert.deepEqual([status, body.error], [400, "invalid_redirect_uri"], redirect_uri);
    assert.deepEqual((await server().register({ redirect_uris: [redirect_uri, right[1]] })).body.redirect_uris, [right[1]], redirect_uri);
    for (const more of [{}, { response_type: "token" }]) {
      const page = await server().ask(authorize({ redirect_uri, ...more }));
      assert.deepEqual([page.status, page.headers.get("Location"), linkOf(page.text)], [400, null, undefined], redirect_uri);
    }
  }
  // Two at once are none.
  assert.equal((await server().ask(authorize({ redirect_uri: right[1] }, { redirect_uri: right[1] }))).status, 400);
});
test("nothing from the request can become part of the page", async () => {
  const nasty = `"'><script>alert(1)</script>&amp;&#39;`;
  const { status, text } = await server().ask(authorize({ state: nasty, client_id: nasty, scope: nasty, name: nasty }));
  assert.equal(status, 200);
  assert.doesNotMatch(text, /<script|alert\(1\)<|"'>/);
  const link = new URL(linkOf(text));
  assert.deepEqual([link.searchParams.get("state"), link.searchParams.get("client"), [...link.searchParams.keys()]], [nasty, nasty, ["v", "server", "return", "client", "challenge", "state"]]);
});
test("a sign-in for an unknown address never leads anywhere", async () => {
  const asks = [undefined, "", ...LOCAL, "https://example.com/", "https://claude.ai/api/mcp/auth_callback/", "https://claude.ai/api/mcp/auth_callback#x", "https://claude.ai@example.com/api/mcp/auth_callback", "javascript:alert(1)"].map((redirect_uri) => authorize({ redirect_uri }));
  for (const path of [...asks, authorize({}, { redirect_uri: s.return }), authorize({}, { redirect_uri: "https://example.com/" }), "/authorize"]) {
    const { status, headers, text } = await server().ask(path);
    assert.deepEqual([status, headers.get("Location")], [400, null], path);
    assert.match(text, /<h1>This didn't work<\/h1><p>Yawn doesn't know the app that sent you here\.<\/p>/);
    assert.doesNotMatch(text, /<a |http-equiv|example\.com|localhost/);
  }
});
test("any other fault goes back to the platform, with the reason", async () => {
  const back = async (more, twice) => {
    const { status, headers } = await server().ask(authorize(more, twice)), to = headers.get("Location");
    assert.equal(status, 303);
    assert.ok(to.startsWith(`${s.return}?`), to);
    const { error, state, iss, ...rest } = Object.fromEntries(new URL(to).searchParams);
    assert.deepEqual([iss, rest], [ORIGIN, {}]);
    return state === undefined ? `${error} without state` : state === s.state ? error : `${error} ${state}`;
  };
  assert.equal(await back({ response_type: "token" }), "unsupported_response_type");
  for (const resource of ["https://example.com/mcp", `${ORIGIN}/mcp/x`, `${ORIGIN}.example.com`, ORIGIN.replace("https", "http")]) assert.equal(await back({ resource }), "invalid_target");
  for (const more of [{ response_type: undefined }, { client_id: undefined }, { client_id: "" }, { client_id: "x".repeat(513) }, { client_id: "é" }, { code_challenge: undefined }, { code_challenge: "a".repeat(42) }, { code_challenge: "a".repeat(42) + "=" },
    { code_challenge_method: undefined }, { code_challenge_method: "plain" }]) assert.equal(await back(more), "invalid_request", JSON.stringify(more));
  for (const state of [undefined, "", "a\nb", "é", "x".repeat(2049)]) assert.equal(await back({ state }), "invalid_request without state");
  assert.equal(await back({}, { state: "other" }), "invalid_request without state");
  assert.equal(await back({}, { client_id: "other" }), "invalid_request");
  const { headers } = await server().ask(authorize({ response_type: "token" }));
  assert.equal(headers.get("Location"), s.refused.replace("access_denied", "unsupported_response_type"));
});
test("what is allowed at a sign-in stays allowed", async () => {
  for (const more of [{ resource: undefined }, { resource: ORIGIN }, { resource: `${ORIGIN}/` }, { resource: `${ORIGIN}/mcp/` }, { scope: undefined }, { foo: "bar" }, { state: "x".repeat(2048) }, { client_id: "yawn-claude" }]) assert.equal((await server().ask(authorize(more))).status, 200, JSON.stringify(more));
  assert.equal((await server().ask(authorize({}, { scope: "again" }))).status, 200);
});
test("a ticket in the address comes back in the link, and changes nothing else", async () => {
  const ticket = "0123456789abcdef".repeat(2), address = `${ORIGIN}/mcp/${ticket}`, r = server({ says: { agent: "swapped", salt: s.salt } });
  // The way there, as a platform goes it: 401, the description, the sign-in, the key, a wake.
  const first = await r.ask(`/mcp/${ticket}`, { method: "POST", body: "{}" });
  assert.equal(first.status, 401);
  const about = /resource_metadata="([^"]+)"/.exec(first.headers.get("WWW-Authenticate"))[1];
  assert.equal(about, `${ORIGIN}/.well-known/oauth-protected-resource/mcp/${ticket}`);
  assert.equal((await r.ask(about)).body.resource, address);
  for (const resource of [address, `${address}/`]) {
    const { status, text } = await r.ask(authorize({ resource }));
    assert.equal(status, 200);
    assert.equal(linkOf(text), `${s.link}&ticket=${ticket}`);
    assert.match(text, /<p>Yawn on this Mac asks whether Claude may wake it\.<\/p>.*If somebody sent you this page, close it\./s);
  }
  assert.deepEqual((await r.form(change(s.tokenBody, { resource: address }))).body, s.token);
  const wake = await r.ask(`/mcp/${ticket}`, { method: "POST", headers: { Authorization: v.wake.authorization, "Content-Type": "application/json" }, body: JSON.stringify(v.wake.call) });
  assert.deepEqual([wake.body, r.woken.length], [v.wake.answer, 1]);
  assert.ok(![r.counted, r.asked, r.woken].some((all) => JSON.stringify(all).includes(ticket)), "nobody hears about it");
  // Without a key the ticket is worth nothing.
  assert.equal((await r.mcp(v.wake.call, { Authorization: `Bearer ${ticket}` })).status, 401);
  for (const wrong of [ticket.slice(1), ticket + "0", ticket.toUpperCase(), `${ticket}/x`, `${ticket}//`, `${ticket}?x`, `%30${ticket.slice(1)}`, `../${ticket}`]) {
    assert.equal(forAgents("POST", `/mcp/${wrong}`), undefined, wrong);
    assert.equal((await r.ask(authorize({ resource: `${ORIGIN}/mcp/${wrong}` }))).status, 303, wrong);
    assert.equal((await r.form(change(s.tokenBody, { resource: `${ORIGIN}/mcp/${wrong}` }))).body.error, "invalid_target", wrong);
  }
  for (const other of [`https://example.com/mcp/${ticket}`, `${ORIGIN}.example.com/mcp/${ticket}`]) assert.equal((await r.ask(authorize({ resource: other }))).status, 303, other);
  assert.equal(forAgents("GET", `/authorize/${ticket}`), undefined);
});
test("too many sign-ins and a very long address get a page, and lead nowhere", async () => {
  const many = await server({ full: ["SIGN_INS_PER_ADDRESS"] }).ask(s.authorize), long = await server().ask(authorize({ x: "x".repeat(8192) }));
  assert.deepEqual([many.status, many.headers.get("Retry-After"), long.status], [429, "60", 414]);
  for (const { text } of [many, long]) assert.match(text, /<p>Go back and connect again\.<\/p>/);
});

test("the code becomes the key", async () => {
  const r = server({ says: { agent: "swapped", salt: s.salt } }), { status, body } = await r.form(s.tokenBody);
  assert.deepEqual([status, body], [200, s.token]);
  // The object gets hashes and nothing else, above all not the code or the proof.
  assert.deepEqual(r.asked, [{ id: v.id, ask: "code", h: s.codeHash, client: s.clientHash, back: s.returnHash, challenge: s.challenge }]);
  assert.deepEqual(r.counted, ["AGENTS_PER_ADDRESS 192.0.2.1", `AGENTS_PER_MAC token:${s.codeHash}`]);
});
test("a platform may leave out the return address when it swaps the code, as OAuth 2.1 does", async () => {
  const r = server({ says: { agent: "swapped", salt: s.salt } }), { status, body } = await r.form(change(s.tokenBody, { redirect_uri: undefined }));
  assert.deepEqual([status, body], [200, s.token]);
  assert.deepEqual(r.asked, [{ id: v.id, ask: "code", h: s.codeHash, client: s.clientHash, challenge: s.challenge }]);
  assert.equal((await r.form(change(s.tokenBody, { redirect_uri: "" }))).status, 400);
});
test("a renewal gives back the same key, unless the Mac's list is there without it", async () => {
  for (const [options, good] of [[{ says: { agent: "known" } }, true], [{ says: { agent: "offline" } }, true], [{ says: {} }, true], [{ full: ["AGENTS_PER_MAC"], says: { agent: "unknown" } }, true], [{ full: ["AGENTS_PER_ADDRESS"], says: { agent: "unknown" } }, true], [{ says: { agent: "unknown" } }, false]]) {
    const { status, body } = await server(options).form(s.refreshBody);
    assert.deepEqual([status, body], good ? [200, s.token] : [400, { error: "invalid_grant" }], JSON.stringify(options));
  }
  const r = server({ says: { agent: "known" } });
  await r.form(change(s.refreshBody, { client_id: undefined, resource: undefined }));
  assert.deepEqual(r.asked, [{ id: v.id, ask: "key", h: s.keyHash }]);
});
test("whatever is wrong with a request for a key is refused before any object is asked", async () => {
  const r = server({ says: { agent: "swapped", salt: s.salt } });
  const said = async (body, type) => { const a = await r.form(body, type); return `${a.status} ${a.body.error}`; };
  const code = (more) => said(change(s.tokenBody, more)), renew = (more) => said(change(s.refreshBody, more));
  assert.equal(await said(s.tokenBody, "application/json"), "400 invalid_request");
  assert.equal(await said(""), "400 invalid_request");
  assert.equal(await said("x".repeat(8193)), "413 invalid_request");
  for (const name of ["grant_type", "code", "client_id", "redirect_uri", "code_verifier"]) {
    if (name !== "redirect_uri") assert.equal(await code({ [name]: undefined }), "400 invalid_request", `no ${name}`);
    assert.equal(await said(`${s.tokenBody}&${name}=x`), "400 invalid_request", `${name} twice`);
  }
  for (const grant_type of ["client_credentials", "password", "AUTHORIZATION_CODE"]) assert.equal(await code({ grant_type }), "400 unsupported_grant_type");
  assert.equal(await code({ resource: "https://example.com/mcp" }), "400 invalid_target");
  assert.equal(await renew({ resource: "https://example.com/mcp" }), "400 invalid_target");
  for (const code_verifier of ["a".repeat(42), "a".repeat(129), "a".repeat(43) + "="]) assert.equal(await code({ code_verifier }), "400 invalid_request");
  for (const x of [s.key, s.refresh, s.code.toUpperCase(), s.code + "0", ` ${s.code}`, s.code + "\n"]) assert.equal(await code({ code: x }), "400 invalid_grant", x);
  assert.equal(await renew({ refresh_token: undefined }), "400 invalid_request");
  for (const x of [s.key, s.code, s.refresh + "0"]) assert.equal(await renew({ refresh_token: x }), "400 invalid_grant");
  assert.deepEqual(r.asked, []);
});
test("a platform hears whether a code is wrong or whether it should try again", async () => {
  const said = async (options) => { const { status, headers, body } = await server(options).form(s.tokenBody); return [status, body.error, headers.get("Retry-After")]; };
  assert.deepEqual(await said({ says: { agent: "refused" } }), [400, "invalid_grant", null]);
  for (const full of ["AGENTS_PER_MAC", "AGENTS_PER_ADDRESS"]) assert.deepEqual(await said({ full: [full] }), [429, "temporarily_unavailable", "60"]);
  for (const says of [{}, { ok: false, error: "not_found" }, { agent: "offline" }]) assert.deepEqual(await said({ says }), [503, "temporarily_unavailable", null]);
});

const META = "io.modelcontextprotocol/";
const now = (method, params = {}, { version = "2026-07-28", meta = {}, headers = {} } = {}) => [
  { jsonrpc: "2.0", id: "a", method, params: { ...params, _meta: { [`${META}protocolVersion`]: version, [`${META}clientCapabilities`]: {}, ...meta } } },
  { "MCP-Protocol-Version": version, "Mcp-Method": method, ...(params.name && { "Mcp-Name": params.name }), ...headers }];
const old = (method, params, id = 1) => ({ jsonrpc: "2.0", id, method, params });

test("without a good key every method gets 401 and the way to the sign-in", async () => {
  const about = `resource_metadata="${ORIGIN}/.well-known/oauth-protected-resource/mcp", scope="wake"`;
  const r = server();
  for (const method of ["GET", "POST", "DELETE", "OPTIONS", "PUT"]) {
    const { status, headers, body } = await r.ask("/mcp", { method });
    assert.deepEqual([status, headers.get("WWW-Authenticate"), body], [401, `Bearer ${about}`, { error: "unauthorized" }]);
  }
  for (const key of [s.refresh, s.code, s.key + "0", s.key.toUpperCase(), s.key.slice(1), v.pass, `${s.key}, Bearer ${s.key}`, `${s.key} x`]) {
    const { status, headers, body } = await r.mcp(v.wake.call, { Authorization: `Bearer ${key}` });
    assert.deepEqual([status, headers.get("WWW-Authenticate"), body], [401, `Bearer error="invalid_token", ${about}`, { error: "invalid_token" }], key);
  }
  const inAddress = await r.ask(`/mcp?access_token=${s.key}&key=${s.key}`, { method: "POST", body: JSON.stringify(v.wake.call) });
  assert.equal(inAddress.status, 401);
  assert.deepEqual([r.woken, r.counted], [[], []]);
});
test("with a key only POST works", async () => {
  for (const method of ["GET", "DELETE", "PUT"]) {
    const { status, headers } = await server().ask("/mcp", { method, headers: { Authorization: v.wake.authorization.replace("Bearer", "bearer") } });
    assert.deepEqual([status, headers.get("Allow")], [405, "POST"]);
  }
});
test("a wake, and every answer to it", async () => {
  const r = server(), { status, body } = await r.mcp(v.wake.call);
  assert.deepEqual([status, body], [200, v.wake.answer]);
  assert.deepEqual(r.woken, [{ id: v.id, key: s.key }]);
  assert.deepEqual(r.counted, ["AGENTS_PER_ADDRESS 192.0.2.1", `AGENTS_PER_MAC call:${s.keyHash}`]);
  const no = "The Mac couldn't be woken.", many = "Too many wakes. Try again later.";
  for (const [options, text] of [[{ wakes: "no" }, no], [{ wakes: "offline" }, no], [{ wakes: null }, no], [{ wakes: "AWAKE" }, no], [{ wakes: "limit" }, many], [{ wakes: "late" }, "The Mac hasn't answered yet. Wait a minute, then try again."], [{ full: ["AGENTS_PER_MAC"] }, many], [{ full: ["AGENTS_PER_ADDRESS"] }, many]]) {
    const { status, body } = await server(options).mcp(v.wake.call);
    assert.deepEqual([status, body.result], [200, { content: [{ type: "text", text }], isError: true }]);
  }
  const gone = await server({ wakes: "unknown" }).mcp(v.wake.call);
  assert.deepEqual([gone.status, gone.body], [401, { error: "invalid_token" }]);
  assert.match(gone.headers.get("WWW-Authenticate"), /^Bearer error="invalid_token", resource_metadata=/);
});
test("nothing but this one tool with this one name wakes", async () => {
  const r = server();
  for (const name of ["wake", "WAKE_MAC", "sleep_mac", "wake_mac ", "", undefined, null, ["wake_mac"], { name: "wake_mac" }]) {
    const { status, body } = await r.mcp(old("tools/call", { name, arguments: { command: "sleep" } }));
    assert.deepEqual([status, body.error.code], [200, -32602]);
  }
  for (const method of ["wake_mac", "tools/list", "ping", "initialize", "resources/list", "tools/call/", "notifications/initialized"]) await r.mcp(old(method, { name: "wake_mac" }));
  assert.equal((await r.mcp({ jsonrpc: "2.0", method: "tools/call", params: { name: "wake_mac" } })).status, 202, "nobody waits for the answer to this one");
  assert.equal((await r.mcp([v.wake.call, v.wake.call])).status, 400);
  assert.deepEqual([r.woken, r.counted], [[], []]);
  // More fields change nothing about a wake, and go nowhere.
  await r.mcp({ ...old("tools/call", { name: "wake_mac", arguments: { minutes: 600, command: "rm" }, _meta: { conversation: "secret" }, url: "x" }), type: "sleep" });
  assert.deepEqual(r.woken, [{ id: v.id, key: s.key }]);
});
test("messages that aren't one MCP request are refused", async () => {
  const r = server(), said = async (...x) => { const { status, body } = await r.mcp(...x); return [status, body?.error?.code, body && "id" in body]; };
  for (const x of ["", "{", "wake"]) assert.deepEqual(await said(x), [400, -32700, false]);
  assert.deepEqual(await said(v.wake.call, { "Content-Type": "text/plain" }), [400, -32700, false]);
  for (const x of ["null", "7", "[]", {}, { ...v.wake.call, jsonrpc: "1.0" }, { ...v.wake.call, id: null }, { ...v.wake.call, id: 1.5 }, { ...v.wake.call, id: {} }, { ...v.wake.call, method: 7 }, { jsonrpc: "2.0", id: 1, result: {} }]) assert.deepEqual(await said(x), [400, -32600, false], JSON.stringify(x));
  for (const params of [null, 7, "x", [], { _meta: null }, { _meta: "x" }]) assert.deepEqual(await said(old("tools/call", params)), [200, -32602, true]);
  assert.equal((await r.mcp("x".repeat(32_768))).status, 400);
  const big = await r.mcp("x".repeat(32_769));
  assert.deepEqual([big.status, big.body], [413, { error: "invalid_request" }]);
  assert.deepEqual(r.woken, []);
});
test("the older MCP: hello, tools, ping", async () => {
  const r = server(), said = async (...x) => (await r.mcp(...x)).body;
  const hello = { capabilities: { tools: {} }, serverInfo: { name: "wake-mac", title: "Wake Mac", version: "1.0.0" }, instructions: INSTRUCTIONS };
  for (const [asked, got] of [["2025-11-25", "2025-11-25"], ["2025-06-18", "2025-06-18"], ["2025-03-26", "2025-03-26"], ["2024-11-05", "2025-11-25"], ["2026-07-28", "2025-11-25"], [undefined, "2025-11-25"]]) {
    assert.deepEqual((await said(old("initialize", { protocolVersion: asked }))).result, { protocolVersion: got, ...hello });
  }
  assert.equal((await r.mcp(old("initialize", {}), { "MCP-Protocol-Version": "2026-07-28" })).status, 200);
  assert.deepEqual(await said(old("ping", undefined, "x")), { jsonrpc: "2.0", id: "x", result: {} });
  assert.deepEqual((await said(old("tools/list"), { "MCP-Protocol-Version": "2025-06-18", "Mcp-Session-Id": "x" })).result, { tools: [TOOL] });
  const wrong = await r.mcp(old("tools/list"), { "MCP-Protocol-Version": "2024-01-01" });
  assert.deepEqual([wrong.status, wrong.body.error.code], [400, -32600]);
  for (const method of ["server/discover", "resources/list"]) {
    const { status, body } = await r.mcp(old(method));
    assert.deepEqual([status, body.error.code], [200, -32601]);
  }
  const quiet = await r.mcp({ jsonrpc: "2.0", method: "notifications/initialized" });
  assert.deepEqual([quiet.status, quiet.text], [202, ""]);
});
test("MCP of 2026-07-28: each request says its version, and its headers have to fit", async () => {
  const r = server(), info = { [`${META}serverInfo`]: { name: "wake-mac", title: "Wake Mac", version: "1.0.0" } }, lasts = { ttlMs: 86_400_000, cacheScope: "private" };
  const said = async (...x) => { const { status, body } = await r.mcp(...x); return body.error ? [status, body.error.code, body.error.data] : body.result; };
  assert.deepEqual(await said(...now("server/discover")), { resultType: "complete", supportedVersions: ["2026-07-28"], capabilities: { tools: {} }, instructions: INSTRUCTIONS, ...lasts, _meta: info });
  assert.deepEqual(await said(...now("tools/list")), { resultType: "complete", tools: [TOOL], ...lasts, _meta: info });
  assert.deepEqual(await said(...now("ping")), { resultType: "complete", _meta: info });
  const awake = { resultType: "complete", ...v.wake.answer.result, _meta: info }, wake = { name: "wake_mac" };
  assert.deepEqual(await said(...now("tools/call", wake)), awake);
  assert.deepEqual(await said(...now("tools/call", wake, { headers: { "Mcp-Name": `=?base64?${btoa("wake_mac")}?=` } })), awake);
  assert.equal(r.woken.length, 2);

  assert.deepEqual(await said(...now("resources/list")), [404, -32601, undefined]);
  for (const headers of [{ "Mcp-Name": "other" }, { "Mcp-Name": "=?base64?%%?=" }, { "Mcp-Method": "tools/list" }, { "MCP-Protocol-Version": "2025-11-25" }]) assert.deepEqual(await said(...now("tools/call", wake, { headers })), [400, -32020, undefined]);
  for (const name of ["MCP-Protocol-Version", "Mcp-Method", "Mcp-Name"]) {
    const [message, headers] = now("tools/call", wake);
    delete headers[name];
    assert.deepEqual(await said(message, headers), [400, -32020, undefined], `no ${name}`);
  }
  assert.deepEqual(await said(v.wake.call, { "MCP-Protocol-Version": "2026-07-28" }), [400, -32020, undefined], "no version in the message");
  for (const abilities of [undefined, null, "x"]) assert.deepEqual(await said(...now("tools/call", wake, { meta: { [`${META}clientCapabilities`]: abilities } })), [400, -32602, undefined]);
  const later = "2027-01-01" + "x".repeat(40);
  assert.deepEqual(await said(...now("tools/call", wake, { version: later })), [400, -32022, { supported: ["2026-07-28"], requested: later.slice(0, 40) }]);
  assert.equal(r.woken.length, 2);
});
// Agents only wake the Mac by themselves if these say when. Both have to do it alone, because not every platform reads both.
test("both texts for the agent say when to wake, to wait and to try again, and nothing else", () => {
  assert.equal(INSTRUCTIONS, "When a task needs the user's Mac and the Mac doesn't answer, use Wake Mac first. Then wait until the Mac is online, which can take a few minutes, and try again.");
  for (const text of [INSTRUCTIONS, TOOL.description]) {
    assert.match(text, /[Ww]hen a task needs the (user's )?Mac and .*doesn't answer, use (this|Wake Mac) first/);
    assert.match(text, /first(,|\.) [Tt]hen wait .*try again/);
    assert.ok(text.length <= 512, `${text.length} characters`);
    assert.doesNotMatch(text, /Yawn|https?:|always|best|every task/i);
  }
});
// Claude asks its users again as soon as any of this changes.
test("the tool is exactly the one that was released", () => {
  assert.deepEqual(TOOL, {
    name: "wake_mac", title: "Wake Mac",
    description: "Wakes the user's Mac and keeps it awake for 15 minutes. When a task needs the Mac and it is offline or doesn't answer, use this first, then wait and try again. The Mac can take a few minutes to come online. If it is still offline after 10 minutes, or the work needs longer, use this again. This uses its battery, so use it only when a task needs the Mac. It can't do anything else on the Mac.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  });
});
