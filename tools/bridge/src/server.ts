// The bridge between the Kobo and Claude. Development tooling.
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
// The routes are in app.ts. Every tablet event is appended to
// .local/kobo-events.jsonl.

import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { networkInterfaces } from "node:os";
import { createApp, describe, log } from "./app.ts";
import { CLAUDE_CODE_CWD, claudeCodeSource } from "./claude-code.ts";
import { BRIDGE_DIR, loadConfig, NO_SOURCE, type Config } from "./config.ts";
import { fileEventLog } from "./events.ts";
import { claudeSource, fakeSource, loadSystem, SYSTEM_FILES, type ReplySource } from "./reply.ts";
import { Tablet, TABLET_DEFAULTS } from "./tablet.ts";

function lanAddresses(): string[] {
  const out: string[] = [];
  for (const list of Object.values(networkInterfaces())) {
    for (const a of list ?? []) if (a.family === "IPv4" && !a.internal) out.push(a.address);
  }
  return out;
}

async function main(): Promise<void> {
  let config: Config;
  try {
    config = loadConfig(process.argv.slice(2));
  } catch (err) {
    console.error(`bridge: ${describe(err)}`);
    process.exit(1);
  }
  let source: ReplySource | undefined;
  if (config.source === "fake") source = fakeSource(config);
  else if (config.source === "api") source = claudeSource(config, await loadSystem());
  else if (config.source === "claude-code" && config.claudeBin !== undefined) {
    source = claudeCodeSource({
      bin: config.claudeBin,
      model: config.model,
      effort: config.effort,
      system: await loadSystem(),
      note: log,
    });
  }
  const [systemPrompt, einkNote] = await Promise.all(
    SYSTEM_FILES.map((name) => readFile(resolve(BRIDGE_DIR, name), "utf8")),
  );
  const tablet = new Tablet({
    ...TABLET_DEFAULTS,
    log: fileEventLog(config.eventsFile),
    cps: config.pageCps,
    chunk: config.pageChunk,
  });
  const server = createApp(config, source, tablet, { systemPrompt: systemPrompt ?? "", einkNote: einkNote ?? "" });

  server.on("error", (err: NodeJS.ErrnoException) => {
    if (err.code === "EADDRINUSE") console.error(`bridge: port ${config.port} is in use. Set BRIDGE_PORT to another port.`);
    else console.error(`bridge: ${err.message}`);
    process.exit(1);
  });
  const stop = () => {
    tablet.close();
    server.close();
    server.closeAllConnections();
  };
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);
  server.listen(config.port, config.host, () => {
    const mode =
      config.source === "fake"
        ? `fake mode, replaying ${config.fakeFile} at ${config.fakeCps} chars/s`
        : config.source === "api"
          ? `API, model ${config.model}, effort ${config.effort}, max_tokens ${config.maxTokens}`
          : config.source === "claude-code"
            ? `Claude Code (${config.claudeBin}), model ${config.model}, effort ${config.effort}`
            : "no reply source, so POST /turn and POST /kobo/ask answer 503";
    log(`bridge listening on ${config.host}:${config.port} (${mode})`);
    if (config.source === "claude-code") {
      const account = process.env["CLAUDE_CONFIG_DIR"] || "~/.claude (CLAUDE_CONFIG_DIR is not set)";
      log(`claude-code: the Claude Code login in ${account} answers; it counts against that Claude plan; runs in ${CLAUDE_CODE_CWD}`);
    }
    if (!source) log(NO_SOURCE);
    const lan = lanAddresses();
    if (lan.length > 0) log(`the Kobo can reach it at ${lan.map((ip) => `http://${ip}:${config.port}/turn`).join(" or ")}`);
    log(`MCP for agents on this machine: http://localhost:${config.port}/mcp`);
    log(`tablet events: ${config.eventsFile}`);
  });
}

await main();
