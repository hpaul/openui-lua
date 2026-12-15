// What the bridge's test files share (tablet, edit, ask and claude-code
// .test.ts): the fake `claude` and its run log, a test PNG and answer, the
// bridge's config and tablet options with short waits, a tablet that each
// test can replace, an MCP client and small waits. Not a test file itself
// (npm test runs test/*.test.ts).

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { Server } from "node:http";
import type { AddressInfo } from "node:net";
import { setTimeout as sleep } from "node:timers/promises";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { DEFAULTS, type Config } from "../src/config.ts";
import type { EventLog } from "../src/events.ts";
import type { Tablet, TabletOptions } from "../src/tablet.ts";

/** The fake `claude` (test/fake-claude.ts). */
export const FAKE = new URL("./fake-claude.ts", import.meta.url).pathname;
/** A 1x1 PNG, base64. */
export const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg==";
/** An answer page. */
export const ANSWER = 'root = Card([h, t])\nh = CardHeader("Olá")\nt = TextContent("Bom dia")\n';

/** The bridge's config for a test: the claude-code source with the fake claude; `over` changes fields. */
export function config(over: Partial<Config> = {}): Config {
  return {
    host: "127.0.0.1",
    port: 0,
    fake: false,
    source: "claude-code",
    claudeBin: FAKE,
    model: "claude-test",
    maxTokens: 100,
    effort: "low",
    apiKey: undefined,
    fakeFile: "",
    fakeCps: 1,
    fakeChunk: 1,
    maxBodyBytes: DEFAULTS.maxBodyBytes,
    pageCps: 30000,
    pageChunk: 50,
    eventsFile: "/dev/null",
    channel: "off",
    ...over,
  };
}

/**
 * The skip reason of a test of the bridge's own Claude answering an ask (ask.ts): routing no longer calls it
 * (Tablet.routeAsk), and the step that deletes ask.ts deletes these tests with it.
 */
export const OWN_CLAUDE_GONE = "the bridge's own Claude no longer answers asks (Tablet.routeAsk); delete this test with ask.ts";

/** Tablet options for a test (short waits) that log to `log`; `over` changes fields. */
export function tabletOptions(log: EventLog, over: Partial<TabletOptions> = {}): TabletOptions {
  return { log, cps: 30000, chunk: 50, holdMs: 300, connectWaitMs: 400, ackSlackMs: 1000, disconnectGraceMs: 300, ...over };
}

/** A Tablet that is always the one `current()` returns: the app keeps it, so each test can have a fresh tablet. */
export function proxyTo(current: () => Tablet): Tablet {
  return new Proxy({} as Tablet, {
    get(_t, key) {
      const tablet = current();
      const v = Reflect.get(tablet, key, tablet);
      return typeof v === "function" ? v.bind(tablet) : v;
    },
  });
}

/** Starts `server` on a free port of 127.0.0.1; returns its base URL. */
export async function serve(server: Server): Promise<string> {
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

/** An MCP client of the bridge at `base`. */
export async function mcpClient(base: string): Promise<Client> {
  const client = new Client({ name: "test", version: "1" });
  await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp`)));
  return client;
}

/** The text parts of a tool result, one per line. */
export function text(r: unknown): string {
  const c = (r as CallToolResult).content;
  return c.filter((x) => x.type === "text").map((x) => (x as { text: string }).text).join("\n");
}

/** The runs of the fake claude, from its log file (FAKE_CLAUDE_LOG), oldest first. */
export function readRuns<T>(logFile: string): T[] {
  try {
    return readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l) as T);
  } catch {
    return [];
  }
}

/** The message content a run of the fake claude got. */
export function inputOf(run: { input: string }): Array<{ type: string; text?: string }> {
  return (JSON.parse(run.input) as { message: { content: Array<{ type: string; text?: string }> } }).message.content;
}

/** Waits up to `ms` for `cond`; fails the test when it never holds. */
export async function until(cond: () => boolean, ms = 3000): Promise<void> {
  for (let t = 0; t < ms && !cond(); t += 10) await sleep(10);
  assert.ok(cond(), "condition within time");
}

/** Whether process `pid` still runs. */
export function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}
