// The stdio front (src/stdio.ts) as an MCP client starts it: `node src/cli.ts`
// with no arguments, on port 8798 only (never the live bridge's 8787).
// Election (owner, forwarder), takeover, a foreign program on the port, and
// stdout that carries only JSON-RPC. The long wait (a 330 s wait_for_action
// through a forwarder) runs only with OPENUI_LONG_TEST=1.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { PACKAGE } from "../src/config.ts";
import { alive, FAKE, text, until } from "./harness.ts";

const PORT = 8798;
const CLI = new URL("../src/cli.ts", import.meta.url).pathname;
let home: string;

function env(): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(process.env)) if (v !== undefined) out[k] = v;
  return {
    ...out,
    BRIDGE_PORT: String(PORT),
    BRIDGE_HOST: "127.0.0.1",
    BRIDGE_SOURCE: "claude-code",
    BRIDGE_CLAUDE_BIN: FAKE,
    ANTHROPIC_API_KEY: "",
    OPENUI_HOME: home,
  };
}

interface Copy {
  client: Client;
  transport: StdioClientTransport;
  stderr: () => string;
}

/** Starts a copy of the bridge as a stdio MCP server and connects a client to it. */
async function copy(): Promise<Copy> {
  const transport = new StdioClientTransport({ command: process.execPath, args: [CLI], env: env(), stderr: "pipe" });
  let err = "";
  transport.stderr?.on("data", (b: Buffer) => (err += b.toString("utf8")));
  const client = new Client({ name: "stdio-test", version: "1" });
  await client.connect(transport);
  return { client, transport, stderr: () => err };
}

async function bridgeInfo(): Promise<{ name: string; pid: number }> {
  const res = await fetch(`http://127.0.0.1:${PORT}/bridge`);
  return (await res.json()) as { name: string; pid: number };
}

async function portFree(): Promise<boolean> {
  try {
    await fetch(`http://127.0.0.1:${PORT}/health`);
    return false;
  } catch {
    return true;
  }
}

before(() => {
  home = mkdtempSync(join(tmpdir(), "openui-stdio-"));
});
after(() => rmSync(home, { recursive: true, force: true }));

describe("stdio front", () => {
  it("owner, forwarder, takeover", async () => {
    assert.ok(await portFree(), `port ${PORT} must be free for this test`);
    const a = await copy();
    const b = { current: undefined as Copy | undefined };
    try {
      const aPid = a.transport.pid!;
      const tools = (await a.client.listTools()).tools.map((t) => t.name).sort();
      assert.ok(tools.includes("show") && tools.includes("wait_for_action") && tools.includes("state"));
      assert.match(text(await a.client.callTool({ name: "state", arguments: {} })), /Tablet: not connected/);
      const info = await bridgeInfo();
      assert.equal(info.name, PACKAGE.name);
      assert.equal(info.pid, aPid);
      assert.match(a.stderr(), /this copy owns port 8798/);

      // The HTTP endpoint lists the same tools.
      const http = new Client({ name: "http-test", version: "1" });
      await http.connect(new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${PORT}/mcp`)));
      assert.deepEqual((await http.listTools()).tools.map((t) => t.name).sort(), tools);
      await http.close();

      // A second copy forwards to the first.
      b.current = await copy();
      const bc = b.current;
      assert.deepEqual((await bc.client.listTools()).tools.map((t) => t.name).sort(), tools);
      assert.match(text(await bc.client.callTool({ name: "state", arguments: {} })), /Tablet: not connected/);
      assert.match(bc.stderr(), new RegExp(`forwarding to the bridge on port 8798 \\(pid ${aPid}`));
      assert.equal((await bridgeInfo()).pid, aPid);

      // The first one's client ends: the second takes the port over on its next call.
      await a.client.close();
      await until(() => !alive(aPid), 15000);
      assert.match(text(await bc.client.callTool({ name: "state", arguments: {} })), /Tablet: not connected/);
      assert.match(bc.stderr(), /took over port 8798/);
      assert.equal((await bridgeInfo()).pid, bc.transport.pid);
      assert.equal(await (await fetch(`http://127.0.0.1:${PORT}/health`)).text(), "ok\n");
      // The prompt and resource with the install guide.
      const guide = await bc.client.getPrompt({ name: "kobo-install" });
      assert.match(JSON.stringify(guide.messages), /Install OpenUI on a Kobo/);
      const res = await bc.client.readResource({ uri: "openui://kobo-install" });
      assert.match(JSON.stringify(res.contents), /Install OpenUI on a Kobo/);
    } finally {
      await a.client.close().catch(() => {});
      await b.current?.client.close().catch(() => {});
    }
    await until(() => true);
    for (let i = 0; i < 100 && !(await portFree()); i++) await new Promise((r) => setTimeout(r, 50));
    assert.ok(await portFree(), "every copy has let the port go");
  });

  it("a foreign program on the port: exit 1 with a message on stderr", async () => {
    const foreign = createServer((_req, res) => res.end("ok"));
    await new Promise<void>((r) => foreign.listen(PORT, "127.0.0.1", r));
    try {
      const child = spawn(process.execPath, [CLI], { env: env(), stdio: ["pipe", "pipe", "pipe"] });
      let out = "";
      let err = "";
      child.stdout.on("data", (b: Buffer) => (out += b.toString("utf8")));
      child.stderr.on("data", (b: Buffer) => (err += b.toString("utf8")));
      const code = await new Promise<number | null>((r) => child.on("close", r));
      assert.equal(code, 1);
      assert.match(err, /port 8798 is used by another program; set BRIDGE_PORT/);
      assert.equal(out, "");
    } finally {
      await new Promise<void>((r) => foreign.close(() => r()));
    }
  });

  it("stdout carries only JSON-RPC, and every request gets its answer", async () => {
    const child = spawn(process.execPath, [CLI], { env: env(), stdio: ["pipe", "pipe", "pipe"] });
    let out = "";
    child.stdout.on("data", (b: Buffer) => (out += b.toString("utf8")));
    child.stderr.resume();
    const send = (m: object) => child.stdin.write(`${JSON.stringify(m)}\n`);
    send({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "raw", version: "1" } },
    });
    await until(() => out.includes('"id":1'), 10000);
    send({ jsonrpc: "2.0", method: "notifications/initialized" });
    send({ jsonrpc: "2.0", id: 2, method: "tools/list" });
    send({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "state", arguments: {} } });
    child.stdin.write("this is not json\n");
    child.stdin.end(); // a piped client: the calls under way still finish
    const code = await new Promise<number | null>((r) => child.on("close", r));
    assert.equal(code, 0);
    const lines = out.split("\n").filter((l) => l !== "");
    const messages = lines.map((l) => JSON.parse(l) as { jsonrpc: string; id?: unknown; error?: { code: number } });
    for (const m of messages) assert.equal(m.jsonrpc, "2.0");
    assert.deepEqual(messages.map((m) => m.id).sort(), [1, 2, 3, null].sort());
    assert.equal(messages.find((m) => m.id === null)?.error?.code, -32700);
  });

  it("a long wait through a forwarder ends by its own timeout (OPENUI_LONG_TEST=1)", { skip: process.env["OPENUI_LONG_TEST"] !== "1" }, async () => {
    const a = await copy();
    const b = await copy();
    try {
      const t0 = Date.now();
      const r = await b.client.callTool({ name: "wait_for_action", arguments: { timeout_s: 330 } }, undefined, { timeout: 400_000 });
      const s = (Date.now() - t0) / 1000;
      assert.ok(s >= 329, `waited ${s} s`);
      assert.doesNotMatch(text(r), /restarted/);
    } finally {
      await b.client.close();
      await a.client.close();
    }
  });
});
