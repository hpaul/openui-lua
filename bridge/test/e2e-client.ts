// A manual end-to-end check: calls the tablet MCP server like an agent.
//   node test/e2e-client.ts show <file.oui>     draw a page
//   node test/e2e-client.ts ask <file.oui> [s]  draw it and wait for the answer
//   node test/e2e-client.ts state
//   MCP_ARGS='{"pages":[2]}' node test/e2e-client.ts remove_cards   any tool, its arguments as JSON
// MCP_URL overrides http://localhost:8787/mcp. With SAVE_DIR set, images
// (handwriting) are also written there as ink-<n>.png.

import { readFileSync, writeFileSync } from "node:fs";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";

const [cmd = "state", file, seconds] = process.argv.slice(2);
const client = new Client({ name: "e2e", version: "1" });
await client.connect(new StreamableHTTPClientTransport(new URL(process.env["MCP_URL"] ?? "http://localhost:8787/mcp")));
const args: Record<string, unknown> = {};
if (file) args["openui"] = readFileSync(file, "utf8");
if (seconds) args["timeout_s"] = Number(seconds);
Object.assign(args, JSON.parse(process.env["MCP_ARGS"] ?? "{}") as Record<string, unknown>);
const t0 = performance.now();
const r = await client.callTool({ name: cmd, arguments: args }, undefined, { timeout: 3_600_000, resetTimeoutOnProgress: true });
console.log(`${cmd} took ${((performance.now() - t0) / 1000).toFixed(1)} s, isError=${String(r["isError"] ?? false)}`);
for (const c of r.content as Array<{ type: string; text?: string; data?: string; mimeType?: string }>) {
  if (c.type === "text") console.log(c.text);
  else console.log(`[${c.type} ${c.mimeType} ${c.data?.length ?? 0} base64 chars]`);
}
const saveDir = process.env["SAVE_DIR"];
if (saveDir) {
  let n = 0;
  for (const c of r.content as Array<{ type: string; data?: string }>) {
    if (c.type === "image" && c.data) writeFileSync(`${saveDir}/ink-${++n}.png`, Buffer.from(c.data, "base64"));
  }
  console.log(`saved ${n} image(s) in ${saveDir}`);
}
await client.close();
