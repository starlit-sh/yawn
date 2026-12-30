// node --test    (uses a pretend sleep: the test script is frozen for a few seconds, no power settings are touched)
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { once } from "node:events";
import { spawn } from "node:child_process";
import { analyse, plan } from "./analyse.mjs";
import { connect, frame, readFrames } from "../../relay/ws.mjs";
import { startLocal } from "./local-server.mjs";

const round = (id, at, took, lane = "plain") => ({ id, lane, at, forwarded: at, ...(took === null ? {} : { replied: at + took }) });

test("messages survive being split into pieces", () => {
  for (const masked of [true, false]) for (const text of ["hi", "x".repeat(125), "y".repeat(126), "é".repeat(900)]) {
    const got = [];
    let rest = Buffer.alloc(0);
    for (const byte of Buffer.concat([frame(1, text, masked), frame(1, "end", masked)])) {
      rest = readFrames(Buffer.concat([rest, Buffer.from([byte])]), (op, data) => got.push(data.toString()));
    }
    assert.deepEqual(got, [text, "end"]);
  }
});
test("verdicts", () => {
  const sleeps = Array.from({ length: 6 }, (_, i) => [i * 100_000, i * 100_000 + 61_000]);
  const at = (i) => i * 100_000 + 60_000;
  const run = (times) => analyse(times.map((t, i) => round("r" + i, at(i), t)), sleeps).lanes.plain.verdict;
  assert.equal(run([1000, 1000, 1000, 1000, 1000]), "PASS");
  assert.equal(run([1000, 1000, 9000, 1000, 1000]), "SLOW");
  assert.equal(run([1000, null, 1000, 1000, 1000]), "UNRELIABLE");
  assert.equal(run([null, null, null, null, null]), "FAIL");
  assert.equal(run([1000, 1000]), "NOT ENOUGH");
});
test("wakes while already awake are not counted, and clocks that differ are corrected", () => {
  const r = analyse([round("a", 70_000, 100), round("b", 1_050_000, 1000)], [[0, 51_000], [200_000, 300_000]], 1_000_000);
  assert.equal(r.rows[0].asleepFor, null);
  assert.equal(r.rows[1].asleepFor, 50);
});
test("planned gaps stay in range and lanes take turns", () => {
  const list = plan({ start: 0, count: 20, minGap: 180, maxGap: 300, lanes: ["a", "b"] });
  list.forEach((r, i) => {
    const gap = r.at - (i ? list[i - 1].at : 0);
    assert.ok(gap >= 180_000 && gap <= 300_000);
    assert.equal(r.lane, i % 2 ? "b" : "a");
  });
  // The clock offset can end in half a millisecond, and the relay refuses times that aren't whole.
  assert.ok(plan({ start: 0.5, count: 2, minGap: 5, maxGap: 6, lanes: ["a"] }).every((r) => Number.isInteger(r.at)));
});
test("a Mac that says goodbye gets an answer and is no longer connected", { timeout: 15_000 }, async () => {
  const server = await startLocal();
  const headers = { Authorization: "Bearer " + "ab".repeat(32) };
  const socket = net.connect(new URL(server.url).port, "127.0.0.1");
  try {
    socket.write(`GET /mac?lane=main HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: x\r\nAuthorization: ${headers.Authorization}\r\n\r\n`);
    await once(socket, "data");
    socket.write(frame(8, Buffer.from([0x03, 0xe8]), true)); // 1000, a normal close
    const signal = AbortSignal.timeout(2000);
    const [answer] = await once(socket, "data", { signal });
    assert.deepEqual(answer, frame(8, Buffer.from([0x03, 0xe8]), false));
    await once(socket, "close", { signal });
    const message = { v: 1, type: "wake", ts: Math.floor(Date.now() / 1000), nonce: "0".repeat(32), lane: "main", proof: "0".repeat(64) };
    const reply = await fetch(server.url + "/send", { method: "POST", headers, body: JSON.stringify(message) });
    assert.equal((await reply.json()).error, "mac_not_connected");
  } finally { socket.destroy(); server.stop(); }
});
test("a Mac whose connection just ends is no longer connected", { timeout: 5000 }, async () => {
  const server = await startLocal();
  try {
    await new Promise((done) => {
      const link = connect(server.url.replace("http", "ws") + "/mac?lane=main", { headers: { Authorization: "Bearer " + "ab".repeat(32) }, onOpen: () => link.close(), onClose: done });
    });
    const [mac] = server.macs.values();
    for (let i = 0; i < 40 && mac.sockets.size; i++) await new Promise((r) => setTimeout(r, 50));
    assert.equal(mac.sockets.size, 0);
  } finally { server.stop(); }
});
test("whole run with a pretend sleep", { timeout: 60_000 }, async () => {
  const server = await startLocal();
  const log = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "yawn-")), "run.log");
  const child = spawn(process.execPath, [new URL("run.mjs", import.meta.url).pathname,
    "--url", server.url, "--rounds", "2", "--min", "8", "--max", "8", "--log", log, "--no-sleep-log"]);
  let text = "";
  child.stdout.on("data", (d) => (text += d));
  child.stderr.on("data", (d) => (text += d));
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  while (!text.includes("Ready.")) { assert.equal(child.exitCode, null, text); await wait(50); }
  await wait(2000);
  child.kill("SIGSTOP");               // "asleep" from 2 s to 9 s; round 1 is sent at 8 s
  await wait(7000);
  child.kill("SIGCONT");
  await wait(9000);                    // round 2 is sent at 16 s, while "awake"
  const { rounds } = (await [...server.macs.values()][0].core.results()).body;
  child.kill("SIGKILL");
  server.stop();
  const saved = fs.readFileSync(log, "utf8");
  assert.match(saved, /slept \d/);
  const took = rounds.map((r) => r.replied - r.forwarded);
  assert.ok(took[0] > 500 && took[0] < 2500, `round 1 took ${took[0]}`);
  assert.ok(took[1] < 500, `round 2 took ${took[1]}`);
});
