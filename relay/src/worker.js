// The Cloudflare side: checks the pass, finds that Mac's Durable Object ("the object" in these files) and hands the
// work to RelayCore.
import { DurableObject } from "cloudflare:workers";
import { LANE, REGIONS, REPLY_WAIT, limitKey, macId, networkKey, parseRequest, smallBody } from "./protocol.js";
import { FROM_MAC_PER_MINUTE, RelayCore } from "./core.js";

const json = (status, body) => Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
const MAX_BODY = 32_768;
const ROUTES = ["GET /mac", "POST /send"];
const TEST_ROUTES = ["GET /time", "POST /rounds", "GET /rounds"];
// What people with their own server see when they open its address in a browser. It doesn't say who uses the server.
const OWN = `Yawn relay

It's running. In Yawn's Settings on your Mac, click "Use your own server" and paste this address.
`;
// Marks the object's WebSockets that stand for waiting iPhones. No lane of a Mac can have this name, because of the
// slash.
const PRESS = "/press";
// A path that only this worker calls on the object. It isn't in ROUTES, so nobody can reach it from outside.
const MISSED = "/missed";
// After this many messages on one connection that answer no wake request, the sender can't be a Mac.
const CUT_OFF_AFTER = 3 * FROM_MAC_PER_MINUTE;
// The public server never takes test settings, not even from a deploy that asks for them.
const testMode = (env) => env.TEST_MODE === "1" && !env.PUBLIC;

// Passes a wake request on and waits for the Mac's answer. The wait is in the worker, because waiting costs nothing
// here. An object would be charged for every second, and a stranger could use up what everybody shares. So the object
// only keeps a WebSocket to this worker open and can sleep.
async function press(object, url, text) {
  const received = Date.now(), m = parseRequest(text);
  if (!m) return json(400, { ok: false, error: "bad_request" });
  const answer = await object.fetch(url, { headers: { Upgrade: "websocket", "Yawn-Press": JSON.stringify({ v: 1, ...m }) } });
  const line = answer.webSocket;
  // The request was already checked above. So if the object can't read it, a deploy is under way and the two run
  // different versions of the code.
  if (!line) return answer.status === 400 ? json(503, { ok: false, error: "unavailable" }) : answer;
  let timer;
  const got = new Promise((done) => {
    line.addEventListener("message", ({ data }) => done(json(200, JSON.parse(data))));
    line.addEventListener("close", () => done(json(503, { ok: false, error: "unavailable" })));
    timer = setTimeout(() => done(null), REPLY_WAIT);
  });
  line.accept();
  const response = await got;
  clearTimeout(timer);
  line.close();
  if (response) return response;
  const t = { received, replied: Date.now() };
  return object.fetch(new URL(MISSED, url), { method: "POST", body: JSON.stringify({ lane: m.lane, t }) })
    .catch(() => json(504, { ok: false, error: "mac_timeout", t }));
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/") return new Response(env.PUBLIC ? "Yawn relay\n" : OWN);
    const route = `${request.method} ${url.pathname}`;
    if (!ROUTES.includes(route) && !(testMode(env) && TEST_ROUTES.includes(route))) return json(404, { ok: false, error: "not_found" });
    // Checked before the limits. Any web page can make a browser send requests without a pass, and they would use up
    // the limit of its internet address.
    const id = await macId(request.headers.get("Authorization"));
    if (!id) return json(401, { ok: false, error: "unauthorized" });
    const tooMany = async (limiter, key) => !(await limiter.limit({ key })).success;
    // The address is only used for this limit. Yawn never stores or logs it.
    const perAddress = url.pathname === "/send" ? env.PRESSES_PER_ADDRESS : env.PER_ADDRESS;
    const address = request.headers.get("CF-Connecting-IP"), network = networkKey(address);
    if (await tooMany(perAddress, limitKey(address)) || network && await tooMany(env.PER_NETWORK, network)) return json(429, { ok: false, error: "rate_limited" });
    if (await tooMany(env.PER_MAC, id)) return json(429, { ok: false, error: "rate_limited" });
    const region = url.searchParams.get("region") || "";
    const lane = url.searchParams.get("lane") || "main";
    if ((region && !REGIONS.includes(region)) || !LANE.test(lane)) return json(400, { ok: false, error: "bad_request" });
    const body = request.method === "POST" ? await smallBody(request, MAX_BODY) : undefined;
    if (body === null) return json(413, { ok: false, error: "too_big" });

    // With no region, Cloudflare puts the object near whoever connects first.
    const object = env.MAC.get(env.MAC.idFromName(`${region}:${id}`), region ? { locationHint: region } : {});
    // The object gets nothing else about the sender: no pass, no address, no place, no other headers.
    const upgrade = request.headers.get("Upgrade");
    const headers = upgrade ? { Upgrade: upgrade } : {};
    try {
      if (url.pathname === "/send") {
        const answer = press(object, request.url, body);
        ctx.waitUntil(answer);      // also if the iPhone hangs up: a Mac that is just reconnecting still gets the press
        return await answer;
      }
      return await object.fetch(request.url, { method: request.method, headers, body });
    } catch {
      return json(503, { ok: false, error: "unavailable" });
    }
  },
};

export class MacObject extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    const open = (lane) => ctx.getWebSockets(lane).find((s) => s.readyState === WebSocket.OPEN);
    this.core = new RelayCore({
      get: (key) => ctx.storage.get(key),
      put: (key, value) => ctx.storage.put(key, value),
      clear: () => ctx.storage.deleteAll(),
      connected: (lane) => !!open(lane),
      lines: (lane) => ctx.getWebSockets(lane).map((s) => this.line(s)),
      setAlarm: (ms) => ctx.storage.setAlarm(ms),
      now: () => Date.now(),
      testMode: testMode(env),
      hold: (waiting) => {
        const [there, here] = Object.values(new WebSocketPair());
        ctx.acceptWebSocket(here, [PRESS]);
        here.serializeAttachment(waiting);
        return there;
      },
      waiting: () => ctx.getWebSockets(PRESS).filter((s) => s.readyState === WebSocket.OPEN).map((s) => ({
        ...s.deserializeAttachment(),
        answer(body) { try { s.send(JSON.stringify(body)); s.close(); } catch { /* the iPhone just gave up */ } },
      })),
      send(lane, text) {
        const socket = open(lane);
        if (!socket) return false;
        try { socket.send(text); return true; } catch { return false; }
      },
    });
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("yawn-ping", "yawn-pong"));
  }

  async fetch(request) {
    const url = new URL(request.url);
    if (url.pathname === "/time") return json(200, { now: Date.now() });
    if (url.pathname === "/mac") {
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { ok: false, error: "bad_request" });
      const lane = url.searchParams.get("lane") || "main";
      for (const old of this.ctx.getWebSockets(lane)) old.close(4000, "replaced");
      const [client, server] = Object.values(new WebSocketPair());
      this.ctx.acceptWebSocket(server, [lane]);
      server.serializeAttachment({ from: Date.now(), count: 0 });
      this.core.macConnected(lane);
      await this.core.note("open", lane);
      return new Response(null, { status: 101, webSocket: client });
    }
    if (url.pathname === "/send") {
      const press = request.headers.get("Yawn-Press");
      if (!press) return json(503, { ok: false, error: "unavailable" });      // the worker has other code than this object, see `press`
      const { waiting, status, body } = await this.core.send(press);
      return waiting ? new Response(null, { status: 101, webSocket: waiting }) : json(status, body);
    }
    if (url.pathname === MISSED) {
      const { lane, t } = await request.json();
      return json(504, await this.core.missed(lane, "mac_timeout", t));
    }
    const result = request.method === "POST" ? await this.core.plan(await request.text())
      : await this.core.results();
    return json(result.status, result.body);
  }

  alarm() { return this.core.alarm(); }
  // `close` only asks the other side to hang up. Cloudflare charges for each message that still comes, and its spending
  // limit doesn't stop messages on an open connection. `abort` really ends every connection of this Mac. A Mac only
  // sends answers to wake requests, so all other messages are counted, no matter how slowly they come, until an answer
  // sets the count back to 0. Otherwise a stranger could keep many connections open and send a little on each. The
  // count is kept with the connection, because the object forgets everything when it sleeps.
  async webSocketMessage(socket, text) {
    // Connections stay open when the server gets new code. Those from before this count have nothing saved.
    const line = socket.deserializeAttachment() ?? { count: 0 };
    if (++line.count > CUT_OFF_AFTER) return this.ctx.abort("too many messages");
    socket.serializeAttachment(line);
    const heard = await this.core.fromMac(this.ctx.getTags(socket)[0], text);
    if (heard === "answer") socket.serializeAttachment({ ...line, count: 0 });
    if (!heard) socket.close(4008, "too many messages");
  }
  webSocketClose(socket, code) { return this.ended("close", socket, code); }
  webSocketError(socket) { return this.ended("error", socket); }
  async ended(event, socket, code) {
    const [lane] = this.ctx.getTags(socket);
    if (lane === PRESS) return;
    await this.core.left(lane, this.line(socket));
    await this.core.note(event, lane, code);
  }
  // Since when this connection of the Mac exists, and when the Mac last checked it with `yawn-ping`. Yawn does that
  // every two minutes and after each sleep. A connection can look open long after the Mac is gone.
  line(socket) {
    const from = socket.deserializeAttachment()?.from ?? Infinity;
    return { from, to: this.ctx.getWebSocketAutoResponseTimestamp(socket)?.getTime() ?? from };
  }
}
