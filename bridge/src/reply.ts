// The sources of a reply: Claude through the API, Claude through Claude
// Code's print mode (claude-code.ts), or a fake that replays an example
// file. Each one calls `write` with every piece of text as it arrives and
// resolves with the numbers for the log line.

import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import Anthropic from "@anthropic-ai/sdk";
import { BRIDGE_DIR, type Config } from "./config.ts";
import { toMessages, type Turn } from "./turns.ts";

export interface ReplyStats {
  model: string;
  stopReason: string | null;
  inputTokens?: number;
  cacheReadTokens?: number;
  cacheWriteTokens?: number;
  outputTokens?: number;
  /** claude-code only: a new session, a resumed one, or a new one with the earlier turns sent again. */
  session?: "new" | "resume" | "replay";
}

export function seconds(ms: number): string {
  return `${(ms / 1000).toFixed(2)}s`;
}

/** The numbers of a reply for the log line: model, tokens, stop reason. */
export function statsLine(s: ReplyStats): string {
  const parts = [`model=${s.model}`];
  if (s.session !== undefined) parts.push(`session=${s.session}`);
  if (s.inputTokens !== undefined) parts.push(`in=${s.inputTokens}`);
  if (s.cacheReadTokens !== undefined) parts.push(`cache_read=${s.cacheReadTokens}`);
  if (s.cacheWriteTokens !== undefined) parts.push(`cache_write=${s.cacheWriteTokens}`);
  if (s.outputTokens !== undefined) parts.push(`out=${s.outputTokens}`);
  parts.push(`stop=${s.stopReason ?? "none"}`);
  return parts.join(" ");
}

export type Write = (text: string) => void;
/** A source of replies. `forget` (claude-code only) drops what it remembers of earlier conversations. */
export type ReplySource = ((turns: Turn[], write: Write, signal: AbortSignal) => Promise<ReplyStats>) & { forget?: () => void };

/**
 * OpenUI's chat system prompt, unchanged (see README.md), then the e-ink note, then the edit note: how to answer on
 * the asked page with an OpenUI edit-mode patch (a fenced block tagged openui-edit, ask.ts), with OpenUI's own edit
 * mode section (packages/lang-core/src/parser/prompt.ts, editModeSection, unchanged) at its end.
 */
export const SYSTEM_FILES = ["system-prompt.txt", "eink-note.txt", "edit-note.txt"] as const;

export async function loadSystem(): Promise<string[]> {
  return Promise.all(SYSTEM_FILES.map((name) => readFile(resolve(BRIDGE_DIR, name), "utf8")));
}

export function claudeSource(config: Config, system: string[]): ReplySource {
  const client = new Anthropic({ apiKey: config.apiKey });
  // The system prompt is the same on every turn, so cache it (breakpoint on the last block).
  const systemBlocks: Anthropic.Beta.BetaTextBlockParam[] = system.map((text, i) =>
    i === system.length - 1 ? { type: "text", text, cache_control: { type: "ephemeral" } } : { type: "text", text },
  );
  return async (turns, write, signal) => {
    const stream = client.beta.messages.stream(
      {
        model: config.model,
        max_tokens: config.maxTokens,
        output_config: { effort: config.effort },
        system: systemBlocks,
        messages: toMessages(turns),
      },
      { signal },
    );
    stream.on("text", (delta) => write(delta));
    const message = await stream.finalMessage();
    const usage = message.usage;
    const stats: ReplyStats = {
      model: message.model,
      stopReason: message.stop_reason,
      inputTokens: usage.input_tokens,
      outputTokens: usage.output_tokens,
    };
    if (usage.cache_read_input_tokens != null) stats.cacheReadTokens = usage.cache_read_input_tokens;
    if (usage.cache_creation_input_tokens != null) stats.cacheWriteTokens = usage.cache_creation_input_tokens;
    return stats;
  };
}

/** Splits text into pieces of `size` characters (code points, never half a character). */
export function splitChars(text: string, size: number): string[] {
  const chars = Array.from(text);
  const pieces: string[] = [];
  for (let i = 0; i < chars.length; i += size) pieces.push(chars.slice(i, i + size).join(""));
  return pieces;
}

/** Replays config.fakeFile at config.fakeCps characters per second. No API call. */
export function fakeSource(config: Config): ReplySource {
  const delayMs = (config.fakeChunk / config.fakeCps) * 1000;
  return async (_turns, write, signal) => {
    const text = await readFile(config.fakeFile, "utf8"); // read each turn, so edits show at once
    for (const piece of splitChars(text, config.fakeChunk)) {
      await sleep(delayMs, undefined, { signal });
      write(piece);
    }
    return { model: `fake:${config.fakeFile.slice(config.fakeFile.lastIndexOf("/") + 1)}`, stopReason: "end_turn" };
  };
}
