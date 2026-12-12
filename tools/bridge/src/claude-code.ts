// The "claude-code" reply source: runs Claude Code's print mode (`claude -p`)
// as a child process per turn, so the bridge answers with the user's Claude
// Code login instead of an API key. It counts against their Claude plan.
//
// One turn: the bridge writes one user message (images, then text) as a
// stream-json line on the child's stdin, closes stdin, and forwards every
// text delta of the child's stream-json output to `write` as it arrives.
// Flags (checked against `claude --help` of Claude Code 2.1.346):
//
//   -p --input-format stream-json --output-format stream-json --verbose
//   --include-partial-messages   text deltas as they come
//   --tools ""                   no tools at all
//   --safe-mode                  no CLAUDE.md, skills, plugins, hooks, MCP servers
//   --system-prompt <text>       OpenUI's chat prompt and the e-ink note, nothing else
//   --model, --effort            as for the API source
//   --session-id <uuid> | --resume <uuid>
//
// The child runs in a neutral folder (CLAUDE_CODE_CWD) so no project's
// CLAUDE.md or settings apply. The login is the one CLAUDE_CONFIG_DIR points
// at (inherited from the bridge's environment). ANTHROPIC_API_KEY is removed
// from the child's environment, so Claude Code never bills an API key.
//
// Conversation memory: every successful turn leaves a Claude Code session
// on disk. The source remembers it under a fingerprint of the whole
// conversation so far (the turns and the answer). When the next request's
// earlier turns have that fingerprint, the turn resumes the session and
// sends only the new user turn. Otherwise (a new bridge, a failed turn, an
// edited history) it starts a new session and sends the earlier turns in
// the one message, the images of the last FOLD_IMAGES user turns included.
// source.forget() drops every remembered session (a new tablet document), so
// the next turn starts a new conversation.

import { spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { accessSync, constants, mkdirSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import type { Effort } from "./config.ts";
import type { ReplySource, ReplyStats } from "./reply.ts";
import type { Turn } from "./turns.ts";

/** Named limits of one turn. Tests pass shorter times. */
export const CLAUDE_CODE_LIMITS = {
  /** From the start to the first text: Claude Code starts and the model thinks. Below the Kobo's 180 s. */
  firstTextMs: 170_000,
  /** Silence between two pieces of text, once text has come. */
  idleMs: 60_000,
  /** A whole turn. */
  totalMs: 600_000,
  /** After the result, how long the child may take to exit before it is stopped. */
  exitAfterResultMs: 5_000,
  /** After SIGTERM, how long before SIGKILL. */
  killGraceMs: 2_000,
  /** The end of stderr kept for an error message. */
  stderrChars: 2_000,
  /** Longest stdout line (one event); a longer line is dropped as malformed. */
  maxLineChars: 8 * 1024 * 1024,
  /** Conversations remembered for resuming; past this the oldest is forgotten. */
  sessions: 32,
  /** When earlier turns are sent again in one message: the images of this many last user turns. */
  foldImages: 4,
} as const;

export type ClaudeCodeLimits = { -readonly [K in keyof typeof CLAUDE_CODE_LIMITS]: number };

/** The neutral working folder of the child (no CLAUDE.md above it). */
export const CLAUDE_CODE_CWD = join(tmpdir(), "openui-bridge-claude-code");

export interface ClaudeCodeOptions {
  /** The `claude` executable. */
  bin: string;
  model: string;
  effort: Effort;
  /** The system prompt blocks, joined with a blank line. */
  system: string[];
  /** Default CLAUDE_CODE_CWD. */
  cwd?: string;
  /** Default process.env. */
  env?: NodeJS.ProcessEnv;
  limits?: Partial<ClaudeCodeLimits>;
  /** Short notes (a skipped line, a resume that is not possible); never prompt text or images. */
  note?: (line: string) => void;
}

/** The first executable named `name` on `path` (a PATH string), or undefined. */
export function findOnPath(name: string, path = process.env["PATH"] ?? ""): string | undefined {
  for (const dir of path.split(delimiter)) {
    if (dir === "") continue;
    const file = join(dir, name);
    try {
      accessSync(file, constants.X_OK);
      if (statSync(file).isFile()) return file;
    } catch {
      // not here
    }
  }
  return undefined;
}

/** The Claude Code command line for one turn (without the executable). */
export function claudeArgs(opts: { model: string; effort: Effort; system: string; session: { id: string; resume: boolean } }): string[] {
  return [
    "-p",
    "--input-format", "stream-json",
    "--output-format", "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--tools", "",
    "--safe-mode",
    "--model", opts.model,
    "--effort", opts.effort,
    "--system-prompt", opts.system,
    opts.session.resume ? "--resume" : "--session-id", opts.session.id,
  ];
}

type Block = { type: "text"; text: string } | { type: "image"; source: { type: "base64"; media_type: "image/png"; data: string } };

function image(data: string): Block {
  return { type: "image", source: { type: "base64", media_type: "image/png", data } };
}

/** One turn's blocks: images first, then the text (as the API source sends them). */
function turnBlocks(turn: Turn, withImages = true): Block[] {
  const out: Block[] = [];
  if (withImages) for (const data of turn.images ?? []) out.push(image(data));
  if (turn.text !== undefined) out.push({ type: "text", text: turn.text });
  return out;
}

/**
 * The content of the one user message of a new session. Without earlier turns it is the last turn; with them,
 * every earlier turn with a label, then the last. Only the last `foldImages` user turns before it keep their images.
 */
export function foldTurns(turns: Turn[], foldImages: number): Block[] {
  const last = turns[turns.length - 1];
  if (!last) return [];
  if (turns.length === 1) return turnBlocks(last);
  const earlier = turns.slice(0, -1);
  const userIdx = earlier.flatMap((t, i) => (t.role === "user" ? [i] : []));
  const keepFrom = userIdx.length > foldImages ? (userIdx[userIdx.length - foldImages] ?? 0) : 0;
  const out: Block[] = [{ type: "text", text: "The conversation so far, oldest first:" }];
  for (const [i, t] of earlier.entries()) {
    if (t.role === "assistant") {
      out.push({ type: "text", text: `[Your answer]\n${t.text ?? ""}` });
      continue;
    }
    const n = t.images?.length ?? 0;
    const keep = i >= keepFrom;
    out.push({ type: "text", text: keep || n === 0 ? "[The user]" : `[The user; ${n} image${n === 1 ? "" : "s"} not repeated]` });
    out.push(...turnBlocks(t, keep));
  }
  out.push({ type: "text", text: "[The user, now: answer this]" });
  out.push(...turnBlocks(last));
  return out;
}

/** A fingerprint of a conversation: roles, trimmed texts, and the images. */
export function fingerprint(turns: Turn[]): string {
  const h = createHash("sha256");
  for (const t of turns) {
    h.update(`${t.role}\u0000${(t.text ?? "").trim()}\u0000${(t.images ?? []).length}\u0000`);
    for (const img of t.images ?? []) h.update(img).update("\u0000");
    h.update("\u0001");
  }
  return h.digest("hex");
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function num(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

/** Why a turn ended early. */
export class ClaudeCodeError extends Error {}

/** The claude-code source. See the top of the file. */
export function claudeCodeSource(opts: ClaudeCodeOptions): ReplySource {
  const limits: ClaudeCodeLimits = { ...CLAUDE_CODE_LIMITS, ...opts.limits };
  const cwd = opts.cwd ?? CLAUDE_CODE_CWD;
  mkdirSync(cwd, { recursive: true });
  const system = opts.system.join("\n\n");
  const note = opts.note ?? (() => {});
  /** Fingerprint of a conversation (ending with Claude's answer) → the session that holds it. */
  const sessions = new Map<string, string>();

  const source: ReplySource = (turns, write, signal) => {
    if (signal.aborted) return Promise.reject(new ClaudeCodeError("cancelled"));
    const earlier = turns.slice(0, -1);
    let session: { id: string; resume: boolean };
    let mode: "new" | "resume" | "replay";
    let content: Block[];
    const known = earlier.length > 0 ? sessions.get(fingerprint(earlier)) : undefined;
    if (known !== undefined) {
      // One use: the session moves on with this turn (or is spoiled if it fails).
      sessions.delete(fingerprint(earlier));
      session = { id: known, resume: true };
      mode = "resume";
      content = foldTurns(turns.slice(-1), limits.foldImages);
    } else {
      session = { id: randomUUID(), resume: false };
      mode = earlier.length > 0 ? "replay" : "new";
      content = foldTurns(turns, limits.foldImages);
    }
    const input = `${JSON.stringify({ type: "user", message: { role: "user", content } })}\n`;
    // Read each turn, so a change to the environment shows at once; never pass an API key on.
    const env: NodeJS.ProcessEnv = { ...(opts.env ?? process.env) };
    delete env["ANTHROPIC_API_KEY"];
    const args = claudeArgs({ model: opts.model, effort: opts.effort, system, session });

    return new Promise<ReplyStats>((resolve, reject) => {
      const stats: ReplyStats = { model: opts.model, stopReason: null, session: mode };
      let answer = "";
      let sawDelta = false;
      let result: Record<string, unknown> | undefined;
      let failure: Error | undefined;
      let stderr = "";
      let buf = "";
      let malformed = 0;
      let settled = false;
      /** The child was stopped only because it lingered after its result. */
      let lingered = false;
      const timers: NodeJS.Timeout[] = [];
      let idleTimer: NodeJS.Timeout | undefined;

      const child = spawn(opts.bin, args, { cwd, env, stdio: ["pipe", "pipe", "pipe"] });

      const stop = (why: Error) => {
        if (!failure) failure = why;
        if (child.exitCode !== null || child.signalCode !== null) return;
        child.kill("SIGTERM");
        const t = setTimeout(() => {
          if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
        }, limits.killGraceMs);
        t.unref();
      };
      const after = (ms: number, why: () => Error) => {
        const t = setTimeout(() => stop(why()), ms);
        timers.push(t);
        return t;
      };
      const onAbort = () => stop(new ClaudeCodeError("cancelled"));
      signal.addEventListener("abort", onAbort, { once: true });
      if (signal.aborted) onAbort();

      const firstTimer = after(limits.firstTextMs, () => new ClaudeCodeError(`no text from Claude Code within ${limits.firstTextMs / 1000} s`));
      after(limits.totalMs, () => new ClaudeCodeError(`the turn took longer than ${limits.totalMs / 1000} s`));

      const text = (piece: string) => {
        if (piece === "" || failure) return;
        if (!sawDelta) clearTimeout(firstTimer);
        sawDelta = true;
        clearTimeout(idleTimer);
        idleTimer = setTimeout(() => stop(new ClaudeCodeError(`Claude Code went silent for ${limits.idleMs / 1000} s`)), limits.idleMs);
        answer += piece;
        write(piece);
      };

      const event = (ev: Record<string, unknown>) => {
        const type = ev["type"];
        if (type === "system" && ev["subtype"] === "init") {
          if (typeof ev["model"] === "string") stats.model = ev["model"];
        } else if (type === "stream_event" && isRecord(ev["event"])) {
          const e = ev["event"];
          if (e["type"] === "content_block_delta" && isRecord(e["delta"]) && e["delta"]["type"] === "text_delta") {
            const t = e["delta"]["text"];
            if (typeof t === "string") text(t);
          } else if (e["type"] === "message_delta" && isRecord(e["delta"]) && typeof e["delta"]["stop_reason"] === "string") {
            stats.stopReason = e["delta"]["stop_reason"];
          } else if (e["type"] === "message_start" && isRecord(e["message"]) && typeof e["message"]["model"] === "string") {
            stats.model = e["message"]["model"];
          }
        } else if (type === "assistant" && !sawDelta && isRecord(ev["message"]) && Array.isArray(ev["message"]["content"])) {
          // Without partial messages the text comes whole here.
          for (const block of ev["message"]["content"]) {
            if (isRecord(block) && block["type"] === "text" && typeof block["text"] === "string") text(block["text"]);
          }
        } else if (type === "result") {
          result = ev;
          clearTimeout(idleTimer);
          after(limits.exitAfterResultMs, () => {
            lingered = true;
            return new ClaudeCodeError("Claude Code did not exit after its result");
          });
        }
      };

      const line = (raw: string) => {
        const s = raw.trim();
        if (s === "") return;
        let ev: unknown;
        try {
          ev = JSON.parse(s);
        } catch {
          malformed += 1;
          return;
        }
        if (isRecord(ev)) event(ev);
        else malformed += 1;
      };

      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (data: string) => {
        buf += data;
        let nl = buf.indexOf("\n");
        while (nl >= 0) {
          line(buf.slice(0, nl));
          buf = buf.slice(nl + 1);
          nl = buf.indexOf("\n");
        }
        if (buf.length > limits.maxLineChars) {
          malformed += 1;
          buf = "";
        }
      });
      child.stderr.setEncoding("utf8");
      child.stderr.on("data", (data: string) => {
        stderr = (stderr + data).slice(-limits.stderrChars);
      });
      child.stdin.on("error", () => {}); // EPIPE when the child ends first; the exit says why
      child.stdin.end(input);

      const finish = (err: Error | undefined) => {
        if (settled) return;
        settled = true;
        for (const t of timers) clearTimeout(t);
        clearTimeout(idleTimer);
        signal.removeEventListener("abort", onAbort);
        if (malformed > 0) note(`claude-code: skipped ${malformed} malformed output line${malformed === 1 ? "" : "s"}`);
        if (err) {
          reject(err);
          return;
        }
        const usage = isRecord(result?.["usage"]) ? result["usage"] : {};
        const put = (key: keyof ReplyStats, value: unknown) => {
          const n = num(value);
          if (n !== undefined) (stats as unknown as Record<string, number>)[key] = n;
        };
        put("inputTokens", usage["input_tokens"]);
        put("cacheReadTokens", usage["cache_read_input_tokens"]);
        put("cacheWriteTokens", usage["cache_creation_input_tokens"]);
        put("outputTokens", usage["output_tokens"]);
        if (stats.stopReason === null && typeof result?.["stop_reason"] === "string") stats.stopReason = result["stop_reason"];
        const sid = typeof result?.["session_id"] === "string" ? result["session_id"] : session.id;
        if (answer !== "") {
          sessions.set(fingerprint([...turns, { role: "assistant", text: answer }]), sid);
          while (sessions.size > limits.sessions) sessions.delete(sessions.keys().next().value as string);
        }
        resolve(stats);
      };

      child.on("error", (err) => {
        failure ??= new ClaudeCodeError(`cannot run ${opts.bin}: ${err.message}`);
        finish(failure);
      });
      child.on("close", (code, sig) => {
        if (buf !== "") line(buf);
        buf = "";
        if (failure && !lingered) return finish(failure);
        if (result?.["is_error"] === true || (result && result["subtype"] !== "success")) {
          const why = typeof result["result"] === "string" && result["result"] !== "" ? result["result"] : String(result["subtype"]);
          return finish(new ClaudeCodeError(`Claude Code: ${why}`));
        }
        if (!result) {
          const tail = stderr.trim().split("\n").slice(-3).join(" ").trim();
          const how = code !== null ? `exited with code ${code}` : `was stopped (${sig ?? "?"})`;
          return finish(new ClaudeCodeError(`Claude Code ${how} without a result${tail ? `: ${tail}` : ""}`));
        }
        finish(undefined);
      });
    });
  };
  source.forget = () => {
    if (sessions.size > 0) note(`claude-code: forgot ${sessions.size} conversation${sessions.size === 1 ? "" : "s"}`);
    sessions.clear();
  };
  return source;
}
