// The Kobo's screen, live, on this Mac for demos: in the terminal pane
// (kitty graphics, as in Rex: term.mts) or in a window; optionally recorded
// to a video. Development tooling: run it with tools/kobo/mirror.sh.
//
//   grab.lua (on the Kobo, under KOReader's LuaJIT, at nice 19) sends the
//   rows that changed, as zstd grey; this process keeps the whole frame,
//   shows it (in the pane, or in KoboView: a small AppKit window, built
//   here with swiftc on first use) and, with --record, feeds ffmpeg a
//   constant frame rate on this Mac's clock, so the video's time is real time.
//
// Ctrl-C or q (or closing the window) stops everything: the Kobo loop ends
// when its SSH session does (and by itself after 8 s without pings); at the
// end this checks with ps on the Kobo that none is left.

import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { zstdDecompressSync } from "node:zlib";
import { KOREADER, koboRun, RECONNECT_HINT, sshArgs } from "./ssh.mts";
import { KittyView, measure } from "./term.mts";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(HERE, "../../..");
const BUILD = join(REPO, ".local/kobo-demo");

const USAGE = `usage: tools/kobo/mirror.sh [HOST] [--term | --window] [--record FILE.mp4] [--fps N] [--height POINTS]
       tools/kobo/mirror.sh --test [--term | --window]
  HOST           the Kobo's address (default: $KOBO_HOST)
  --record FILE   also write the Kobo's screen alone to FILE (H.264, constant
                  ${30} frames/s, real time); FILE must not exist
  --fps N         most screen checks per second on the Kobo while it changes
                  (default 5; 2 a second when it is still)
  --height P      the window's height in points (default 840: one Kobo
                  pixel per screen pixel on a Retina display)
  --term          draw in this terminal pane with kitty graphics (Rex);
                  the default when TERM_PROGRAM is Rex or REX_BLOCK is set
  --window        draw in a window titled "Kobo" (the default elsewhere)
  --test          no Kobo: a moving test picture and a frame counter, to
                  check the display`;

interface Options {
  host: string;
  record: string | undefined;
  fps: number;
  height: number;
  mode: "term" | "window";
  test: boolean;
}

const RECORD_FPS = 30;
const DEVICE = { IDLE_MS: 500, IDLE_AFTER_MS: 3000, SETTLE_MS: 40, SETTLE_ROUNDS: 3 };
/** A tag in the Kobo loop's command line, for ps and pkill (written "[K]OBO..." in patterns, so they do not match themselves). */
const TAG = "KOBO_MIRROR=1";
const PATTERN = "[K]OBO_MIRROR=1";
const BOOT =
  `exec nice -n 19 ${KOREADER}/luajit -e ` +
  `"${TAG} local n=tonumber(io.read()) local s=io.read(n) assert(loadstring(s,[[=kobo-grab]]))()"`;

function fail(message: string): never {
  process.stderr.write(`${message}\n`);
  process.exit(2);
}

function parseArgs(argv: string[]): Options {
  const rex = /rex/i.test(process.env["TERM_PROGRAM"] ?? "") || process.env["REX_BLOCK"] !== undefined;
  const o: Options = {
    host: process.env["KOBO_HOST"] ?? "", record: undefined, fps: 5, height: 840, mode: rex ? "term" : "window", test: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i] ?? "";
    const value = (): string => argv[++i] ?? fail(`${a} needs a value\n${USAGE}`);
    if (a === "--record") o.record = resolve(value());
    else if (a === "--fps") o.fps = Number(value());
    else if (a === "--height") o.height = Number(value());
    else if (a === "--term") o.mode = "term";
    else if (a === "--window") o.mode = "window";
    else if (a === "--test") o.test = true;
    else if (a === "-h" || a === "--help") {
      process.stdout.write(`${USAGE}\n`);
      process.exit(0);
    } else if (a.startsWith("-")) fail(`unknown option ${a}\n${USAGE}`);
    else o.host = a;
  }
  if (!o.host && !o.test) fail(USAGE);
  if (o.mode === "term" && !(process.stdout.isTTY && process.stdin.isTTY)) fail("--term needs a terminal");
  if (!(o.fps >= 1 && o.fps <= 15)) fail("--fps must be between 1 and 15");
  if (!(o.height >= 200 && o.height <= 4000)) fail("--height must be between 200 and 4000 points");
  if (o.record !== undefined) {
    if (existsSync(o.record)) fail(`${o.record} exists; give a new file name`);
    if (!existsSync(dirname(o.record))) fail(`the folder ${dirname(o.record)} does not exist`);
  }
  return o;
}

/** The viewer, built with swiftc when missing or older than its source. */
function viewerBinary(): string {
  const src = join(HERE, "KoboView.swift");
  const bin = join(BUILD, "KoboView");
  if (existsSync(bin) && statSync(bin).mtimeMs >= statSync(src).mtimeMs) return bin;
  mkdirSync(BUILD, { recursive: true });
  process.stderr.write("Building the viewer window (once)...\n");
  const r = spawnSync("swiftc", ["-O", src, "-o", bin], { stdio: "inherit" });
  if (r.status !== 0) fail("swiftc could not build tools/kobo/demo/KoboView.swift (Xcode command line tools needed)");
  return bin;
}

function deviceScript(fps: number): Buffer {
  const head =
    `local FPS, IDLE_MS, IDLE_AFTER_MS, SETTLE_MS, SETTLE_ROUNDS = ${fps}, ${DEVICE.IDLE_MS}, ` +
    `${DEVICE.IDLE_AFTER_MS}, ${DEVICE.SETTLE_MS}, ${DEVICE.SETTLE_ROUNDS}\n`;
  const script = Buffer.concat([Buffer.from(head), readFileSync(join(HERE, "grab.lua"))]);
  return Buffer.concat([Buffer.from(`${script.length}\n`), script]);
}

// ---------------------------------------------------------------- the frame

let W = 1264;
let H = 1680;
/** The current frame (grey). Never changed in place: queued writes keep their buffer. */
let frame = Buffer.alloc(W * H, 255);
let haveFrame = false;

// ---------------------------------------------------------------- the viewer

let viewer: ChildProcess | undefined;
let viewerBusy = false;
let viewerPending = false;

function viewerSend(msg: Buffer): void {
  if (!viewer?.stdin?.writable) return;
  viewer.stdin.write(msg);
}

function viewerFrame(): void {
  if (!viewer?.stdin?.writable) return;
  if (viewerBusy) {
    viewerPending = true; // only the newest frame is shown once the window catches up
    return;
  }
  const head = Buffer.alloc(5);
  head.write("F", 0);
  head.writeUInt16LE(W, 1);
  head.writeUInt16LE(H, 3);
  viewer.stdin.write(head);
  if (!viewer.stdin.write(frame)) {
    viewerBusy = true;
    viewer.stdin.once("drain", () => {
      viewerBusy = false;
      if (viewerPending) {
        viewerPending = false;
        viewerFrame();
      }
    });
  }
}

let subtitle = "";
function viewerSubtitle(text: string): void {
  if (text === subtitle) return;
  subtitle = text;
  const t = Buffer.from(text);
  const head = Buffer.alloc(3);
  head.write("T", 0);
  head.writeUInt16LE(t.length, 1);
  viewerSend(Buffer.concat([head, t]));
}

// ---------------------------------------------------------------- recording

class Recorder {
  readonly ff: ChildProcess;
  frames = 0;
  t0 = 0;
  timer: NodeJS.Timeout | undefined;
  done: Promise<number>;
  readonly file: string;

  constructor(file: string) {
    this.file = file;
    this.ff = spawn(
      "ffmpeg",
      [
        "-hide_banner", "-loglevel", "error", "-nostdin",
        "-f", "rawvideo", "-pixel_format", "gray", "-video_size", `${W}x${H}`, "-framerate", String(RECORD_FPS),
        "-i", "pipe:0",
        "-c:v", "libx264", "-preset", "veryfast", "-tune", "stillimage", "-crf", "16",
        "-pix_fmt", "yuv420p", "-g", String(RECORD_FPS * 2), "-movflags", "+faststart",
        file,
      ],
      { stdio: ["pipe", "inherit", "inherit"], detached: true },
    );
    this.done = new Promise((res) => this.ff.on("close", (code) => res(code ?? -1)));
    this.ff.stdin?.on("error", () => {});
  }

  start(): void {
    this.t0 = performance.now();
    this.tick();
  }

  /** Writes every frame due by now (the last one again while nothing changes), then waits for the next. */
  tick(): void {
    const due = Math.floor(((performance.now() - this.t0) * RECORD_FPS) / 1000) + 1;
    while (this.frames < due && this.ff.stdin?.writable) {
      this.ff.stdin.write(frame);
      this.frames++;
    }
    const next = this.t0 + (this.frames * 1000) / RECORD_FPS;
    this.timer = setTimeout(() => this.tick(), Math.max(1, next - performance.now()));
  }

  seconds(): number {
    return this.frames / RECORD_FPS;
  }

  async finish(): Promise<void> {
    if (this.timer) clearTimeout(this.timer);
    if (this.frames > 0) this.tick(); // the frames up to now
    if (this.timer) clearTimeout(this.timer);
    this.ff.stdin?.end();
    const code = await this.done;
    if (code === 0 && this.frames > 0) {
      process.stderr.write(`Saved ${this.file} (${this.seconds().toFixed(1)} s, ${this.frames} frames at ${RECORD_FPS}/s)\n`);
    } else if (this.frames === 0) {
      process.stderr.write(`Nothing recorded: no frame came from the Kobo.\n`);
    } else {
      process.stderr.write(`ffmpeg ended with code ${code}; ${this.file} may be incomplete.\n`);
    }
  }
}

// ---------------------------------------------------------------- the session

interface Stats {
  updates: number;
  bytes: number;
  latencies: number[];
  cpu: { ticks: number; t: number } | undefined;
  cpuPercent: number | undefined;
  cpuSamples: number[];
  offset: number | undefined; // Kobo clock minus this Mac's clock, ms
  bestRtt: number;
}

const stats: Stats = {
  updates: 0, bytes: 0, latencies: [], cpu: undefined, cpuPercent: undefined, cpuSamples: [], offset: undefined, bestRtt: Infinity,
};

class Session {
  child: ChildProcess;
  buf: Buffer = Buffer.alloc(0);
  lastMsg = Date.now();
  hello = false;
  stderr = "";
  ping: NodeJS.Timeout | undefined;
  ended = false;
  readonly onEnd: (s: Session, code: number) => void;

  constructor(host: string, script: Buffer, onEnd: (s: Session, code: number) => void) {
    this.onEnd = onEnd;
    this.child = spawn("ssh", [...sshArgs(host), BOOT], { stdio: ["pipe", "pipe", "pipe"], detached: true });
    this.child.stdin?.on("error", () => {});
    this.child.stdin?.write(script);
    this.child.stdout?.on("data", (d: Buffer) => this.data(d));
    this.child.stderr?.on("data", (d: Buffer) => (this.stderr += d.toString()));
    this.child.on("close", (code) => {
      this.ended = true;
      if (this.ping) clearInterval(this.ping);
      this.onEnd(this, code ?? -1);
    });
  }

  sendPing(): void {
    const b = Buffer.alloc(9);
    b.write("p", 0);
    b.writeDoubleLE(Date.now(), 1);
    if (this.child.stdin?.writable) this.child.stdin.write(b);
  }

  data(d: Buffer): void {
    this.lastMsg = Date.now();
    this.buf = this.buf.length ? Buffer.concat([this.buf, d]) : d;
    let off = 0;
    const b = this.buf;
    for (;;) {
      if (off >= b.length) break;
      const kind = String.fromCharCode(b[off] ?? 0);
      if (kind === "K") {
        off += 1;
      } else if (kind === "H") {
        if (b.length - off < 5) break;
        const w = b.readUInt16LE(off + 1);
        const h = b.readUInt16LE(off + 3);
        off += 5;
        if (w !== W || h !== H) {
          W = w;
          H = h;
          frame = Buffer.alloc(W * H, 255);
        }
        this.hello = true;
        this.sendPing();
        this.ping = setInterval(() => this.sendPing(), 1000);
      } else if (kind === "B") {
        if (b.length - off < 17) break;
        const y0 = b.readUInt16LE(off + 1);
        const rows = b.readUInt16LE(off + 3);
        const size = b.readUInt32LE(off + 5);
        const seen = b.readDoubleLE(off + 9);
        if (b.length - off < 17 + size) break;
        const grey = zstdDecompressSync(b.subarray(off + 17, off + 17 + size));
        off += 17 + size;
        if (grey.length !== rows * W || y0 + rows > H) throw new Error(`bad update from the Kobo: rows ${y0}+${rows}`);
        const next = Buffer.from(frame);
        grey.copy(next, y0 * W);
        frame = next;
        stats.updates++;
        stats.bytes += 17 + size;
        if (stats.offset !== undefined) stats.latencies.push(Date.now() - (seen - stats.offset));
        update();
      } else if (kind === "S") {
        if (b.length - off < 13) break;
        const ticks = b.readUInt32LE(off + 1);
        const t = b.readDoubleLE(off + 5);
        off += 13;
        if (stats.cpu && t > stats.cpu.t) {
          stats.cpuPercent = ((ticks - stats.cpu.ticks) * 10 * 100) / (t - stats.cpu.t);
          stats.cpuSamples.push(stats.cpuPercent);
        }
        stats.cpu = { ticks, t };
      } else if (kind === "P") {
        if (b.length - off < 17) break;
        const sent = b.readDoubleLE(off + 1);
        const t = b.readDoubleLE(off + 9);
        off += 17;
        const now = Date.now();
        const rtt = now - sent;
        // The best estimate of the clocks' offset comes from the quickest round trip.
        if (rtt <= stats.bestRtt) {
          stats.bestRtt = rtt;
          stats.offset = t - (sent + now) / 2;
        }
      } else {
        this.stderr += `unexpected byte ${b[off]} from the Kobo\n`;
        this.child.kill();
        off = b.length;
      }
    }
    this.buf = off >= b.length ? Buffer.alloc(0) : b.subarray(off);
  }

  stop(): void {
    if (this.ended) return;
    if (this.ping) clearInterval(this.ping);
    this.child.stdin?.end(); // EOF: the Kobo loop exits
    setTimeout(() => {
      if (!this.ended) this.child.kill();
    }, 1500).unref();
  }
}

// ---------------------------------------------------------------- main

const opts = parseArgs(process.argv.slice(2));
let session: Session | undefined;
let recorder: Recorder | undefined;
let kitty: KittyView | undefined;
let closing = false;
let connectedOnce = false;
let state = opts.test ? "test" : "connecting";
let retry: NodeJS.Timeout | undefined;
const script = deviceScript(opts.fps);
/** Messages shown after the terminal view is left (in the window mode they go straight to stderr). */
const notes: string[] = [];

function note(message: string): void {
  if (kitty) {
    notes.push(message);
    kitty.setStatus(message.split("\n")[0] ?? "");
  } else {
    process.stderr.write(`${process.stderr.isTTY ? "\r\x1b[K" : ""}${message}\n`);
  }
}

function update(): void {
  if (!haveFrame) {
    haveFrame = true;
    if (opts.record && !recorder) {
      recorder = new Recorder(opts.record);
      recorder.start();
    }
  }
  if (kitty) kitty.show(frame, W, H);
  else viewerFrame();
}

async function connect(): Promise<void> {
  retry = undefined;
  if (closing) return;
  // A loop left from an earlier run (or a lost connection) goes first.
  const old = await koboRun(opts.host, `pkill -f '${PATTERN}'; true`, 8000);
  if (closing) return;
  if (old.code !== 0) {
    lost(old.err.trim() || "no answer");
    return;
  }
  session = new Session(opts.host, script, ended);
}

let lostSince = 0;
function lost(why: string): void {
  if (closing) return;
  state = connectedOnce ? "reconnecting (Wi-Fi?)" : "connecting";
  viewerSubtitle(connectedOnce ? "connection lost, reconnecting..." : "connecting...");
  if (!lostSince) {
    lostSince = Date.now();
    note(`${connectedOnce ? "Lost the Kobo" : "Cannot reach the Kobo"} (${why}). Retrying every 3 s.\n${RECONNECT_HINT}`);
  }
  retry = setTimeout(() => void connect(), 3000);
}

function ended(s: Session, code: number): void {
  if (s !== session) return;
  session = undefined;
  if (closing) return;
  const err = s.stderr.trim();
  if (!s.hello && err && !/connect|timed out|refused|unreachable|closed|reset/i.test(err)) {
    notes.push(`The Kobo side failed:\n${err}`);
    if (!kitty) process.stderr.write(`\nThe Kobo side failed:\n${err}\n`);
    void shutdown(1);
    return;
  }
  lost(err.split("\n").pop() || `ssh ended with code ${code}`);
}

// A session that went quiet (Wi-Fi dropped) is ended here; ssh would take longer.
setInterval(() => {
  if (session && !session.ended && Date.now() - session.lastMsg > 8000) session.child.kill();
  if (session?.hello && state !== "live") {
    state = "live";
    connectedOnce = true;
    if (lostSince) note(`Back on the Kobo after ${((Date.now() - lostSince) / 1000).toFixed(0)} s.`);
    lostSince = 0;
    viewerSubtitle("");
  }
}, 500).unref();

// The status line: below the image in the terminal, on stderr with the window.
let lastUpdates = 0;
let lastBytes = 0;
let lastDrawn = 0;
let statusTicks = 0;
const statusTimer = setInterval(() => {
  const ups = stats.updates - lastUpdates;
  const kb = (stats.bytes - lastBytes) / 1024;
  const drawn = kitty ? kitty.frames - lastDrawn : 0;
  lastUpdates = stats.updates;
  lastBytes = stats.bytes;
  lastDrawn = kitty?.frames ?? 0;
  const lat = stats.latencies.slice(-10);
  const parts = opts.test
    ? [`self-test: frame ${stats.updates}, ${ups} frames/s made`, kitty ? `${drawn} drawn/s` : "", "a black bar should move down; q or Ctrl-C stops"]
    : [
        `Kobo ${opts.host}: ${state}`,
        `${ups} updates/s, ${kb.toFixed(0)} KB/s`,
        stats.cpuPercent !== undefined ? `Kobo CPU ${stats.cpuPercent.toFixed(1)} %` : "",
        lat.length ? `latency ${median(lat).toFixed(0)} ms` : "",
        recorder ? `REC ${recorder.seconds().toFixed(0)} s` : "",
        kitty ? "q stops" : "",
      ];
  const line = parts.filter(Boolean).join(" | ");
  if (kitty) kitty.setStatus(line);
  else if (process.stderr.isTTY) process.stderr.write(`\r\x1b[K${line}`);
  else if (++statusTicks % 10 === 0) process.stderr.write(`${line}\n`); // not a terminal: a line every 10 s
}, 1000);
statusTimer.unref();

function median(xs: number[]): number {
  return percentile(xs, 0.5);
}
function percentile(xs: number[], p: number): number {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(p * s.length))] ?? 0;
}

/** --test: a picture that changes five times a second, with no Kobo. */
function testPattern(): NodeJS.Timeout {
  return setInterval(() => {
    const n = stats.updates;
    const next = Buffer.alloc(W * H, 255);
    const bar = (n * 40) % H;
    next.fill(0, bar * W, Math.min(H, bar + 60) * W);
    for (let y = 0; y < 400; y++) for (let x = 0; x < 400; x++) next[y * W + x] = ((x >> 5) + (y >> 5)) & 1 ? 0 : 255;
    // A counter as a row of blocks: frame n fills n % 30 blocks.
    for (let i = 0; i < n % 30; i++) next.fill(0, (H - 80) * W + 20 + i * 40, (H - 80) * W + 50 + i * 40);
    frame = next;
    stats.updates++;
    update();
  }, 200);
}

async function shutdown(code = 0): Promise<void> {
  if (closing) return;
  closing = true;
  if (retry) clearTimeout(retry);
  clearInterval(statusTimer);
  const s = session;
  s?.stop();
  if (kitty) {
    kitty.close();
    kitty = undefined;
    if (process.stdin.isTTY) process.stdin.setRawMode(false);
    process.stdin.pause();
    for (const n of notes) process.stderr.write(`${n}\n`);
  } else if (process.stderr.isTTY) process.stderr.write("\r\x1b[K");
  if (recorder) await recorder.finish();
  if (viewer && viewer.exitCode === null) viewer.kill();
  if (s && !s.ended) await new Promise<void>((res) => s.child.once("close", () => res()));
  if (opts.test) process.exit(code);
  if (stats.latencies.length) {
    process.stderr.write(
      `${stats.updates} updates; change seen on the Kobo -> here: median ${median(stats.latencies).toFixed(0)} ms, ` +
        `90th percentile ${percentile(stats.latencies, 0.9).toFixed(0)} ms (plus up to one check interval before it is seen)\n`,
    );
  }
  if (stats.cpuSamples.length) {
    const avg = stats.cpuSamples.reduce((a, b) => a + b, 0) / stats.cpuSamples.length;
    process.stderr.write(`Kobo CPU of the mirror loop: average ${avg.toFixed(1)} %, highest ${Math.max(...stats.cpuSamples).toFixed(1)} % (of its one core)\n`);
  }
  // Check on the Kobo that no loop is left (it would stop by itself within 8 s anyway).
  const r = await koboRun(
    opts.host,
    `sleep 1; n=$(ps | grep -c '${PATTERN}'); [ "$n" = 0 ] || pkill -f '${PATTERN}'; echo $n`,
    8000,
  );
  const n = r.out.trim();
  if (r.code !== 0) process.stderr.write("Could not check the Kobo; its mirror loop stops by itself within 8 s without this Mac.\n");
  else if (n === "0") process.stderr.write("Kobo: no mirror process left (checked with ps).\n");
  else process.stderr.write(`Kobo: stopped ${n} leftover mirror process(es).\n`);
  process.exit(code);
}

function forceQuit(): never {
  kitty?.close();
  session?.child.kill("SIGKILL");
  recorder?.ff.kill("SIGKILL");
  viewer?.kill("SIGKILL");
  process.exit(130);
}

process.on("SIGINT", () => (closing ? forceQuit() : void shutdown(0)));
process.on("SIGTERM", () => void shutdown(0));
process.on("SIGHUP", () => void shutdown(0)); // the pane was closed
process.on("exit", () => {
  kitty?.close();
  for (const c of [session?.child, recorder?.ff, viewer]) if (c && c.exitCode === null) c.kill();
});

if (opts.mode === "term") {
  kitty = new KittyView(await measure());
  // Raw input: q or Ctrl-C stops (the terminal sends no SIGINT in raw mode); typing does not scroll the image.
  process.stdin.setRawMode(true);
  process.stdin.resume();
  process.stdin.on("data", (d: Buffer) => {
    if (d.includes(3) || d.includes(0x71)) {
      if (closing) forceQuit();
      void shutdown(0);
    }
  });
  kitty.setStatus(opts.test ? "self-test starting..." : `connecting to the Kobo at ${opts.host}...`);
} else {
  viewer = spawn(viewerBinary(), [String(opts.height)], { stdio: ["pipe", "ignore", "inherit"], detached: true });
  viewer.stdin?.on("error", () => {});
  viewer.on("close", () => {
    if (!closing) void shutdown(0); // the window was closed
  });
  viewerSubtitle(opts.test ? "self-test" : "connecting...");
  process.stderr.write(
    opts.test
      ? "Self-test: the window should show a black bar moving down. Ctrl-C or close the window to stop.\n"
      : `Mirroring the Kobo at ${opts.host}${opts.record ? `, recording to ${opts.record}` : ""}. Ctrl-C or close the window to stop.\n`,
  );
}
if (opts.test) testPattern();
else void connect();
