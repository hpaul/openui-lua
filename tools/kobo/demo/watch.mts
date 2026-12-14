// A plain live feed of what happens on the Kobo canvas and in the bridge,
// for a terminal pane next to the mirror while recording a demo.
// Development tooling: run it with tools/kobo/watch.sh.
//
// Two sources, one line per event, local times, in time order:
//   kobo    KOReader's log on the Kobo (crash.log, lines "openui ...:"),
//           followed over SSH with tail -F (read only);
//   bridge  the bridge's event log, .local/kobo-events.jsonl (tools/bridge).
// Lines are held for HOLD_MS so the two sources come out in order (the
// Kobo's tail looks once a second). When an answer is complete, the
// components it shows are read from its card file on the Kobo.

import { spawn, type ChildProcess } from "node:child_process";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { kobo, koboRun, KOREADER, RECONNECT_HINT } from "./ssh.mts";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(HERE, "../../..");
const EVENTS = join(REPO, ".local/kobo-events.jsonl");
const HOLD_MS = 1200;

const USAGE = `usage: tools/kobo/watch.sh [HOST] [--last N] [--all]
  HOST       the Kobo's address (default: $KOBO_HOST); without one, only the bridge
  --last N   start with the last N lines of each log (default 0: only new ones)
  --all      also show the lines it does not know (raw)`;

interface Options {
  host: string;
  last: number;
  all: boolean;
}

function parseArgs(argv: string[]): Options {
  const o: Options = { host: process.env["KOBO_HOST"] ?? "", last: 0, all: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i] ?? "";
    if (a === "--last") o.last = Number(argv[++i]);
    else if (a === "--all") o.all = true;
    else if (a === "-h" || a === "--help") {
      process.stdout.write(`${USAGE}\n`);
      process.exit(0);
    } else if (a.startsWith("-")) {
      process.stderr.write(`unknown option ${a}\n${USAGE}\n`);
      process.exit(2);
    } else o.host = a;
  }
  if (!(o.last >= 0)) o.last = 0;
  return o;
}

const opts = parseArgs(process.argv.slice(2));
const color = process.stdout.isTTY && !process.env["NO_COLOR"];
const paint = (code: string, s: string) => (color ? `\x1b[${code}m${s}\x1b[0m` : s);

// ---------------------------------------------------------------- output in time order

interface Line {
  t: number; // ms, this Mac's clock
  src: "kobo" | "bridge" | "watch";
  text: string;
  level: "info" | "minor" | "error";
  seq: number;
}

const held: Line[] = [];
let seq = 0;

function emit(t: number, src: Line["src"], text: string, level: Line["level"] = "info"): void {
  held.push({ t, src, text, level, seq: seq++ });
}

function hhmmss(t: number): string {
  const d = new Date(t);
  return [d.getHours(), d.getMinutes(), d.getSeconds()].map((n) => String(n).padStart(2, "0")).join(":");
}

function print(l: Line): void {
  const src = l.src.padEnd(6);
  const tag = l.src === "kobo" ? paint("33", src) : l.src === "bridge" ? paint("36", src) : paint("2", src);
  const short = l.text.replace(/\bink-\d{6,}-(\d+)/g, "ink-$1"); // ink card ids carry a long timestamp
  const text = l.level === "error" ? paint("31", short) : l.level === "minor" ? paint("2", short) : short;
  process.stdout.write(`${paint("2", hhmmss(l.t))} ${tag} ${text}\n`);
}

// With --last, the Kobo's old lines come over SSH a few seconds after the bridge's: wait for them once.
const replayUntil = opts.last > 0 && opts.host ? Date.now() + 5000 : 0;
setInterval(() => {
  if (Date.now() < replayUntil) return;
  const due = Date.now() - HOLD_MS;
  held.sort((a, b) => a.t - b.t || a.seq - b.seq);
  while (held.length && (held[0]?.t ?? Infinity) <= due) print(held.shift() as Line);
}, 200);

// ---------------------------------------------------------------- the Kobo's log

/** Kobo log times are its local time, to the second: Kobo local fields -> this Mac's clock. */
let koboTz = 0; // ms to subtract from "local fields read as UTC" to get Unix time
let koboSkew = 0; // Kobo clock minus this Mac's clock, ms (0 when under 2 s)

async function koboClock(host: string): Promise<boolean> {
  const r = await koboRun(host, `date +%s; date '+%Y %m %d %H %M %S'`, 8000);
  const [epoch, fields] = r.out.trim().split("\n");
  const f = (fields ?? "").split(" ").map(Number);
  if (r.code !== 0 || !epoch || f.length !== 6) return false;
  const asUtc = Date.UTC(f[0] ?? 0, (f[1] ?? 1) - 1, f[2] ?? 1, f[3] ?? 0, f[4] ?? 0, f[5] ?? 0);
  koboTz = asUtc - Number(epoch) * 1000;
  const skew = Number(epoch) * 1000 - Date.now();
  koboSkew = Math.abs(skew) >= 2000 ? skew : 0;
  return true;
}

const KOBO_LINE = /^(\d\d)\/(\d\d)\/(\d\d)-(\d\d):(\d\d):(\d\d) (\w+)\s+(.*?)\s*$/;

/** The time of a Kobo log line on this Mac's clock (the middle of its second). */
function koboTime(m: RegExpExecArray): number {
  const n = (i: number) => Number(m[i]);
  return Date.UTC(2000 + n(3), n(1) - 1, n(2), n(4), n(5), n(6)) - koboTz - koboSkew + 500;
}

let lastPen = { text: "", t: 0 };
/** The answer card the Kobo streams into now (from "placed"), for the batch lines that carry no id. */
let streaming: { id: string; t: number } | undefined;
const describedAnswers = new Set<string>();

type Rule = [RegExp, (m: RegExpExecArray, t: number) => string | [string, Line["level"]] | null];

const CANVAS_RULES: Rule[] = [
  [/^new ink card (\S+) at/, (m) => `new ink card ${m[1]}`],
  [/^auto-answer, the pen left ([\d.]+) s ago: asking about page (\S+)/, (m) => `pen rested ${m[1]} s: ${m[2]} is written, asking`],
  [/^auto-answer cancelled/, () => ["auto-answer cancelled: the user writes more", "minor"]],
  [/^asked Claude about page (\S+)( \(auto\))?\s+space (\d+) lines/, (m) => `ask sent for ${m[1]} (room for ${m[3]} lines)`],
  [/^asked Claude about page (\S+)/, (m) => `ask sent for ${m[1]}`],
  [/^ask, Claude writes an edit of page (\S+)/, (m) => `the bridge took the ask: Claude edits ${m[1]}`],
  [/^ask, Claude writes page (\S+)/, (m) => `the bridge took the ask: Claude writes ${m[1]}`],
  [/^ask, the agent that listens answers page (\S+)/, (m) => `the bridge took the ask: the listening agent answers ${m[1]}`],
  [/^ask failed: (.*)/, (m) => [`ask failed: ${m[1]}`, "error"]],
  [/^ask ignored, (.*)/, (m) => [`ask ignored: ${m[1]}`, "minor"]],
  [/^ask, (no page PNG|could not encode).*/, (m) => [`ask failed: ${m[0]}`, "error"]],
  [/^remote page (\S+)/, () => null],
  [/^remote edit (\S+) of page (\S+)/, (m) => `edit ${m[1]} of ${m[2]} arriving`],
  [
    /^page (\S+) \((\w+)\) placed at \S+ \((.*)\)(?:, answers (\S+))?/,
    (m, t) => {
      streaming = { id: m[1] ?? "", t };
      return `${m[2] === "answer" ? "answer" : m[2]} ${m[1]} placed: ${(m[3] ?? "").replace(/\)$/, "")}`;
    },
  ],
  [
    /^batch (\d+) at ([\d.]+)s\s+\+(\d+) ~(\d+) -(\d+)(\s+final)?/,
    (m) => {
      const id = streaming?.id;
      // No answer was placed before it: a page the gallery (or paper) laid out, not an answer.
      if (!id) return [`page drawn in ${Number(m[2]).toFixed(1)} s`, "minor"];
      if (!m[6]) return [`streaming${id ? ` ${id}` : ""}: batch ${m[1]}, +${m[3]} parts`, "minor"];
      if (id && opts.host) setTimeout(() => void describeAnswer(id), 3000); // the card file is saved 2 s after the last change
      streaming = undefined;
      return `answer${id ? ` ${id}` : ""} drawn: ${m[1]} batches in ${Number(m[2]).toFixed(1)} s`;
    },
  ],
  [/^card (\S+) grew: (\d+) cards below pushed down/, (m) => `card ${m[1]} grew, ${m[2]} cards below moved down`],
  [/^pan( \(cancelled\))?: (\d+) frames, first after (\d+) ms/, (m) => [`pan${m[1] ?? ""}: ${m[2]} frames, first after ${m[3]} ms`, "minor"]],
  [/^select none/, () => ["deselect", "minor"]],
  [/^select (\S+)/, (m) => `select ${m[1]}`],
  [/^carry start (\S+) by (\S+)/, (m) => `picked up ${m[1]} (${m[2]})`],
  [/^carry pan (\S+)/, (m) => [`pan carrying ${m[1]}`, "minor"]],
  [/^drop (\S+) at (-?\d+),(-?\d+) \((.*)\)/, (m) => `put down ${m[1]} at ${m[2]},${m[3]} (${m[4]})`],
  [/^drop (\S+) nudged by (-?\d+),(-?\d+)/, (m) => [`${m[1]} nudged ${m[2]},${m[3]} px off the cards it covered`, "minor"]],
  [/^delete asked: (\S+) by (\S+)/, (m) => `delete ${m[1]}? asked (${m[2]})`],
  [/^delete kept: (\S+)/, (m) => `kept ${m[1]}`],
  [/^deleted \S+ by empty/, () => null], // the "ink card ... is empty" line says it
  [/^deleted (\S+) by (\S+)/, (m) => `deleted ${m[1]} (${m[2]})`],
  [/^delete mark tapped/, () => null],
  [/^ink of card (\S+) put back/, (m) => [`ink of ${m[1]} put back`, "minor"]],
  [/^ask about card (\S+) cancelled: the card was deleted/, (m) => `ask about ${m[1]} cancelled: card deleted`],
  [/^page (\S+) dropped: it answers a deleted card/, (m) => [`late answer ${m[1]} dropped`, "minor"]],
  [/^clear asked/, () => "clear canvas? asked"],
  [/^clear kept/, () => "canvas kept"],
  [/^canvas cleared, archived as (\S+)/, (m) => `canvas cleared, archived as ${(m[1] ?? "").replace(/^.*\/archive\//, "archive/")}`],
  [/^cancel_drag (\S+)/, (m) => [`drag of ${m[1]} cancelled`, "minor"]],
  [/^event (\S+) (.*)/, (m) => `press: ${m[2]} (sent to the agent)`],
  [/^press ignored, (.*)/, (m) => [`press ignored: ${m[1]}`, "minor"]],
  [/^ink card (\S+) is empty: removed/, (m) => [`empty ink card ${m[1]} removed`, "minor"]],
  [/^(\d+) cards, camera .*first frame (\d+) ms/, (m) => `canvas opened: ${m[1]} cards, first frame ${m[2]} ms`],
  [/^closed:/, () => "canvas closed"],
  [/^remote connected/, () => "connected to the bridge"],
  [/^remote retrying (.*)/, (m) => [`bridge not reachable, retrying: ${m[1]}`, "error"]],
  [/^remote send failed: (.*)/, (m) => [`send to the bridge failed: ${m[1]}`, "error"]],
  [/^remote, the bridge started a new document/, () => "the bridge started a new document"],
  [/^openui error (.*)/, (m) => [`OpenUI error: ${m[1]}`, "error"]],
  [/could not be (drawn|laid out)|cannot become an ink card/, (m) => [m.input, "error"]],
  [/^spinner \S+ \((\w+)\) at/, (m) => [`spinner "${m[1]}" shown`, "minor"]],
];

function koboLine(raw: string): void {
  const m = KOBO_LINE.exec(raw);
  if (!m) return;
  const level = m[7] ?? "";
  const msg = m[8] ?? "";
  const t = koboTime(m);
  const head = /^openui (canvas|paper|pen):\s?(.*)$/.exec(msg);
  if (!head) {
    if ((level === "ERROR" || level === "WARN") && /openui|canvas/i.test(msg) && !/is deprecated/.test(msg)) emit(t, "kobo", msg, "error");
    else if (opts.all && /openui/.test(msg)) emit(t, "kobo", msg, "minor");
    return;
  }
  const body = head[2] ?? "";
  if (head[1] === "pen") {
    const g = /^(\S+) -> (.+)$/.exec(body);
    if (!g) {
      if (opts.all) emit(t, "kobo", `pen: ${body}`, "minor");
      return;
    }
    if (g[2] === "nothing" && !opts.all) return;
    const text = `pen: ${g[1]} -> ${g[2]}`;
    // A word written stroke by stroke: one line per burst.
    if (text === lastPen.text && t - lastPen.t < 8000 && !opts.all) {
      lastPen.t = t;
      return;
    }
    lastPen = { text, t };
    emit(t, "kobo", text, "minor");
    return;
  }
  for (const [re, fn] of CANVAS_RULES) {
    const r = re.exec(body);
    if (!r) continue;
    const out = fn(r, t);
    if (out === null) return;
    const [text, lv] = typeof out === "string" ? [out, level === "WARN" || level === "ERROR" ? "error" : "info"] : out;
    emit(t, "kobo", text, lv as Line["level"]);
    return;
  }
  if (level === "WARN" || level === "ERROR") emit(t, "kobo", body, "error");
  else if (opts.all) emit(t, "kobo", body, "minor");
}

/** The component names an answer card shows, from its card file on the Kobo (read only). */
async function describeAnswer(id: string): Promise<void> {
  if (describedAnswers.has(id) || asking.has(id) || !/^[\w.-]+$/.test(id)) return;
  asking.add(id);
  const r = await koboRun(
    opts.host,
    `f=$(grep -l '"id":"${id}"' ${KOREADER}/openui-canvas/p*.json ${KOREADER}/openui-doc/p*.json 2>/dev/null | head -1); [ -n "$f" ] && cat "$f"`,
    8000,
  );
  asking.delete(id);
  if (r.code !== 0) return;
  let text = "";
  try {
    text = String((JSON.parse(r.out) as { text?: unknown }).text ?? "");
  } catch {
    return;
  }
  const names = components(text);
  if (!names.length) return; // not saved yet: the next trigger (the bridge's "done") tries again
  describedAnswers.add(id);
  emit(Date.now(), "kobo", `answer ${id} shows ${names.join(", ")}`);
}
const asking = new Set<string>();

/** Component names in OpenUI Lang text, in order, once each (calls of capitalised names outside strings). */
export function components(text: string): string[] {
  const code = text.replace(/"(?:[^"\\]|\\.)*"/g, '""');
  const seen = new Set<string>();
  for (const m of code.matchAll(/\b([A-Z][A-Za-z0-9]*)\s*\(/g)) seen.add(m[1] ?? "");
  return [...seen].filter(Boolean);
}

let koboTail: ChildProcess | undefined;
let koboLost = false;

async function followKobo(first: boolean): Promise<void> {
  if (!(await koboClock(opts.host))) {
    if (!koboLost) {
      koboLost = true;
      emit(Date.now(), "watch", `cannot reach the Kobo at ${opts.host}; retrying every 5 s. ${RECONNECT_HINT}`, "error");
    }
    setTimeout(() => void followKobo(false), 5000);
    return;
  }
  if (koboLost) emit(Date.now(), "watch", "the Kobo answers again", "minor");
  koboLost = false;
  // busybox tail -F: follows crash.log across KOReader's restarts.
  koboTail = kobo(opts.host, `exec tail -n ${first ? opts.last : 0} -F ${KOREADER}/crash.log 2>/dev/null`);
  lines(koboTail, koboLine);
  koboTail.on("close", () => {
    koboTail = undefined;
    if (closing) return;
    koboLost = true;
    emit(Date.now(), "watch", `lost the Kobo's log; retrying every 5 s. ${RECONNECT_HINT}`, "error");
    setTimeout(() => void followKobo(false), 5000);
  });
}

// ---------------------------------------------------------------- the bridge's event log

type Ev = Record<string, unknown>;
const askedAt = new Map<string, number>();
const str = (v: unknown) => (v === undefined ? "" : String(v));

function bridgeText(e: Ev, t: number): string | [string, Line["level"]] | null {
  const page = str(e["page"]);
  switch (e["ev"]) {
    case "connect":
      return [`the Kobo connected from ${str(e["from"])}`, "minor"];
    case "disconnect":
      return [`the Kobo went quiet for ${str(e["quiet_s"])} s: disconnected`, "minor"];
    case "gesture":
      return null; // the Kobo's own pen line says it
    case "ask": {
      askedAt.set(page, t);
      const who = e["to"] === "agent" ? "the listening agent" : "Claude thinking...";
      const why = e["action"] !== undefined ? "a press on" : "the ink of";
      return `ask received for ${why} ${page}${e["png"] ? ` (${str(e["png"])} picture)` : ""} -> ${who}`;
    }
    case "page": {
      if (e["live"]) {
        const asked = [...askedAt.values()].pop();
        const after = asked !== undefined ? ` (${((t - asked) / 1000).toFixed(1)} s after the ask)` : "";
        return `Claude starts writing ${page}${after}, streaming to the Kobo`;
      }
      return `page ${page} sent by ${str(e["by"])} (${str(e["chars"])} characters)`;
    }
    case "answer": {
      const to = str(e["to"]);
      askedAt.delete(to);
      if (opts.host) setTimeout(() => void describeAnswer(page), 3500);
      return `done in ${str(e["s"])} s: ${page}, ${str(e["chars"])} characters (first text after ${str(e["first_s"])} s)`;
    }
    case "delivered":
      return [`the Kobo has all of ${page}`, "minor"];
    case "edit":
      return `${str(e["by"])} edits ${page}${e["live"] ? ", streaming to the Kobo" : ""}`;
    case "edited":
      return `edit ${str(e["edit"])} of ${page} done (${str(e["chars"])} characters)`;
    case "action":
      return `press on the Kobo: ${str(e["message"]) || str(e["type"])}${e["form"] ? ` (form ${str(e["form"])}, ${str(e["fields"])} fields)` : ""}`;
    case "page-report":
      return [`the Kobo reports ${page}: ${str(e["change"]) || "changed"}`, "minor"];
    case "ask-error":
      return [`ask on ${page} failed: ${str(e["message"])}`, "error"];
    case "edit-error":
      return [`edit of ${page} failed: ${str(e["message"])}`, "error"];
    case "new-document":
      return "new document";
    case "document-archived":
      return [`the Kobo archived its document (${str(e["archived"])} pages)`, "minor"];
    default:
      return opts.all ? [JSON.stringify(e), "minor"] : null;
  }
}

function bridgeLine(raw: string): void {
  let e: Ev;
  try {
    e = JSON.parse(raw) as Ev;
  } catch {
    return;
  }
  const t = Date.parse(str(e["t"])) || Date.now();
  const out = bridgeText(e, t);
  if (out === null) return;
  const [text, level] = typeof out === "string" ? [out, "info" as const] : out;
  emit(t, "bridge", text, level);
}

// ---------------------------------------------------------------- plumbing

function lines(child: ChildProcess, fn: (line: string) => void): void {
  let rest = "";
  child.stdout?.on("data", (d: Buffer) => {
    const parts = (rest + d.toString()).split("\n");
    rest = parts.pop() ?? "";
    for (const p of parts) fn(p.replace(/\r$/, ""));
  });
}

let closing = false;
const bridgeTail = spawn("tail", ["-n", String(opts.last), "-F", EVENTS], { stdio: ["ignore", "pipe", "ignore"] });
lines(bridgeTail, bridgeLine);

function stop(): void {
  if (closing) process.exit(130);
  closing = true;
  bridgeTail.kill();
  koboTail?.kill();
  held.sort((a, b) => a.t - b.t || a.seq - b.seq);
  for (const l of held.splice(0)) print(l);
  process.exit(0);
}
process.on("SIGINT", stop);
process.on("SIGTERM", stop);
process.on("SIGHUP", stop);
process.on("exit", () => {
  bridgeTail.kill();
  koboTail?.kill();
});

process.stdout.write(
  paint("2", `Watching ${opts.host ? `the Kobo at ${opts.host} and ` : ""}the bridge (${EVENTS}). Ctrl-C stops.`) + "\n",
);
if (opts.host) void followKobo(true);
