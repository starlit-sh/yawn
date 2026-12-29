#!/usr/bin/env node
// Did a press of Wake Mac wake this Mac, and if not, why? Run it on the Mac, afterwards.
//
//   node why.mjs                  is this Mac ready for the iPhone, and which presses arrived
//   node why.mjs --at 14:32       what became of the press at that time, today or yesterday
//
// It only reads macOS's own logs: Yawn's few lines about the iPhone, when the Mac slept, and what the Wi-Fi chip woke it
// for. It changes, saves and sends nothing. Yawn's lines hold no address and no key.
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";
import { readSleepLog } from "../battery/sleep-log.mjs";
import { causeOf, readChip, readRequests, refusal } from "../sleep-keepalive/judge.mjs";

const HOUR = 3600_000, MINUTE = 60_000;
export const clock = (at) => new Date(at).toLocaleTimeString("en-GB");

const REASONS = {
  stopped: "Yawn was quit, or \"Let my iPhone wake this Mac\" was turned off",
  timeout: "the server didn't answer in time. The Wi-Fi was gone, or had forgotten the connection",
  interrupted: "the Mac slept, or its network changed",
  noAddress: "the server's name wasn't found, so there was probably no internet",
  closed: "the connection was closed",
  refused: "the server said no",
  badData: "the server sent something Yawn doesn't understand",
  untrusted: "the server's certificate wasn't right, for example on a Wi-Fi with a login page",
  replaced: "another Mac, or a second Yawn, has the same iPhone key",
  noisy: "too much useless traffic, so Yawn rests for 5 minutes",
};
export const reason = (code = "") => REASONS[code] ?? (code.startsWith("tls") ? "the secure connection failed" : code || "unknown");

// Yawn's helper asks macOS to keep the connection alive. The log only has the first 15 letters of its name.
export const HELPER_IN_LOG = "sh.starlit.yawn";
const HELPER = "/Library/PrivilegedHelperTools/sh.starlit.yawn.roothelper";
const SAID = {
  refused: "Yawn's helper refused to keep it, or macOS refused the helper",
  noAnswer: "Yawn's helper didn't answer",
  notOnScreen: "Yawn's helper only listens to the user on screen, and that was someone else",
};

// Lines of `log show --style ndjson` from Yawn: [{ at, what, code, pid }]
export function readYawn(text) {
  const out = [];
  for (const line of text.split("\n")) {
    let entry;
    try { entry = JSON.parse(line); } catch { continue; }
    if (typeof entry.eventMessage !== "string" || typeof entry.timestamp !== "string") continue;
    const [what, code] = entry.eventMessage.split(": ");
    out.push({ at: Date.parse(entry.timestamp.replace(" ", "T").replace(/([+-]\d\d)(\d\d)$/, "$1:$2")), what, code, ...(entry.processID && { pid: entry.processID }) });
  }
  return out;
}

// "14:32" as a time in the past day.
export function pressTime(text, now = Date.now()) {
  const m = /^([01]?\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?$/.exec(text);
  if (!m) return null;
  const at = new Date(now);
  at.setHours(Number(m[1]), Number(m[2]), Number(m[3] ?? 0), 0);
  if (at > now) at.setDate(at.getDate() - 1);
  return at.getTime();
}

const lastBefore = (list, at) => list.filter((e) => e.at <= at).at(-1);
const link = (yawn, at) => lastBefore(yawn.filter((e) => e.what === "connected" || e.what === "not connected"), at);
const NOTHING = "Yawn wrote nothing. It wasn't open, its iPhone part isn't set up, or \"Let my iPhone wake this Mac\" is off.";
const IPV6 = "it is an IPv6 connection, which Yawn can't keep alive";

// Why the connection that came up at `up` isn't kept alive, or null if macOS agreed. text: the Bonjour service's log since then.
export function keptAlive({ up, yawn, text, installed, until = Infinity }) {
  if (!installed) return "Yawn's helper isn't installed. Yawn's setup installs it";
  const requests = readRequests(text, HELPER_IN_LOG);
  if (requests.length) return refusal(requests);
  const said = yawn.findLast((e) => (e.what === "helper" || e.what === "not kept in sleep") && e.at >= up && e.at <= until);
  if (said?.what === "not kept in sleep") return `macOS can't do that here (${said.code})`;
  return said ? SAID[said.code] ?? `Yawn's helper failed (${said.code})` : "Yawn's helper never asked macOS for it. It may be an old one";
}

// What woke the Mac for a press that arrived at `at`.
function wokenBy({ at, yawn, sleeps, chip }) {
  const slept = sleeps.findLast((e) => e.what === "sleep" && e.at <= at);
  const woke = slept && sleeps.find((e) => e.what === "wake" && e.at >= slept.at);
  // The sleep log only has whole seconds, and writes some lines a moment late.
  if (!woke || woke.at < at - 10_000) return "The Mac was already awake, so this says nothing about waking.";
  const ports = yawn.filter((e) => e.what === "connected").map((e) => ({ lane: "yawn", port: Number(e.code), from: e.at, server: "" }));
  const cause = causeOf(woke.at, chip, sleeps.filter((e) => e.what === "wake"), ports);
  const long = `after ${Math.round((woke.at - slept.at) / MINUTE)} minutes of sleep`;
  if (cause.lane === "yawn") return `PROVEN: a message on Yawn's own connection woke the Mac at ${clock(woke.at)}, ${long}.`;
  return `The Mac woke at ${clock(woke.at)}, ${long}, but the log ${cause.by ? `names ${cause.by}` : "doesn't say what woke it"}. Not proven.`;
}

// What became of the press at `at`, in plain words. Only the minute is known, so it may have come up to a minute later,
// and the iPhone waits 20 seconds. chip: what readChip found.
export function explain({ at, yawn, sleeps, chip = { handovers: [], wakes: [] }, kept = null }) {
  const near = yawn.filter((e) => e.at >= at - 10_000 && e.at <= at + 90_000);
  const press = near.find((e) => e.what === "press");
  if (press) {
    const answer = near.find((e) => e.what === "answered" && e.at >= press.at);
    return [
      answer ? `The press reached Yawn at ${clock(press.at)}, and it answered after ${((answer.at - press.at) / 1000).toFixed(1)} s.` : `The press reached Yawn at ${clock(press.at)}, but Yawn didn't answer.`,
      wokenBy({ at: press.at, yawn, sleeps, chip }),
      ...(near.some((e) => e.what === "the same press again") ? ["The connection had to be made again on the way."] : []),
      ...(answer ? ["If the iPhone showed an error, the answer got lost on its way back."] : []),
    ];
  }
  const off = near.find((e) => e.what === "ignored a press");
  if (off) return [`The press reached Yawn at ${clock(off.at)}, but the iPhone may not wake this Mac: that is turned off in Yawn's Settings.`];
  const refused = near.find((e) => e.what === "ignored something");
  if (refused) return [`Something arrived at ${clock(refused.at)}, but Yawn refused it. The iPhone may still have an old key, or its clock is wrong.`];

  const before = link(yawn, at);
  if (!before) return [NOTHING];
  if (before.what === "not connected") return [`Yawn had no connection to the server since ${clock(before.at)}: ${reason(before.code)}.`];
  const last = lastBefore(sleeps, at), lost = near.find((e) => e.what === "not connected");
  const dead = lost ? [`The connection turned out to be dead at ${clock(lost.at)}: ${reason(lost.code)}.`] : [];
  if (last?.what !== "sleep") {
    return ["The Mac was awake and connected, but nothing arrived.",
      ...(lost ? dead : ["So the press probably never left the iPhone, or the server refused it. What did the iPhone say?"])];
  }
  const handed = chip.handovers.some((h) => h.port === Number(before.code) && h.at >= last.at - 15_000 && h.at <= at);
  return [`The Mac slept since ${clock(last.at)} and nothing woke it. Yawn thought it was connected since ${clock(before.at)}.`, ...dead,
    before.code === "IPv6" ? `The likely reason: ${IPV6}.`
      : handed ? "macOS had given this connection to the Wi-Fi chip, so the message got lost before it reached the Mac."
      // macOS only keeps the chip's lines for a short time.
      : !chip.handovers.length && !kept ? "macOS had agreed to keep this connection alive, so the message probably got lost on its way. The router may have forgotten the connection."
      : `The likely reason: macOS hadn't given this connection to the Wi-Fi chip${kept ? `: ${kept}` : ""}.`];
}

// Whether it makes sense to start testing: [{ ok, text }]
export function ready({ yawn, kept }) {
  const now = link(yawn, Infinity);
  if (!now) return [{ ok: false, text: NOTHING }];
  if (now.what === "not connected") return [{ ok: false, text: `Not connected since ${clock(now.at)}: ${reason(now.code)}.` }];
  const problem = now.code === "IPv6" ? IPV6 : kept;
  return [
    { ok: true, text: `Connected to the server since ${clock(now.at)}.` },
    problem ? { ok: false, text: `The connection isn't kept alive during sleep: ${problem}.` } : { ok: true, text: "macOS agreed to keep the connection alive during sleep." },
  ];
}

function main() {
  const { values: o } = parseArgs({ options: { at: { type: "string" } } });
  const at = o.at === undefined ? null : pressTime(o.at);
  if (o.at !== undefined && at === null) { console.error("Write the time like this: --at 14:32"); process.exit(1); }
  const read = (...command) => execFileSync(command[0], command.slice(1), { encoding: "utf8", maxBuffer: 1 << 30, stdio: ["ignore", "pipe", "ignore"] });
  const log = (since, until, predicate) => read("/usr/bin/log", "show", "--style", "ndjson", "--info", "--start", new Date(since).toLocaleString("sv-SE"),
    "--end", new Date(until).toLocaleString("sv-SE"), "--predicate", predicate);
  const until = at === null ? Date.now() + 1000 : Math.min(Date.now() + 1000, at + 3 * MINUTE);
  console.log("Reading macOS's logs. This can take a minute.");
  // Yawn's own tests write such lines too, but under another program's name.
  const yawn = readYawn(log(until - 24 * HOUR, until, 'process == "Yawn" AND subsystem == "sh.starlit.yawn" AND category == "iphone"'));
  // The helper asks as soon as a connection is up. After the press it may ask for a new one, which says nothing about this.
  const end = at ?? until, up = lastBefore(yawn.filter((e) => e.what === "connected"), end)?.at;
  const kept = up ? keptAlive({ up, until: end, yawn, installed: existsSync(HELPER), text: log(up, end, 'process == "mDNSResponder" AND (eventMessage CONTAINS "DNSServiceCreateConnection" OR '
    + 'eventMessage CONTAINS "RegisterRecord" OR eventMessage CONTAINS "active record list" OR eventMessage CONTAINS "regrecord_callback")') }) : null;

  if (at === null) {
    const results = ready({ yawn, kept });
    for (const { ok, text } of results) console.log(`${ok ? "ok   " : "WRONG"}  ${text}`);
    const presses = yawn.filter((e) => e.what === "press").slice(-10);
    console.log(presses.length ? `Presses that arrived: ${presses.map((e) => clock(e.at)).join(", ")}` : "No press arrived in the last 24 hours.");
    process.exit(results.every((r) => r.ok) ? 0 : 1);
  }
  const sleeps = readSleepLog(read("/usr/bin/pmset", "-g", "log"));
  const slept = lastBefore(sleeps.filter((e) => e.what === "sleep"), at + MINUTE)?.at ?? at;
  const chip = readChip(log(slept - MINUTE, until, 'process == "kernel" AND (eventMessage CONTAINS "fHandoff data:" OR eventMessage CONTAINS "Wake reason<")'));
  for (const text of explain({ at, yawn, sleeps, chip, kept })) console.log(text);
  console.log("\nAround that time:");
  const lines = [...yawn.map((e) => ({ at: e.at, text: `Yawn: ${e.what}${e.what === "not connected" ? `, ${reason(e.code)}` : ""}` })),
    ...sleeps.map((e) => ({ at: e.at, text: e.what === "sleep" ? "the Mac fell asleep" : `the Mac woke (${e.kind})` }))];
  for (const e of lines.filter((e) => e.at >= at - 20 * MINUTE && e.at <= at + 3 * MINUTE).sort((a, b) => a.at - b.at)) console.log(`  ${clock(e.at)}  ${e.text}`);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) main();
