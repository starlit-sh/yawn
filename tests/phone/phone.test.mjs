// node --test tests/phone/    (made-up log lines only; nothing is read from this Mac)
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { explain, keptAlive, pressTime, readYawn, ready } from "./why.mjs";

const at = (time) => new Date(`2030-01-02T${time}`).getTime();
const yawn = (...lines) => lines.map(([time, text]) => { const [what, code] = text.split(": "); return { at: at(time), what, code }; });
const up = ["12:00:00", "connected: 50002"], press = ["12:30:41", "press"], answered = ["12:30:42", "answered"];
const asleep = { at: at("12:05:00"), what: "sleep" }, woke = { at: at("12:30:41"), what: "wake", kind: "network" };
const handovers = [{ at: at("12:04:59"), seconds: 180, port: 50002 }];
const message = (toPort) => ({ handovers, wakes: [{ at: at("12:30:40"), reason: "E_RX_IP_PACKET", packet: { from: "203.0.113.7", toPort } }] });
const why = (lines, more = {}) => explain({ at: at("12:30:00"), yawn: yawn(...lines), sleeps: [asleep], ...more }).join(" ");

test("reads Yawn's lines and skips everything else", () => {
  const line = (eventMessage) => JSON.stringify({ timestamp: "2030-01-02 12:00:00.500000+0000", eventMessage });
  assert.deepEqual(readYawn([line("connected: 50002"), "{broken", line("press"), '{"count":2,"finished":1}', ""].join("\n")), [
    { at: Date.parse("2030-01-02T12:00:00.500Z"), what: "connected", code: "50002" },
    { at: Date.parse("2030-01-02T12:00:00.500Z"), what: "press", code: undefined },
  ]);
});
test("a time is today, or yesterday if it hasn't come yet", () => {
  const now = at("14:00:00");
  assert.equal(pressTime("9:05", now), at("09:05:00"));
  assert.equal(pressTime("13:59:30", now), at("13:59:30"));
  assert.equal(new Date(pressTime("23:10", now)).getDate(), 1);
  for (const bad of ["24:00", "9", "9:5", "noon", ""]) assert.equal(pressTime(bad, now), null);
});
test("it only calls a wake proven if the Wi-Fi chip names Yawn's own connection", () => {
  const worked = (more) => why([up, press, answered], { sleeps: [asleep, woke], ...more });
  assert.match(worked({ chip: message(50002) }), /answered after 1\.0 s.*PROVEN.*woke the Mac at 12:30:41, after 26 minutes of sleep/);
  assert.match(worked({ chip: message(50001) }), /names another connection.*Not proven/);
  assert.match(worked({}), /names the network.*Not proven/);
  assert.match(worked({ sleeps: [asleep, { ...woke, kind: "person" }] }), /Not proven/);
  // Woken 5 minutes before the press, or never asleep.
  assert.match(worked({ sleeps: [asleep, { ...woke, at: at("12:25:00") }], chip: message(50002) }), /already awake/);
  assert.match(worked({ sleeps: [] }), /already awake/);
});
test("a press that arrived, but not smoothly", () => {
  assert.match(why([up, press, ["12:30:43", "connected: 50003"], ["12:30:43", "the same press again"], ["12:30:44", "answered"]]), /made again/);
  assert.match(why([up, press]), /didn't answer/);
  assert.match(why([up, ["12:30:41", "ignored something"]]), /old key/);
  assert.match(why([up, ["12:30:41", "ignored a press"]]), /turned off in Yawn's Settings/);
});
test("a press that never arrived", () => {
  assert.match(why([up, ["12:20:00", "not connected: noAddress"]]), /no connection to the server since 12:20:00.*no internet/);
  assert.match(why([up]), /slept since 12:05:00 and nothing woke it.*had agreed to keep.*got lost on its way/);        // the chip's lines are gone
  assert.match(why([up], { kept: "Yawn's helper didn't answer" }), /hadn't given.*helper didn't answer\.$/);
  assert.match(why([up], { chip: { handovers, wakes: [] } }), /macOS had given/);
  assert.match(why([up], { chip: { handovers: [{ ...handovers[0], port: 50001 }], wakes: [] } }), /macOS hadn't given/);     // only another program's
  assert.match(why([["12:00:00", "connected: IPv6"]]), /IPv6/);
  assert.match(why([up], { sleeps: [] }), /awake and connected, but nothing arrived.*What did the iPhone say/);
  assert.match(why([up, ["12:31:00", "not connected: timeout"]]), /turned out to be dead at 12:31:00/);
  assert.match(why([]), /wasn't open/);
  // Another press much later isn't this one.
  assert.match(why([up, ["12:40:00", "press"], ["12:40:01", "answered"]]), /nothing woke it/);
});
test("whether the helper and macOS keep the connection alive", () => {
  // As macOS 27 writes it, with the helper's name cut short.
  const asked = (id, program = "sh.starlit.yawn") => [
    `[${id}] DNSServiceCreateConnection START PID[77](${program})`,
    `[${id}->Rec0] DNSServiceRegisterRecord START -- name: <private> <dn:${id}==>, type: NULL, flags: 0x20, interface index: 0, client pid: 77 (${program}), name hash: <dn:${id}==>`,
    `mDNS_Register_internal: adding to active record list -- name: <private> <dn:${id}==>, type: NULL, rdata: <private> <rd:abc>`];
  const kept = (lines, said = [], more = {}) => keptAlive({ up: at("12:00:00"), yawn: yawn(...said), installed: true,
    text: lines.map((eventMessage) => JSON.stringify({ eventMessage })).join("\n"), ...more });
  const refused = ["12:00:01", "helper: refused"];
  assert.equal(kept(asked("R1")), null);
  assert.equal(kept(asked("R1"), [refused]), null);       // it asks again every minute
  assert.match(kept(asked("R1").slice(0, 2)), /did not keep it/);
  assert.match(kept(asked("R1"), [], { installed: false }), /isn't installed/);
  assert.match(kept([], [refused]), /helper refused/);
  assert.match(kept(asked("R1", "apsd"), [refused, ["12:01:01", "helper: noAnswer"]]), /didn't answer/);
  assert.match(kept([], [["12:00:01", "helper: notOnScreen"]]), /user on screen/);
  assert.match(kept([], [["12:00:01", "not kept in sleep: VPN or cable"]]), /can't do that here \(VPN or cable\)/);
  assert.match(kept([], [["11:59:00", "helper: refused"], ["12:30:00", "helper: refused"]], { until: at("12:20:00") }), /never asked/);  // about other connections
});
test("whether testing can start", () => {
  const ok = (lines, kept = null) => ready({ yawn: yawn(...lines), kept }).map((r) => r.ok);
  assert.deepEqual(ok([up]), [true, true]);
  assert.deepEqual(ok([up], "held back"), [true, false]);
  assert.deepEqual(ok([["12:00:00", "connected: IPv6"]]), [true, false]);
  assert.deepEqual(ok([up, ["12:10:00", "not connected: timeout"]]), [false]);
  assert.deepEqual(ok([]), [false]);
});
test("it knows every line and reason that Yawn writes", () => {
  const source = (name) => fs.readFileSync(new URL(`../../Sources/${name}.swift`, import.meta.url), "utf8");
  const link = source("YawnLink/Connection") + source("YawnLink/PhoneLink") + source("Yawn/Real"), script = fs.readFileSync(new URL("why.mjs", import.meta.url), "utf8");
  const lines = [...new Set([...link.matchAll(/\b(?:log|macOSLog)\("([^":]+)/g)].map((m) => m[1]))];
  assert.deepEqual(lines.sort(), ["answered", "connected", "helper", "ignored a press", "ignored something", "not connected", "not kept in sleep", "press", "the same press again"]);
  for (const line of lines) assert.ok(script.includes(`"${line}"`), line);
  const cases = /enum LinkFailure[^{]*\{([\s\S]*?)\n\}/.exec(link)[1].replace(/\/\/.*/g, "").match(/\w+(?=\(|,|\n)/g).filter((w) => !["case", "OSStatus", "tls"].includes(w));
  assert.ok(cases.length > 8, cases.join());
  for (const name of cases) assert.match(script, new RegExp(`\\n  ${name}: `), name);
});
