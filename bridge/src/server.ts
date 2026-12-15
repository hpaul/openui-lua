// The bridge between the Kobo and Claude.
//
// One process, one port (8787), two uses:
//   - chat mode: the Kobo sends its conversation (POST /turn) and the bridge
//     streams Claude's answer back as OpenUI Lang;
//   - tablet MCP server: an agent (Claude Code, Claude Desktop, any MCP
//     client) draws pages on the Kobo and gets the pen answers back
//     (POST /mcp, this machine only; the Kobo listens on /kobo/*).
//   When the user writes on a page and lifts the pen, the Kobo sends the
//   page to Claude by itself (POST /kobo/ask) and the answer streams to it,
//   on that page or as a new page (ask.ts).
// The routes are in app.ts. Every tablet event is appended to the event log
// (config.ts EVENTS_FILE). startBridge does not exit the process: the
// command line (cli.ts) decides what a failure means, for `serve` and for the
// stdio front (stdio.ts).

import type { Server } from "node:http";
import { createApp, log } from "./app.ts";
import { CLAUDE_CODE_CWD, claudeCodeSource } from "./claude-code.ts";
import { NO_SOURCE, type Config } from "./config.ts";
import { fileEventLog } from "./events.ts";
import { lanAddresses } from "./net.ts";
import { claudeSource, fakeSource, loadSystem, type ReplySource } from "./reply.ts";
import { Tablet, TABLET_DEFAULTS } from "./tablet.ts";

/** A running bridge. */
export interface Bridge {
  server: Server;
  tablet: Tablet;
  /** The port it listens on (config.port, or the one the system chose for port 0). */
  port: number;
  /** Closes the tablet and the HTTP server, open connections included. */
  close(): Promise<void>;
}

/** The reply source the config asks for, or undefined (see NO_SOURCE). */
function replySource(config: Config, system: string[]): ReplySource | undefined {
  if (config.source === "fake") return fakeSource(config);
  if (config.source === "api") return claudeSource(config, system);
  if (config.source === "claude-code" && config.claudeBin !== undefined) {
    return claudeCodeSource({ bin: config.claudeBin, model: config.model, effort: config.effort, system, note: log });
  }
  return undefined;
}

function modeLine(config: Config): string {
  if (config.source === "fake") return `fake mode, replaying ${config.fakeFile} at ${config.fakeCps} chars/s`;
  if (config.source === "api") return `API, model ${config.model}, effort ${config.effort}, max_tokens ${config.maxTokens}`;
  if (config.source === "claude-code") return `Claude Code (${config.claudeBin}), model ${config.model}, effort ${config.effort}`;
  return "no reply source, so POST /turn and POST /kobo/ask answer 503";
}

/**
 * Builds the bridge and listens on config.host:config.port. Rejects with the listen error (code EADDRINUSE when the
 * port is taken), after closing what it built.
 */
export async function startBridge(config: Config): Promise<Bridge> {
  // The system prompt files, read once: the sources get them all; the app shows the first two (MCP).
  const system = await loadSystem();
  const source = replySource(config, system);
  const [systemPrompt, einkNote] = system;
  const tablet = new Tablet({
    ...TABLET_DEFAULTS,
    log: fileEventLog(config.eventsFile),
    cps: config.pageCps,
    chunk: config.pageChunk,
  });
  const server = createApp(config, source, tablet, { systemPrompt: systemPrompt ?? "", einkNote: einkNote ?? "" });
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(config.port, config.host, () => {
        server.off("error", reject);
        resolve();
      });
    });
  } catch (err) {
    tablet.close();
    throw err;
  }
  server.on("error", (err) => log(`bridge: ${err.message}`));
  const address = server.address();
  const port = typeof address === "object" && address !== null ? address.port : config.port;

  log(`bridge listening on ${config.host}:${port} (${modeLine(config)})`);
  if (config.source === "claude-code") {
    const account = process.env["CLAUDE_CONFIG_DIR"] || "~/.claude (CLAUDE_CONFIG_DIR is not set)";
    log(`claude-code: the Claude Code login in ${account} answers; it counts against that Claude plan; runs in ${CLAUDE_CODE_CWD}`);
  }
  if (!source) log(NO_SOURCE);
  const lan = lanAddresses();
  if (lan.length > 0) log(`the Kobo can reach it at ${lan.map((ip) => `http://${ip}:${port}/turn`).join(" or ")}`);
  log(`MCP for agents on this machine: http://localhost:${port}/mcp`);
  log(`tablet events: ${config.eventsFile}`);

  let closing: Promise<void> | undefined;
  const close = () => {
    closing ??= new Promise<void>((resolve) => {
      tablet.close();
      server.close(() => resolve());
      server.closeAllConnections();
    });
    return closing;
  };
  return { server, tablet, port, close };
}
