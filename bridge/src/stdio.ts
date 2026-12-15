// The stdio front: how an MCP client (Claude Code, Claude Desktop) starts the
// bridge itself, as a local stdio server (`openui-kobo` with no arguments).
//
// 1. It tries to bind the bridge's port (BRIDGE_PORT, default 8787). Bound:
//    this copy is the owner and runs the whole bridge (startBridge, the Kobo
//    routes, /mcp, its own Claude) in this process.
// 2. The port is taken: GET http://127.0.0.1:PORT/bridge. A live bridge
//    answers with the package's name: this copy forwards to it. Anything
//    else: the port belongs to another program, and the copy exits 1.
// 3. One path for MCP in both roles: each JSON-RPC line from stdin is POSTed
//    to http://127.0.0.1:PORT/mcp (stateless, see mcp.ts), even in the owner,
//    and each message of the reply (JSON or an SSE stream) is written to
//    stdout as one line. So there is one MCP server to keep in step, and a
//    takeover needs no state switch.
// 4. Takeover: a POST that cannot connect (ECONNREFUSED: the owner's client
//    ended) never arrived, so the copy claims the port again (it becomes the
//    owner, or finds the new one) and sends the same POST once more. A
//    connection cut in the middle of a call is not retried (show would draw
//    twice); the call answers an error that says to call again.
// 5. stdout carries only JSON-RPC; every log line goes to stderr (app.ts log).
//
// node:http, not fetch: a call such as wait_for_action may wait up to an hour
// without a byte (no progress token), and node:http sets no timeout.

import { request, type ClientRequest, type IncomingMessage } from "node:http";
import { createInterface } from "node:readline";
import { log, type BridgeInfo } from "./app.ts";
import { PACKAGE, type Config } from "./config.ts";
import { startBridge, type Bridge } from "./server.ts";

/** The address every copy talks to: /mcp answers this machine only. */
const LOOPBACK = "127.0.0.1";
/** How long GET /bridge may take before the port counts as another program's. */
const PROBE_TIMEOUT_MS = 3000;
/** Rounds of bind-then-probe before giving up (each lost race is one round). */
const CLAIM_ROUNDS = 5;
/** When stdin closes, how long the calls under way may still finish (a piped client); SIGTERM does not wait. */
const DRAIN_MS = 10_000;

type Json = Record<string, unknown>;

/** Who owns the port: this copy (with its bridge), or another copy of the bridge. */
export type Role = { kind: "owner"; bridge: Bridge } | { kind: "forwarder"; owner: BridgeInfo };

/** The port is used by a program that is not the bridge. */
export class PortTaken extends Error {}

function errCode(err: unknown): string | undefined {
  return typeof err === "object" && err !== null && "code" in err ? String((err as { code: unknown }).code) : undefined;
}

/**
 * GET /bridge on the port: the bridge's info when a copy of this package answers, "foreign" when another program
 * answers (or does not answer in time), "none" when nothing listens.
 */
export function probe(port: number, timeoutMs = PROBE_TIMEOUT_MS): Promise<BridgeInfo | "foreign" | "none"> {
  return new Promise((resolve) => {
    const req = request({ host: LOOPBACK, port, path: "/bridge", method: "GET", agent: false, timeout: timeoutMs }, (res) => {
      const parts: Buffer[] = [];
      res.on("data", (b: Buffer) => parts.push(b));
      res.on("error", () => resolve("foreign"));
      res.on("end", () => {
        try {
          const info = JSON.parse(Buffer.concat(parts).toString("utf8")) as Partial<BridgeInfo>;
          if (res.statusCode === 200 && info.name === PACKAGE.name) {
            resolve({ name: info.name, version: String(info.version), pid: Number(info.pid) });
            return;
          }
        } catch {
          // not JSON: another program
        }
        resolve("foreign");
      });
    });
    req.on("timeout", () => req.destroy(new Error("timeout")));
    req.on("error", (err) => resolve(errCode(err) === "ECONNREFUSED" ? "none" : "foreign"));
    req.end();
  });
}

/**
 * Binds the port (owner) or finds the live bridge on it (forwarder). Two copies may race: the loser of the bind
 * probes, and a probe that finds nothing (the owner just ended) binds again. Throws PortTaken for another program.
 */
export async function claimPort(config: Config, start = startBridge): Promise<Role> {
  for (let round = 0; round < CLAIM_ROUNDS; round++) {
    try {
      return { kind: "owner", bridge: await start(config) };
    } catch (err) {
      if (errCode(err) !== "EADDRINUSE") throw err;
    }
    const found = await probe(config.port);
    if (found === "foreign") {
      throw new PortTaken(`port ${config.port} is used by another program; set BRIDGE_PORT to another port`);
    }
    if (found !== "none") return { kind: "forwarder", owner: found };
  }
  throw new PortTaken(`port ${config.port} could not be bound nor reached; set BRIDGE_PORT to another port`);
}

/** A JSON-RPC error for request `id`. */
function rpcError(id: unknown, code: number, message: string): Json {
  return { jsonrpc: "2.0", id: id ?? null, error: { code, message } };
}

/** The messages of an SSE body (each event's data lines joined), as they arrive. */
function readSse(res: IncomingMessage, onData: (data: string) => void, done: () => void): void {
  let buffer = "";
  let data: string[] = [];
  const line = (raw: string) => {
    const l = raw.endsWith("\r") ? raw.slice(0, -1) : raw;
    if (l === "") {
      if (data.length > 0) onData(data.join("\n"));
      data = [];
    } else if (l.startsWith("data:")) data.push(l.slice(l.startsWith("data: ") ? 6 : 5));
  };
  res.setEncoding("utf8");
  res.on("data", (chunk: string) => {
    buffer += chunk;
    let nl = buffer.indexOf("\n");
    while (nl >= 0) {
      line(buffer.slice(0, nl));
      buffer = buffer.slice(nl + 1);
      nl = buffer.indexOf("\n");
    }
  });
  res.on("end", () => {
    if (buffer !== "") line(buffer);
    line("");
    done();
  });
}

/** One POST in flight, for a request with an id (notifications have none). */
interface Call {
  req: ClientRequest;
  cancelled: boolean;
}

export interface StdioFrontOptions {
  /** Writes one line (a JSON-RPC message, without the newline) to the client. */
  write(line: string): void;
  /** Builds and binds a bridge (default startBridge). */
  start?: typeof startBridge;
}

/** The stdio front of one copy: its role, the forwarding of each message, the takeover. */
export class StdioFront {
  role: Role | undefined;
  private readonly calls = new Map<string, Call>();
  private readonly pending = new Set<Promise<void>>();
  private protocolVersion: string | undefined;
  private claiming: Promise<Role> | undefined;
  private closed = false;

  private readonly config: Config;
  private readonly opts: StdioFrontOptions;

  constructor(config: Config, opts: StdioFrontOptions) {
    this.config = config;
    this.opts = opts;
  }

  /** Claims the port (see claimPort). Throws PortTaken. */
  start(): Promise<Role> {
    return this.claim("start");
  }

  /** One claim at a time: calls that fail together share it. */
  private claim(why: "start" | "takeover"): Promise<Role> {
    this.claiming ??= claimPort(this.config, this.opts.start).then(
      (role) => {
        this.role = role;
        this.claiming = undefined;
        if (role.kind === "owner") {
          log(`stdio: ${why === "start" ? "this copy owns" : "took over"} port ${this.config.port}; MCP goes over the loopback to /mcp`);
        } else {
          log(`stdio: forwarding to the bridge on port ${this.config.port} (pid ${role.owner.pid}, version ${role.owner.version})`);
        }
        return role;
      },
      (err: unknown) => {
        this.claiming = undefined;
        throw err;
      },
    );
    return this.claiming;
  }

  private send(message: Json): void {
    if (!this.closed) this.opts.write(JSON.stringify(message));
  }

  /** Handles one line from the client. */
  handle(line: string): void {
    if (line.trim() === "") return;
    let message: unknown;
    try {
      message = JSON.parse(line);
    } catch {
      this.send(rpcError(null, -32700, "Parse error: the line is not JSON."));
      return;
    }
    const m = (typeof message === "object" && message !== null && !Array.isArray(message) ? message : {}) as Json;
    if (m["method"] === "notifications/cancelled") {
      // Stateless /mcp cannot cancel by id: closing the POST of that call stops it.
      const id = (m["params"] as Json | undefined)?.["requestId"];
      const call = id === undefined ? undefined : this.calls.get(JSON.stringify(id));
      if (call) {
        call.cancelled = true;
        call.req.destroy();
      }
      return;
    }
    const p = this.forward(line, m, true).finally(() => this.pending.delete(p));
    this.pending.add(p);
  }

  /** Waits until every message sent so far has its answer, or `ms` have passed. */
  async drain(ms: number): Promise<void> {
    if (this.pending.size === 0) return;
    let timer: NodeJS.Timeout | undefined;
    await Promise.race([
      Promise.allSettled([...this.pending]),
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, ms);
      }),
    ]);
    clearTimeout(timer);
  }

  /** POSTs one message to /mcp and writes the reply's messages; on ECONNREFUSED, claims the port and sends it again. */
  private async forward(body: string, m: Json, retry: boolean): Promise<void> {
    const id = "method" in m && "id" in m ? m["id"] : undefined;
    const key = id === undefined ? undefined : JSON.stringify(id);
    let answered = false;
    const onMessage = (msg: unknown) => {
      const r = (typeof msg === "object" && msg !== null ? msg : {}) as Json;
      // An HTTP-level error has id null: give it the request's id, so the client can match it.
      if (id !== undefined && r["id"] === null && "error" in r) r["id"] = id;
      if (id !== undefined && r["id"] === id && ("result" in r || "error" in r)) {
        answered = true;
        if (m["method"] === "initialize") {
          const v = (r["result"] as Json | undefined)?.["protocolVersion"];
          if (typeof v === "string") this.protocolVersion = v;
        }
      }
      this.send(r);
    };
    try {
      await this.post(body, key, onMessage);
    } catch (err) {
      const call = key === undefined ? undefined : this.calls.get(key);
      if (key !== undefined) this.calls.delete(key);
      if (this.closed || call?.cancelled) return;
      if (errCode(err) === "ECONNREFUSED" && retry) {
        try {
          await this.claim("takeover");
        } catch (claimErr) {
          if (id !== undefined) this.send(rpcError(id, -32603, `The bridge is gone and its port cannot be taken: ${String(claimErr)}`));
          return;
        }
        return this.forward(body, m, false);
      }
      if (id !== undefined && !answered) {
        this.send(rpcError(id, -32603, "The bridge restarted during this call, so it did not finish; call again."));
      }
      return;
    }
    if (key !== undefined) this.calls.delete(key);
    if (id !== undefined && !answered) this.send(rpcError(id, -32603, "The bridge sent no answer to this call; call again."));
  }

  /** One POST to /mcp. Resolves when the reply has ended; rejects on a connection error. */
  private post(body: string, key: string | undefined, onMessage: (msg: unknown) => void): Promise<void> {
    return new Promise((resolve, reject) => {
      const headers: Record<string, string | number> = {
        "Content-Type": "application/json",
        Accept: "application/json, text/event-stream",
        "Content-Length": Buffer.byteLength(body),
      };
      if (this.protocolVersion !== undefined) headers["mcp-protocol-version"] = this.protocolVersion;
      // agent: false: a new connection per call, so a gone owner shows as ECONNREFUSED, not as a stale socket.
      const req = request({ host: LOOPBACK, port: this.config.port, path: "/mcp", method: "POST", headers, agent: false }, (res) => {
        const type = String(res.headers["content-type"] ?? "");
        res.on("error", reject);
        res.on("aborted", () => reject(Object.assign(new Error("the connection was cut"), { code: "ECONNRESET" })));
        if (type.includes("text/event-stream")) {
          readSse(
            res,
            (data) => {
              try {
                onMessage(JSON.parse(data));
              } catch {
                log("stdio: skipped an SSE event that is not JSON");
              }
            },
            () => (res.complete ? resolve() : reject(Object.assign(new Error("the reply was cut"), { code: "ECONNRESET" }))),
          );
          return;
        }
        const parts: Buffer[] = [];
        res.on("data", (b: Buffer) => parts.push(b));
        res.on("end", () => {
          if (!res.complete) {
            reject(Object.assign(new Error("the reply was cut"), { code: "ECONNRESET" }));
            return;
          }
          const text = Buffer.concat(parts).toString("utf8");
          if (text.trim() === "") return resolve(); // 202 for a notification or a response
          let parsed: unknown;
          try {
            parsed = JSON.parse(text);
          } catch {
            parsed = rpcError(null, -32603, `The bridge answered HTTP ${res.statusCode}: ${text.trim().slice(0, 200)}`);
          }
          for (const msg of Array.isArray(parsed) ? parsed : [parsed]) onMessage(msg);
          resolve();
        });
      });
      req.on("error", reject);
      if (key !== undefined) this.calls.set(key, { req, cancelled: false });
      req.end(body);
    });
  }

  /** Stops every call in flight and, in the owner, the bridge. */
  async close(): Promise<void> {
    this.closed = true;
    for (const call of this.calls.values()) call.req.destroy();
    this.calls.clear();
    const role = this.role ?? (this.claiming ? await this.claiming.catch(() => undefined) : undefined);
    if (role?.kind === "owner") await role.bridge.close();
  }
}

/**
 * Runs the stdio server on process.stdin and process.stdout until stdin closes or a SIGTERM or SIGINT comes. Resolves
 * with the exit code: 0, or 1 when the port belongs to another program.
 */
export async function runStdio(config: Config): Promise<number> {
  let broken = false;
  const front = new StdioFront(config, {
    write: (line) => {
      if (!broken) process.stdout.write(`${line}\n`);
    },
  });
  process.stdout.on("error", () => {
    broken = true; // the client is gone
  });
  try {
    await front.start();
  } catch (err) {
    console.error(`openui-kobo: ${err instanceof Error ? err.message : String(err)}`);
    return 1;
  }
  const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });
  lines.on("line", (line) => front.handle(line));
  const how = await new Promise<"eof" | "signal">((resolve) => {
    lines.once("close", () => resolve("eof"));
    process.stdout.once("error", () => resolve("signal"));
    process.once("SIGTERM", () => resolve("signal"));
    process.once("SIGINT", () => resolve("signal"));
  });
  lines.close();
  if (how === "eof") await front.drain(DRAIN_MS);
  await front.close();
  return 0;
}
