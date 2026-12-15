#!/usr/bin/env node
// The command line of the openui-kobo package (bin: bridge/dist/cli.js).
//
//   openui-kobo                 the stdio MCP server for its client (Claude Code,
//                               Claude Desktop), plus the bridge's HTTP port for
//                               the Kobo; forwards to a bridge that already runs
//                               (stdio.ts)
//   openui-kobo serve [--fake]  the HTTP bridge only, as before (server.ts)
//   openui-kobo install [mount] [--ssh HOST] [--bridge-url URL]
//                               copies the plugin onto the Kobo (kobo-install.ts)
//   openui-kobo guide [name]    prints skills/<name>/SKILL.md (default kobo-install)
//   openui-kobo --version | help

import { describe } from "./app.ts";
import { loadConfig, PACKAGE, readSkill, type Config } from "./config.ts";
import { DEFAULT_MOUNT, install } from "./kobo-install.ts";
import { startBridge } from "./server.ts";
import { runStdio } from "./stdio.ts";

const HELP = `${PACKAGE.name} ${PACKAGE.version}: OpenUI on a Kobo e-ink tablet, drawn and answered by hand.

Usage:
  ${PACKAGE.name}                      MCP server over stdio (an MCP client starts it), plus the bridge
                                   for the Kobo on port BRIDGE_PORT (default 8787)
  ${PACKAGE.name} serve [--fake]       the bridge only (HTTP; MCP at http://localhost:8787/mcp)
  ${PACKAGE.name} install [mount] [--ssh HOST] [--bridge-url URL]
                                   copy the OpenUI plugin onto a Kobo with KOReader
                                   (mount default ${DEFAULT_MOUNT})
  ${PACKAGE.name} guide [name]         print the install guide (skill kobo-install)
  ${PACKAGE.name} --version

Add it to Claude Code: claude mcp add --scope user openui-tablet -- npx -y ${PACKAGE.name}
`;

function fail(message: string): never {
  console.error(`${PACKAGE.name}: ${message}`);
  process.exit(1);
}

function config(argv: readonly string[]): Config {
  try {
    return loadConfig(argv);
  } catch (err) {
    fail(describe(err));
  }
}

/** `serve`: the HTTP bridge until SIGINT or SIGTERM. */
async function serve(argv: readonly string[]): Promise<void> {
  const c = config(argv);
  try {
    const bridge = await startBridge(c);
    const stop = () => void bridge.close();
    process.once("SIGINT", stop);
    process.once("SIGTERM", stop);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    fail(code === "EADDRINUSE" ? `port ${c.port} is in use. Set BRIDGE_PORT to another port.` : describe(err));
  }
}

/** `install [mount] [--ssh HOST] [--bridge-url URL]`. */
async function installCommand(argv: readonly string[]): Promise<void> {
  let mount: string | undefined;
  let ssh: string | undefined;
  let bridgeUrl: string | undefined;
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!;
    if (a === "--ssh" || a === "--bridge-url") {
      const value = argv[++i];
      if (value === undefined || value.startsWith("--")) fail(`${a} needs a value`);
      if (a === "--ssh") ssh = value;
      else bridgeUrl = value;
    } else if (a.startsWith("--")) fail(`unknown option ${a}`);
    else if (mount === undefined) mount = a;
    else fail(`one mount point only, got "${mount}" and "${a}"`);
  }
  try {
    await install({
      mount: mount ?? DEFAULT_MOUNT,
      ...(ssh !== undefined ? { ssh } : {}),
      ...(bridgeUrl !== undefined ? { bridgeUrl } : {}),
    });
  } catch (err) {
    fail(describe(err));
  }
}

async function main(argv: readonly string[]): Promise<void> {
  const [cmd, ...rest] = argv;
  if (cmd === undefined) {
    // A person typed the command: say what it is instead of waiting for JSON-RPC.
    if (process.stdin.isTTY) {
      process.stdout.write(HELP);
      return;
    }
    process.exit(await runStdio(config([])));
  }
  if (cmd === "serve") return serve(rest);
  if (cmd === "install") return installCommand(rest);
  if (cmd === "guide") {
    try {
      process.stdout.write(readSkill(rest[0] ?? "kobo-install"));
    } catch (err) {
      fail(describe(err));
    }
    return;
  }
  if (cmd === "--version" || cmd === "-v") {
    process.stdout.write(`${PACKAGE.version}\n`);
    return;
  }
  if (cmd === "help" || cmd === "--help" || cmd === "-h") {
    process.stdout.write(HELP);
    return;
  }
  process.stderr.write(HELP);
  fail(`unknown command "${cmd}"`);
}

await main(process.argv.slice(2));
