// The claude-code reply source against a fake `claude` (test/fake-claude.ts):
// streaming order, conversation memory, cancel, timeouts, a failed run and
// malformed output. Run: npm test (node --test).

import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { claudeCodeSource, findOnPath, fingerprint, foldTurns, type ClaudeCodeOptions } from "../src/claude-code.ts";
import { chooseSource, findClaude, stateDir } from "../src/config.ts";
import type { ReplyStats } from "../src/reply.ts";
import type { Turn } from "../src/turns.ts";
import { alive, ANSWER, FAKE, inputOf, PNG, readRuns } from "./harness.ts";

let dir: string;
let logFile: string;

before(() => {
  chmodSync(FAKE, 0o755);
  dir = mkdtempSync(join(tmpdir(), "bridge-cc-test-"));
  logFile = join(dir, "runs.jsonl");
});

after(() => rmSync(dir, { recursive: true, force: true }));

interface Run {
  argv: string[];
  cwd: string;
  pid: number;
  hasKey: boolean;
  input: string;
}

const runs = () => readRuns<Run>(logFile);

function lastRun(): Run {
  const r = runs();
  assert.ok(r.length > 0, "the fake claude ran");
  return r[r.length - 1]!;
}

function source(mode: string, extra: Partial<ClaudeCodeOptions> = {}, notes: string[] = []) {
  return claudeCodeSource({
    bin: FAKE,
    model: "claude-test",
    effort: "low",
    system: ["SYSTEM ONE", "SYSTEM TWO"],
    cwd: join(dir, "cwd"),
    env: { ...process.env, FAKE_CLAUDE_MODE: mode, FAKE_CLAUDE_LOG: logFile, ANTHROPIC_API_KEY: "sk-should-not-pass" },
    note: (l) => notes.push(l),
    ...extra,
  });
}

/** Runs one turn; returns the pieces with their arrival times, and the stats or the error. */
async function turn(src: ReturnType<typeof source>, turns: Turn[], signal = new AbortController().signal) {
  const pieces: Array<{ text: string; at: number }> = [];
  const t0 = performance.now();
  let stats: ReplyStats | undefined;
  let error: Error | undefined;
  try {
    stats = await src(turns, (text) => pieces.push({ text, at: performance.now() - t0 }), signal);
  } catch (err) {
    error = err as Error;
  }
  return { pieces, stats, error, text: pieces.map((p) => p.text).join("") };
}

const USER: Turn = { role: "user", text: "What is this?", images: [PNG] };

describe("claude-code source", () => {
  it("streams the text deltas in order, as they come, and reads the result", async () => {
    const r = await turn(source("ok"), [USER]);
    assert.equal(r.error, undefined);
    assert.equal(r.text, ANSWER);
    assert.equal(r.pieces.length, 3, "one write per delta");
    assert.ok(r.pieces[2]!.at - r.pieces[0]!.at >= 40, `deltas arrive over time, not at the end (${r.pieces.map((p) => p.at.toFixed(0))})`);
    assert.deepEqual(r.stats, {
      model: "claude-test",
      stopReason: "end_turn",
      session: "new",
      inputTokens: 7,
      cacheReadTokens: 0,
      cacheWriteTokens: 11000,
      outputTokens: 42,
    });
  });

  it("runs claude -p with no tools, safe mode, the system prompt, in the neutral folder, without the API key", async () => {
    await turn(source("ok"), [USER]);
    const run = lastRun();
    const a = run.argv;
    for (const f of ["-p", "--verbose", "--include-partial-messages", "--safe-mode"]) assert.ok(a.includes(f), f);
    assert.equal(a[a.indexOf("--input-format") + 1], "stream-json");
    assert.equal(a[a.indexOf("--output-format") + 1], "stream-json");
    assert.equal(a[a.indexOf("--tools") + 1], "");
    assert.equal(a[a.indexOf("--model") + 1], "claude-test");
    assert.equal(a[a.indexOf("--effort") + 1], "low");
    assert.equal(a[a.indexOf("--system-prompt") + 1], "SYSTEM ONE\n\nSYSTEM TWO");
    assert.match(a[a.indexOf("--session-id") + 1] ?? "", /^[0-9a-f-]{36}$/);
    assert.ok(!a.includes("--resume"));
    assert.equal(run.hasKey, false, "ANTHROPIC_API_KEY is not passed to claude");
    assert.equal(run.cwd.replace(/^\/private/, ""), join(dir, "cwd").replace(/^\/private/, ""));
    const msg = JSON.parse(run.input) as { type: string; message: { role: string; content: Array<Record<string, unknown>> } };
    assert.equal(msg.type, "user");
    assert.deepEqual(msg.message.content.map((b) => b["type"]), ["image", "text"]);
  });

  it("resumes the session when the earlier turns are the conversation it answered", async () => {
    const src = source("ok");
    const first = await turn(src, [USER]);
    const sid = lastRun().argv[lastRun().argv.indexOf("--session-id") + 1];
    const next: Turn = { role: "user", text: "And now?", images: [PNG] };
    const second = await turn(src, [USER, { role: "assistant", text: first.text }, next]);
    assert.equal(second.stats?.session, "resume");
    const run = lastRun();
    assert.equal(run.argv[run.argv.indexOf("--resume") + 1], sid);
    assert.ok(!run.argv.includes("--session-id"));
    const content = inputOf(run);
    assert.deepEqual(content.map((b) => b.type), ["image", "text"], "only the new turn is sent");
    assert.equal(content[1]!.text, "And now?");

    // The same history again: that session has moved on, so a new one gets the whole conversation.
    const again = await turn(src, [USER, { role: "assistant", text: first.text }, next]);
    assert.equal(again.stats?.session, "replay");
    assert.ok(lastRun().argv.includes("--session-id"));
  });

  it("forget() drops the remembered sessions: the next turn starts a new one", async () => {
    const notes: string[] = [];
    const src = source("ok", {}, notes);
    const first = await turn(src, [USER]);
    src.forget?.();
    assert.deepEqual(notes, ["claude-code: forgot 1 conversation"]);
    const second = await turn(src, [USER, { role: "assistant", text: first.text }, { role: "user", text: "And now?" }]);
    assert.equal(second.stats?.session, "replay");
    assert.ok(lastRun().argv.includes("--session-id") && !lastRun().argv.includes("--resume"));
  });

  it("sends the earlier turns in one message when there is no session to resume", async () => {
    const r = await turn(source("ok"), [USER, { role: "assistant", text: "root = Card([])" }, { role: "user", text: "next" }]);
    assert.equal(r.stats?.session, "replay");
    const content = inputOf(lastRun());
    const texts = content.filter((b) => b.type === "text").map((b) => b.text);
    assert.ok(texts.some((t) => t?.startsWith("[Your answer]\nroot = Card([])")));
    assert.equal(texts[texts.length - 1], "next");
    assert.equal(content.filter((b) => b.type === "image").length, 1);
  });

  it("a cancel (the client went away) stops the child", async () => {
    const ctl = new AbortController();
    const src = source("hang");
    const p = turn(src, [USER], ctl.signal);
    // Wait for the first text, then cancel.
    for (let i = 0; i < 100 && runs().length === 0; i++) await sleep(20);
    await sleep(300);
    const pid = lastRun().pid;
    assert.ok(alive(pid));
    ctl.abort();
    const r = await p;
    assert.ok(r.error, "the turn rejects");
    assert.match(r.error.message, /cancelled/);
    assert.equal(r.text, ANSWER.split("\n")[0] + "\n", "the text before the cancel came through");
    for (let i = 0; i < 50 && alive(pid); i++) await sleep(20);
    assert.equal(alive(pid), false, "the child is gone");
  });

  it("a cancel before the start stops the child too", async () => {
    const ctl = new AbortController();
    ctl.abort();
    const r = await turn(source("ok"), [USER], ctl.signal);
    assert.match(r.error?.message ?? "", /cancelled/);
  });

  it("times out when no text comes, and stops the child", async () => {
    const r = await turn(source("slow-first", { limits: { firstTextMs: 300 } }), [USER]);
    assert.match(r.error?.message ?? "", /no text from Claude Code within 0\.3 s/);
    const pid = lastRun().pid;
    for (let i = 0; i < 50 && alive(pid); i++) await sleep(20);
    assert.equal(alive(pid), false);
  });

  it("times out when the text stops", async () => {
    const r = await turn(source("hang", { limits: { idleMs: 300 } }), [USER]);
    assert.match(r.error?.message ?? "", /went silent for 0\.3 s/);
    assert.equal(r.pieces.length, 1);
  });

  it("reports a non-zero exit with the end of stderr", async () => {
    const r = await turn(source("exit1"), [USER]);
    assert.match(r.error?.message ?? "", /exited with code 1 without a result: .*Invalid API key/);
    assert.equal(r.pieces.length, 0);
  });

  it("reports an error result", async () => {
    const r = await turn(source("error-result"), [USER]);
    assert.match(r.error?.message ?? "", /Claude Code: API Error: 529 Overloaded/);
  });

  it("an exit without a result is an error, even after text", async () => {
    const r = await turn(source("no-result"), [USER]);
    assert.equal(r.text, ANSWER);
    assert.match(r.error?.message ?? "", /exited with code 0 without a result/);
  });

  it("skips malformed lines and still streams the answer", async () => {
    const notes: string[] = [];
    const r = await turn(source("malformed", {}, notes), [USER]);
    assert.equal(r.error, undefined);
    assert.equal(r.text, ANSWER);
    assert.deepEqual(notes, ["claude-code: skipped 3 malformed output lines"]);
  });

  it("stops a child that lingers after its result, and keeps the answer", async () => {
    const r = await turn(source("linger", { limits: { exitAfterResultMs: 200 } }), [USER]);
    assert.equal(r.error, undefined);
    assert.equal(r.text, ANSWER);
    const pid = lastRun().pid;
    for (let i = 0; i < 50 && alive(pid); i++) await sleep(20);
    assert.equal(alive(pid), false);
  });

  it("a missing executable is a clear error", async () => {
    const r = await turn(source("ok", { bin: join(dir, "no-such-claude") }), [USER]);
    assert.match(r.error?.message ?? "", /cannot run .*no-such-claude/);
  });
});

describe("claude-code helpers", () => {
  it("foldTurns keeps the images of the last few user turns only", () => {
    const u = (t: string): Turn => ({ role: "user", text: t, images: [PNG] });
    const a = (t: string): Turn => ({ role: "assistant", text: t });
    const blocks = foldTurns([u("1"), a("A"), u("2"), a("B"), u("3"), a("C"), u("4")], 2);
    assert.equal(blocks.filter((b) => b.type === "image").length, 3, "the last two earlier ones and the new one");
    const texts = blocks.flatMap((b) => (b.type === "text" ? [b.text] : []));
    assert.ok(texts.includes("[The user; 1 image not repeated]"));
    assert.equal(texts[texts.length - 1], "4");
  });

  it("fingerprint ignores surrounding white space only", () => {
    const base: Turn[] = [USER, { role: "assistant", text: "x = 1" }];
    assert.equal(fingerprint(base), fingerprint([USER, { role: "assistant", text: "x = 1\n" }]));
    assert.notEqual(fingerprint(base), fingerprint([USER, { role: "assistant", text: "x = 2" }]));
    assert.notEqual(fingerprint(base), fingerprint([{ ...USER, images: [] }, { role: "assistant", text: "x = 1" }]));
  });

  it("chooseSource: fake wins, then BRIDGE_SOURCE, then the key, then the CLI", () => {
    assert.equal(chooseSource(true, "api", undefined, undefined), "fake");
    assert.equal(chooseSource(false, "claude-code", "k", "/bin/claude"), "claude-code");
    assert.equal(chooseSource(false, undefined, "k", "/bin/claude"), "api");
    assert.equal(chooseSource(false, "", undefined, "/bin/claude"), "claude-code");
    assert.equal(chooseSource(false, undefined, undefined, undefined), undefined);
    assert.throws(() => chooseSource(false, "api", undefined, "/bin/claude"), /needs ANTHROPIC_API_KEY/);
    assert.throws(() => chooseSource(false, "claude-code", "k", undefined), /needs the `claude` command/);
    assert.throws(() => chooseSource(false, "gpt", "k", undefined), /must be one of/);
  });

  it("findOnPath finds an executable file", () => {
    const bin = join(dir, "bin");
    rmSync(bin, { recursive: true, force: true });
    writeFileSync(join(dir, "plain"), "");
    assert.equal(findOnPath("plain", dir), undefined, "not executable");
    assert.equal(findOnPath("fake-claude.ts", `/nope:${new URL(".", import.meta.url).pathname}`), FAKE);
  });

  it("findClaude: BRIDGE_CLAUDE_BIN, then PATH, then the usual places", () => {
    const place = join(dir, "place");
    rmSync(place, { recursive: true, force: true });
    mkdirSync(place);
    writeFileSync(join(place, "claude"), "#!/bin/sh\n");
    chmodSync(join(place, "claude"), 0o755);
    assert.equal(findClaude({ BRIDGE_CLAUDE_BIN: "/x/claude", PATH: place }, []), "/x/claude");
    assert.equal(findClaude({ PATH: place }, []), join(place, "claude"));
    assert.equal(findClaude({ PATH: "/nope" }, ["/nope2", place]), join(place, "claude"), "a short PATH (Claude Desktop)");
    assert.equal(findClaude({ PATH: "/nope" }, ["/nope2"]), undefined);
  });

  it("stateDir: OPENUI_HOME, else .local in a checkout, else ~/.openui-lua", () => {
    const repo = join(dir, "pkg");
    mkdirSync(repo, { recursive: true });
    assert.equal(stateDir({ OPENUI_HOME: "/tmp/h" }, repo), "/tmp/h");
    assert.equal(stateDir({}, repo), join(homedir(), ".openui-lua"));
    mkdirSync(join(repo, ".git"), { recursive: true });
    assert.equal(stateDir({}, repo), join(repo, ".local"));
  });
});
