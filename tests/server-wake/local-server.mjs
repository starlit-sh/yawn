// Runs the relay's own logic on this Mac only (127.0.0.1), standing in for Cloudflare.
import http from "node:http";
import { waitingRoom } from "./waiting-room.mjs";
import { acceptKey, frame, readFrames } from "../../relay/ws.mjs";
import { RelayCore } from "../../relay/src/core.js";
import { AGENT_WAIT, macId, sha256hex } from "../../relay/src/protocol.js";
import { Agents } from "../../relay/src/agents.js";
import { forAgents } from "../../relay/src/mcp.js";

export async function startLocal() {
  const macs = new Map();
  const mac = (id) => {
    if (!macs.has(id)) {
      const store = new Map();
      const m = { sockets: new Map(), alarm: null };
      // A connection of the Mac as relay/src/agents.js needs it.
      m.line = (socket) => ({
        agents: socket.agents, keep: (agents) => { socket.agents = agents; },
        send: (text) => { if (socket.writable) socket.write(frame(1, text, false)); }, open: m.sockets.get("main") === socket,
      });
      m.waiting = new Set();
      m.agents = new Agents({
        now: () => Date.now(),
        line: () => { const socket = m.sockets.get("main"); return socket ? m.line(socket) : null; },
        hold: (one) => one, waiting: () => [...m.waiting],
      });
      m.core = new RelayCore({
        agents: m.agents,
        ...waitingRoom(),
        get: async (k) => structuredClone(store.get(k)),
        put: async (k, v) => void store.set(k, structuredClone(v)),
        clear: async () => store.clear(),
        connected: (lane) => m.sockets.has(lane),
        lines: () => [],
        setAlarm: async (ms) => { clearTimeout(m.alarm); m.alarm = setTimeout(() => m.core.alarm(), Math.max(0, ms - Date.now())).unref(); },
        now: () => Date.now(),
        testMode: true,
        send: (lane, text) => { const s = m.sockets.get(lane); return s ? (s.write(frame(1, text, false)), true) : false; },
      });
      macs.set(id, m);
    }
    return macs.get(id);
  };
  // Stands in for the worker's part for agents, without its limits.
  const ask = async (id, question) => mac(id).agents.answer(JSON.stringify({ v: 1, ...question }));
  const wake = async (id, key) => {
    const m = mac(id), nonce = crypto.randomUUID().replaceAll("-", "");
    const { waiting, agent } = await ask(id, { ask: "wake", h: await sha256hex(`yawn-agent\n${key}`), nonce });
    if (!waiting) return agent;
    return new Promise((done) => {
      const end = (said) => { clearTimeout(timer); m.waiting.delete(one); done(said); };
      const one = { ...waiting, say: () => m.agents.pass(one, key), end }, timer = setTimeout(end, AGENT_WAIT, "late");
      m.waiting.add(one);
      m.agents.pass(one, key);
    });
  };
  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, `http://${req.headers.host}`), agents = forAgents(req.method, url.pathname);
    if (agents) {
      const body = ["GET", "HEAD"].includes(req.method) ? undefined : Buffer.concat(await Array.fromAsync(req));
      const answer = await agents(new Request(url, { method: req.method, headers: req.headers, body }), url, { address: "local", crowded: async () => false, ask, wake });
      return res.writeHead(answer.status, Object.fromEntries(answer.headers)).end(await answer.text());
    }
    const id = await macId(req.headers.authorization);
    let text = "";
    for await (const chunk of req) text += chunk;
    const path = new URL(req.url, "http://x").pathname;
    const reply = !id ? { status: 401, body: { error: "unauthorized" } }
      : path === "/time" ? { status: 200, body: { now: Date.now() } }
      : path === "/send" ? await mac(id).core.send(text).then((r) => r.waiting ?? r)
      : path === "/rounds" ? await (req.method === "POST" ? mac(id).core.plan(text) : mac(id).core.results())
      : { status: 404, body: { error: "not_found" } };
    res.writeHead(reply.status, { "Content-Type": "application/json" }).end(JSON.stringify(reply.body));
  });
  server.on("upgrade", async (req, socket) => {
    socket.on("error", () => {});
    const id = await macId(req.headers.authorization);
    if (!id) return socket.end("HTTP/1.1 401 Unauthorized\r\n\r\n");
    const lane = new URL(req.url, "http://x").searchParams.get("lane");
    if (socket.destroyed) return;      // it hung up meanwhile, and its "close" is over
    const m = mac(id);
    m.sockets.get(lane)?.destroy();
    m.sockets.set(lane, socket);
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${acceptKey(req.headers["sec-websocket-key"])}\r\n\r\n`);
    m.core.macConnected(lane);
    await m.core.note("open", lane);
    let buffer = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      buffer = readFrames(Buffer.concat([buffer, chunk]), (op, data) => {
        if (op === 8) { // goodbye: answer it, then hang up
          if (m.sockets.get(lane) === socket) m.sockets.delete(lane);
          return socket.end(frame(8, data, false), () => socket.destroy());
        }
        if (op !== 1 || socket.writableEnded) return;
        if (data.toString() === "yawn-ping") socket.write(frame(1, "yawn-pong", false));
        else m.core.fromMac(lane, data.toString(), m.line(socket));
      });
    });
    socket.on("end", () => socket.destroy());
    socket.on("close", () => { if (m.sockets.get(lane) === socket) m.sockets.delete(lane); m.core.note("close", lane); });
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return { url: `http://127.0.0.1:${server.address().port}`, macs, stop: () => { server.closeAllConnections(); server.close(); for (const m of macs.values()) { clearTimeout(m.alarm); for (const s of m.sockets.values()) s.destroy(); } } };
}
