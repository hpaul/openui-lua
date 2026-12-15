#!/usr/bin/env node
// A stand-in for the `claude` CLI in print mode with stream-json output, for
// the claude-code source's tests (and to try the Ask flow without a model).
// It reads the one stdin line, then writes stream-json lines like Claude
// Code 2.1.346 does, with a delay between text deltas.
//
//   FAKE_CLAUDE_MODE   ok (default), slow-first, hang, exit1, error-result,
//                      malformed, no-result, linger
//   FAKE_CLAUDE_TEXT   a file whose text is the answer (default: a small card)
//   FAKE_CLAUDE_CHUNK  characters per delta when FAKE_CLAUDE_TEXT is set (default 40)
//   FAKE_CLAUDE_DELAY_MS  between deltas (default 30)
//   FAKE_CLAUDE_LOG    a file: one JSON line per run with argv, cwd, pid,
//                      whether ANTHROPIC_API_KEY was set, and the input line

import { appendFileSync, readFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";

const mode = process.env["FAKE_CLAUDE_MODE"] ?? "ok";
const delay = Number(process.env["FAKE_CLAUDE_DELAY_MS"] ?? "30");
const args = process.argv.slice(2);
const flag = (name: string): string | undefined => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const session = flag("--resume") ?? flag("--session-id") ?? "no-session";
const model = flag("--model") ?? "claude-fake";

function out(value: unknown): void {
  process.stdout.write(`${JSON.stringify(value)}\n`);
}

function pieces(): string[] {
  const file = process.env["FAKE_CLAUDE_TEXT"];
  if (!file) return ["root = Card([h, t])\n", 'h = CardHeader("Olá")\n', 't = TextContent("Bom dia")\n'];
  const text = readFileSync(file, "utf8");
  const size = Number(process.env["FAKE_CLAUDE_CHUNK"] ?? "40");
  const chars = Array.from(text);
  const list: string[] = [];
  for (let i = 0; i < chars.length; i += size) list.push(chars.slice(i, i + size).join(""));
  return list;
}

let input = "";
process.stdin.setEncoding("utf8");
for await (const part of process.stdin) input += part as string;

const log = process.env["FAKE_CLAUDE_LOG"];
if (log) {
  appendFileSync(
    log,
    `${JSON.stringify({ argv: args, cwd: process.cwd(), pid: process.pid, hasKey: process.env["ANTHROPIC_API_KEY"] !== undefined, input })}\n`,
  );
}

if (mode === "exit1") {
  process.stderr.write("Starting...\nError: Invalid API key · Please run /login\n");
  process.exit(1);
}

out({ type: "system", subtype: "init", cwd: process.cwd(), session_id: session, tools: [], mcp_servers: [], model });
if (mode === "malformed") {
  process.stdout.write("this is not json\n");
  process.stdout.write("[1,2,3]\n");
}
if (mode === "slow-first") await sleep(60_000);
out({ type: "stream_event", event: { type: "message_start", message: { model, role: "assistant" } }, session_id: session });
out({ type: "stream_event", event: { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } }, session_id: session });
let text = "";
for (const [i, piece] of pieces().entries()) {
  await sleep(delay);
  text += piece;
  out({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: piece } }, session_id: session });
  if (mode === "hang" && i === 0) await sleep(600_000);
}
out({ type: "stream_event", event: { type: "content_block_stop", index: 0 }, session_id: session });
out({ type: "assistant", message: { model, role: "assistant", content: [{ type: "text", text }] }, session_id: session });
out({ type: "stream_event", event: { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 42 } }, session_id: session });
out({ type: "stream_event", event: { type: "message_stop" }, session_id: session });
if (mode === "no-result") process.exit(0);
if (mode === "error-result") {
  out({ type: "result", subtype: "success", is_error: true, result: "API Error: 529 Overloaded", session_id: session });
  process.exit(1);
}
out({
  type: "result",
  subtype: "success",
  is_error: false,
  duration_ms: 1234,
  result: text,
  session_id: session,
  usage: { input_tokens: 7, cache_creation_input_tokens: 11000, cache_read_input_tokens: 0, output_tokens: 42 },
  modelUsage: { [model]: { inputTokens: 7, outputTokens: 42 } },
});
if (mode === "malformed") process.stdout.write('{"type":"result", truncated');
if (mode === "linger") await sleep(600_000);
