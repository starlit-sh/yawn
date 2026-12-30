// What the relay does for one Mac, with no Cloudflare code in it so it can be tested anywhere.
// platform: { get(key), put(key, value), clear(), setAlarm(ms), connected(lane), send(lane, text) -> boolean, now(), testMode,
//   hold({ nonce, lane, message, t }) -> whatever stands for the request that waits for the Mac's answer. If the Mac isn't
//     connected, there is `early` instead of `message`, the request as it came, and `away`, the answer if it stays away,
//   waiting() -> [{ nonce, lane, message or early, t, answer(body), sent(message, t) }], those that still wait. `sent` replaces
//     `early`, and the wait goes on as for any other request,
//   lines(lane) -> [{ from, to }], the Mac's connections: since when, and when it last said something,
//   agents: what agents.js does for this Mac. Without it, the Mac's messages about agents do nothing }
import { LANE, WINDOW, parseRequest } from "./protocol.js";

const PER_MINUTE = 6;
const PER_HOUR = 60;
export const FROM_MAC_PER_MINUTE = 20;
const MAX_ROUNDS = 200;
const MAX_EVENTS = 200;
const HOUR = 3600_000;
const DAY = 24 * HOUR;
const WEEK = 7 * DAY;
// On bad Wi-Fi the Mac may come and go every minute. If it is lost again within this time, that isn't news for the
// iPhone.
const SOON = 10 * 60_000;
// Whether the Mac was connected for a while since the iPhone was told that it is away. A short connection doesn't
// count.
const wasBack = (last, { from, to }) => to - Math.max(from, last.told) >= SOON;

export class RelayCore {
  constructor(platform) {
    this.p = platform;
    this.fromMacTimes = [];
    // Deleted after this long without use, see `forget`.
    this.keep = platform.testMode ? DAY : HOUR;
  }

  // Returns an error, or { waiting } once the request was sent to the Mac. If the Mac isn't connected, { waiting, away }: it
  // may be back in a moment, and `away` is the answer if it isn't. A caller that isn't `patient` gets that answer at once.
  // The caller decides how long to wait. Nothing in here may keep the object busy during that time, because Cloudflare
  // charges for it.
  async send(text, patient = true) {
    const received = this.p.now();
    const fail = (status, error) => ({ status, body: { ok: false, error, t: { received } } });
    const m = parseRequest(text);
    if (!m) return fail(400, "bad_request");
    if (Math.abs(received / 1000 - m.ts) > WINDOW) return fail(403, "stale");

    // Checked first: presses while the Mac is offline don't use up the limit.
    const away = () => this.missed(m.lane, "mac_not_connected", { received });
    if (!this.p.connected(m.lane)) {
      const body = await away();
      if (!patient) return { status: 503, body };
      return { waiting: this.p.hold({ nonce: m.nonce, lane: m.lane, early: m, away: body, t: { received } }), away: body };
    }
    const { refused, message, t } = await this.admit(m, received);
    if (refused) return fail(refused === "rate_limited" ? 429 : 403, refused);
    if (!this.p.send(m.lane, message)) return { status: 503, body: await away() };
    return { waiting: this.p.hold({ nonce: m.nonce, lane: m.lane, message, t }) };
  }

  // The last checks before a request goes to the Mac, which is connected now. Whatever gets through here counts.
  async admit(m, received) {
    const now = this.p.now();
    if (Math.abs(now / 1000 - m.ts) > WINDOW) return { refused: "stale" };
    const guard = (await this.p.get("guard")) || { nonces: [], times: [] };
    guard.nonces = guard.nonces.filter(([, at]) => now - at < 3 * WINDOW * 1000);
    guard.times = guard.times.filter((at) => now - at < HOUR);
    if (guard.nonces.some(([nonce]) => nonce === m.nonce)) return { refused: "replayed" };
    const lastMinute = guard.times.filter((at) => now - at < 60_000).length;
    if (lastMinute >= PER_MINUTE || guard.times.length >= PER_HOUR) return { refused: "rate_limited" };
    guard.times.push(now);
    guard.nonces.push([m.nonce, now]);
    await this.p.put("guard", guard);
    await this.schedule();

    const forwarded = this.p.now();
    return { message: JSON.stringify({ t: "msg", ...m, forwarded }), t: { received, forwarded } };
  }

  // The answer when the Mac can't be reached. `again` means that the iPhone was already told so. The relay has to
  // remember that, because neither the shortcut nor the Mac can. It forgets it once the Mac has answered a wake request
  // or was back for a while. Only the latest lane is remembered, so made-up lanes can't fill the storage.
  async missed(lane, error, t) {
    const now = this.p.now(), last = await this.p.get("missed");
    const again = last?.lane === lane && !this.p.lines(lane).some((line) => wasBack(last, line)) && (!last.answered || now - last.told < SOON);
    if (!again) {
      await this.p.put("missed", { lane, told: now, asked: now });
      // After a recent wake, the clean-up is planned already. If there was none, it can wait for a week. Anybody can
      // send requests for made-up Macs, and Cloudflare charges for each write.
      if (this.p.testMode) await this.schedule(); else if (!(await this.p.get("guard"))) await this.p.setAlarm(now + WEEK);
    } else if (now - last.asked > DAY) await this.p.put("missed", { ...last, asked: now });     // still in use, see `forget`
    return { ok: false, error, ...(again && { again }), t };
  }

  // One of the Mac's connections has ended. If the Mac was back for a while, the iPhone gets told the next time it is
  // away, even if no request came in between.
  async left(lane, line) {
    const last = await this.p.get("missed");
    if (last?.lane === lane && !last.answered && wasBack(last, line)) await this.p.put("missed", { ...last, answered: true });
  }

  // The Mac has a new connection. The old one may have died without anyone noticing, so every request that still waits
  // is sent again, unchanged. If the Mac already had it, it only repeats its answer. The answer may come on either
  // connection. A request that came while the Mac was away is sent now, if it gets through the checks.
  async macConnected(lane) {
    const all = this.p.waiting().filter((w) => w.lane === lane);
    for (const w of all) if (w.message) this.p.send(lane, w.message);
    for (const w of all) if (w.early) {
      const { refused, message, t } = await this.admit(w.early, w.t.received);
      if (refused) { w.answer({ ok: false, error: refused, t: w.t }); continue; }
      // `send` noted that the iPhone was told, but now it isn't. With that note, the automation would keep quiet about the next trouble.
      if (!w.away.again) await this.p.put("missed", { lane, told: 0, asked: this.p.now(), answered: true });
      if (this.p.send(lane, message)) w.sent(message, t);
    }
  }

  // Returns "answer" if a press or an agent waited for this, and false when the sender is flooding and should be cut off.
  // `line` is the connection it came on. Only agents.js needs it.
  async fromMac(lane, text, line) {
    const now = this.p.now();
    this.fromMacTimes = this.fromMacTimes.filter((at) => now - at < 60_000);
    if (this.fromMacTimes.push(now) > FROM_MAC_PER_MINUTE) return false;
    if (typeof text !== "string" || text.length > 2048) return true;
    let m;
    try { m = JSON.parse(text); } catch { return true; }
    if (m?.t === "reply" && [m.nonce, m.body, m.proof].every((x) => typeof x === "string")) {
      const w = this.p.waiting().find((w) => w.nonce === m.nonce);
      if (!w) return true;
      w.answer({ ok: true, reply: { nonce: m.nonce, body: m.body, proof: m.proof }, t: { ...w.t, replied: now } });
      const last = await this.p.get("missed");
      if (last?.lane === lane && !last.answered) await this.p.put("missed", { ...last, answered: true });
      return "answer";
    }
    if (m?.t === "agents" && lane === "main") this.p.agents?.list(m, line);
    if (m?.t === "agent-reply" && lane === "main" && this.p.agents) {
      // Not counted: an agent that asks again and again must not get the Mac cut off, because the iPhone needs it too.
      // After bad Wi-Fi, many answers can come at once, all too late. `CUT_OFF_AFTER` in worker.js still counts those.
      this.fromMacTimes.pop();
      if (this.p.agents.reply(m)) return "answer";
    }
    if (m?.t === "ack" && this.p.testMode) {
      const replied = this.p.now();
      const rounds = (await this.p.get("rounds")) || [];
      const round = rounds.find((r) => r.id === m.id && r.lane === lane && !r.replied);
      if (round) {
        round.replied = replied;
        await this.p.put("rounds", rounds);
        return "answer";
      }
    }
    return true;
  }

  // The next alarm: a planned test wake if there is one, otherwise the clean-up.
  async schedule() {
    const next = this.p.testMode && ((await this.p.get("rounds")) || []).find((r) => !r.forwarded);
    await this.p.setAlarm(next ? next.at : this.p.now() + this.keep);
  }

  // Test only: [{ id, lane, at }], sent by alarm() when their time comes.
  async plan(text) {
    if (!this.p.testMode) return { status: 404, body: { ok: false, error: "not_found" } };
    const now = this.p.now();
    let list;
    try { list = JSON.parse(text); } catch { list = null; }
    const good = Array.isArray(list) && list.length > 0 && list.length <= MAX_ROUNDS && list.every((r) =>
      r && /^[a-z0-9-]{1,40}$/.test(r.id) && LANE.test(r.lane) && Number.isSafeInteger(r.at) && r.at > now - 1000 && r.at < now + DAY);
    if (!good) return { status: 400, body: { ok: false, error: "bad_request" } };
    const rounds = list.map(({ id, lane, at }) => ({ id, lane, at })).sort((a, b) => a.at - b.at);
    await this.p.put("rounds", rounds);
    await this.p.put("events", []);
    await this.schedule();
    return { status: 200, body: { ok: true, planned: rounds.length } };
  }

  // Deletes everything except the note that the iPhone was told about a Mac that is still away. That note stays for
  // about a week after the iPhone last asked.
  async forget() {
    const last = await this.p.get("missed");
    await this.p.clear();
    if (!last || last.answered || this.p.now() - last.asked >= WEEK) return;
    await this.p.put("missed", last);
    await this.p.setAlarm(last.asked + WEEK);
  }

  async alarm() {
    const rounds = (this.p.testMode && (await this.p.get("rounds"))) || [];
    if (!rounds.some((r) => !r.forwarded)) return this.forget();
    const due = rounds.filter((r) => !r.forwarded && r.at <= this.p.now() + 50);
    for (const r of due) r.forwarded = this.p.now();
    // Saved before sending, so a very fast answer always finds its round.
    if (due.length) await this.p.put("rounds", rounds);
    const missed = due.filter((r) => !this.p.send(r.lane, JSON.stringify({ t: "poke", id: r.id, forwarded: r.forwarded })));
    if (missed.length) {
      const latest = (await this.p.get("rounds")) || [];
      for (const r of latest) if (missed.some((x) => x.id === r.id)) r.notConnected = true;
      await this.p.put("rounds", latest);
    }
    await this.schedule();
  }

  // Test only: when each connection opened and closed, to learn how long an idle one lasts.
  async note(event, lane, code) {
    if (!this.p.testMode) return;
    const events = (await this.p.get("events")) || [];
    events.push({ at: this.p.now(), event, lane, ...(code === undefined ? {} : { code }) });
    await this.p.put("events", events.slice(-MAX_EVENTS));
    await this.schedule();
  }

  async results() {
    if (!this.p.testMode) return { status: 404, body: { ok: false, error: "not_found" } };
    return { status: 200, body: { ok: true, rounds: (await this.p.get("rounds")) || [], events: (await this.p.get("events")) || [] } };
  }
}
