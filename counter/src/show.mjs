// Shows the counter's numbers, on a page in the browser or with --text. Started by show-numbers.command.
// It downloads a copy of the counter's storage with the Cloudflare login that wrangler has on this Mac. Cloudflare makes the
// copy without waking the counter, and nothing done to it here changes the real one:
// https://developers.cloudflare.com/durable-objects/observability/export-database/
import { execFile } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const run = promisify(execFile);
const here = path.dirname(fileURLToPath(import.meta.url)), relay = path.join(here, "../../relay");
const CLOUDFLARE = process.env.CLOUDFLARE_API_BASE_URL ?? "https://api.cloudflare.com/client/v4";
/** Something that whoever runs this can do something about. */
class Problem extends Error {}

// Only --json keeps the login out of wrangler's log files. It goes from there into this program's memory and nowhere else.
async function login() {
  const wrangler = path.join(relay, "node_modules/wrangler/bin/wrangler.js");
  if (!fs.existsSync(wrangler)) throw new Problem("Run `npm ci` in relay/ first.");
  try {
    const { stdout } = await run(process.execPath, [wrangler, "auth", "token", "--json"], { cwd: relay, timeout: 30_000, env: { ...process.env, WRANGLER_WRITE_LOGS: "false", WRANGLER_SEND_METRICS: "false" } });
    const { token } = JSON.parse(stdout);
    if (token) return token;
  } catch {}  // What went wrong could have the login in it, so it isn't shown.
  throw new Problem("No Cloudflare login. If you're online, run `npx wrangler login` in relay/.");
}

/** Every day with a message, the oldest first: [{ day: "2030-01-31", macs: 3, new: 1, versions: { "1.0.0": 3 } }] */
export async function fromCounter(token) {
  const get = async (address) => {
    const ask = () => fetch(CLOUDFLARE + address, { headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(30_000) });
    // Twice, because a Mac that has just woken up may lose its first connection.
    const answer = await ask().catch(ask).catch(() => { throw new Problem("Cloudflare can't be reached."); });
    if (answer.ok || answer.status === 404) return answer;
    throw new Problem(answer.status === 401 || answer.status === 403 ? "Cloudflare refused this login. Run `npx wrangler login` in relay/." : `Cloudflare answered ${answer.status}. Try again in a minute.`);
  };
  const list = async (address) => (await (await get(address)).json()).result ?? [];
  for (const { id: account } of await list("/accounts")) {
    const objects = `/accounts/${account}/workers/durable_objects/namespaces`;
    const counter = (await list(`${objects}?per_page=1000`)).find((each) => each.script === "yawn-counter" && each.class === "Counts" && !each.preview);
    if (!counter) continue;
    const copy = await get(`${objects}/${counter.id}/export?durable_object_name=all&jurisdiction=none`);
    return copy.status === 404 ? [] : read(Buffer.from(await copy.arrayBuffer()));  // Before the first Mac there's nothing to copy.
  }
  throw new Problem("This Cloudflare login has no worker called yawn-counter.");
}

async function read(zip) {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), "yawn-numbers-"));
  try {
    fs.writeFileSync(path.join(folder, "copy.zip"), zip);
    await run("/usr/bin/unzip", ["-q", "copy.zip"], { cwd: folder });
    if (fs.existsSync(path.join(folder, "INCOMPLETE.txt"))) throw new Problem("Cloudflare's copy isn't complete. Try again in a minute.");
    // The newest rows are in a second file, main.sqlite-wal. SQLite finds it by itself.
    const { stdout } = await run("/usr/bin/sqlite3", ["-json", "main.sqlite", "SELECT day, version, messages, new_macs FROM counts ORDER BY day, version"], { cwd: folder, maxBuffer: 1e9 });
    const days = new Map();
    for (const { day, version, messages, new_macs } of JSON.parse(stdout || "[]")) {
      if (!days.has(day)) days.set(day, { day, macs: 0, new: 0, versions: {} });
      const one = days.get(day);
      one.macs += messages;
      one.new += new_macs;
      one.versions[version] = messages;
    }
    return [...days.values()];
  } catch (error) {
    throw error instanceof Problem ? error : new Problem("Cloudflare's copy can't be read. Try again in a minute.");
  } finally { fs.rmSync(folder, { recursive: true, force: true }); }
}

/** How often each file was downloaded until now and how many stars there are, or null if GitHub doesn't say. Everybody can see this. */
export async function fromGitHub() {
  const ask = async (address) => {
    const answer = await fetch("https://api.github.com/repos/starlit-sh/yawn" + address, { headers: { Accept: "application/vnd.github+json", "User-Agent": "yawn-numbers" }, signal: AbortSignal.timeout(10_000) });
    if (!answer.ok) throw new Error(String(answer.status));
    return answer.json();
  };
  try {
    const [{ stargazers_count: stars }, releases] = await Promise.all([ask(""), ask("/releases?per_page=100")]);
    const files = releases.flatMap(({ tag_name, assets }) => assets.map(({ name, download_count }) => [`${tag_name}/${name}`, download_count]));
    // Not appcast.xml: each Yawn that updates itself reads it, also where the count is switched off.
    return { stars, downloads: Object.fromEntries(files.filter(([name]) => /\/(Yawn-[\d.]+\.zip|install\.sh)$/.test(name))) };
  } catch { return null; }
}

const downloadsOf = (github, ending) => github && Object.entries(github.downloads).reduce((sum, [name, count]) => name.endsWith(ending) ? sum + count : sum, 0);
const dayOf = (time) => new Date(time).toISOString().slice(0, 10);

/** The page is a file with the numbers in it. It needs no server and no login. */
export function page({ at, days, github }) {
  const numbers = JSON.stringify({ at, days, downloads: downloadsOf(github, ".zip") }).replaceAll("<", "\\u003c");
  return fs.readFileSync(path.join(here, "numbers.html"), "utf8").replace("const saved = null;", () => `const saved = ${numbers};`);
}

export function text({ at, days, github, history = {} }) {
  const on = (time) => days.find(({ day }) => day === dayOf(time)) ?? { macs: 0, new: 0 }, today = on(at), yesterday = on(at - 864e5), isToday = dayOf(at) === dayOf(Date.now());
  return [
    `Numbers from ${new Date(at).toLocaleString("en-GB", { dateStyle: "medium", timeStyle: "short" })}. A day begins at midnight UTC.`,
    `Macs set up with Yawn: ${days.reduce((sum, day) => sum + day.new, 0)}, ${today.new} of them ${isToday ? "today" : "that day"}`,
    `Macs that used it: ${today.macs} ${isToday ? "so far today" : "that day"}, ${yesterday.macs} ${isToday ? "yesterday" : "the day before"}`,
    github ? `GitHub: ${downloadsOf(github, ".zip")} downloads with updates, ${downloadsOf(github, "install.sh")} of install.sh, ${github.stars} stars` : "GitHub didn't answer.",
    "", "Day         Used   New  Versions",
    ...days.slice(-14).map(({ day, macs, new: fresh, versions }) => `${day}${String(macs).padStart(6)}${String(fresh).padStart(6)}  ${Object.entries(versions).map(([name, count]) => `${name}: ${count}`).join(", ")}`),
    "", "Day         Downloads  Stars  (GitHub, up to that day, only for days on which this was asked)",
    ...Object.entries(history).slice(-14).map(([day, then]) => `${day}${String(downloadsOf(then, ".zip")).padStart(11)}${String(then.stars).padStart(7)}`),
  ].join("\n") + "\n";
}

/** Asks both, and keeps the answer in `folder`. Without the counter's numbers, these are the ones from the last time.
 * GitHub only says how it is now, so its last answer of each day stays in `history`. */
export async function latest(folder, counter, gitHub) {
  const file = path.join(folder, "numbers.json"), before = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, "utf8")) : null;
  const [days, github] = await Promise.all([counter.catch((error) => error), gitHub]);
  if (days instanceof Error) {
    if (!(days instanceof Problem)) throw days;
    if (!before) throw new Problem(`${days.message} There are no numbers from an earlier time either.`);
    return { ...before, problem: days.message };
  }
  const at = Date.now(), history = { ...before?.history, ...(github && { [dayOf(at)]: github }) };
  const now = { at, days, github, history };
  save(file, JSON.stringify(now));
  return now;
}
/** Only for whoever runs this, and never half written. */
export function save(file, content) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  fs.writeFileSync(file + ".new", content, { mode: 0o600 });
  fs.renameSync(file + ".new", file);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const folder = path.join(os.homedir(), "Library/Application Support/yawn-numbers");
  try {
    const numbers = await latest(folder, login().then(fromCounter), fromGitHub());
    if (numbers.problem) console.error(`${numbers.problem} These are the numbers from the last time.`);
    if (process.argv.includes("--text")) process.stdout.write(text(numbers));
    else {
      const file = path.join(folder, "numbers.html");
      save(file, page(numbers));
      await run("open", [file]);
    }
  } catch (error) {
    if (!(error instanceof Problem)) throw error;
    console.error(error.message);
    process.exitCode = 1;
  }
}
