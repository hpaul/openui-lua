// The bridge's HTTP routes.
//
//   POST /turn          chat mode: body {"turns": [...]} (see turns.ts); reply:
//                       the model's text, streamed as HTTP chunks
//                       (text/plain; charset=utf-8), one chunk per text delta.
//   GET  /health        "ok", to test the network from the Kobo.
//   GET  /bridge        {"name", "version", "pid"}: tells a second copy of the
//                       bridge (stdio.ts) that this port is a live bridge
//   GET  /kobo/listen   the tablet's long poll for pages (see kobo.ts)
//   POST /kobo/action   an OpenUI action from the tablet (on an answer page:
//                       the next turn of Claude's conversation, see ask.ts)
//   POST /kobo/event    a pen gesture from the tablet
//   POST /kobo/page     a change the user made on a page of the tablet's document
//   POST /kobo/ask      the user wrote on a page and lifted the pen (the tablet
//                       asks by itself): an agent that listens gets it, else
//                       Claude answers with an edit of the page or a new page,
//                       streamed through /kobo/listen (ask.ts)
//   POST /kobo/view     the canvas as drawn, for a view op (view_canvas)
//   POST /kobo/op       what came of a request the user answered (request_clear,
//                       remove_cards, or the bridge's Claude's request)
//   POST /kobo/new-document  the user started a new document on the tablet:
//                       the bridge starts afresh (see NewDocument below)
//   POST /mcp           the MCP server for agents (see mcp.ts), this machine only
//
// For /turn, an error before the first chunk comes back as a short plain-text
// body with a 4xx or 5xx status. An error after it is logged and the
// connection is closed without the final chunk, so the client cannot take a
// cut reply for a whole one.

import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import Anthropic from "@anthropic-ai/sdk";
import { Asker, AskError, fromAction, type AskRoute } from "./ask.ts";
import { NO_SOURCE, PACKAGE, type Config } from "./config.ts";
import {
  listenCan,
  listenHave,
  MAX_ACTION_BYTES,
  MAX_EVENT_BYTES,
  MAX_OP_REPORT_BYTES,
  MAX_PAGE_REPORT_BYTES,
  parseAction,
  parseAsk,
  parseGesture,
  parseNewDocument,
  parseOpReport,
  parsePageReport,
  parseView,
  type KoboAction,
  type NewDocumentReport,
} from "./kobo.ts";
import { handleMcp, type McpHooks, type McpTexts } from "./mcp.ts";
import { seconds, statsLine, type ReplySource, type ReplyStats } from "./reply.ts";
import type { Tablet } from "./tablet.ts";
import { parseTurns } from "./turns.ts";

export class HttpError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

/** A log line, on stderr: in stdio mode (stdio.ts) stdout carries only JSON-RPC. */
export function log(line: string): void {
  console.error(`${new Date().toISOString()} ${line}`);
}

function sendText(res: ServerResponse, status: number, text: string): void {
  res.writeHead(status, { "Content-Type": "text/plain; charset=utf-8", "Content-Length": Buffer.byteLength(text) });
  res.end(text);
}

function sendJson(res: ServerResponse, status: number, value: unknown): void {
  const body = JSON.stringify(value);
  res.writeHead(status, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) });
  res.end(body);
}

/** What GET /bridge answers. */
export interface BridgeInfo {
  name: string;
  version: string;
  pid: number;
}

export function bridgeInfo(): BridgeInfo {
  return { name: PACKAGE.name, version: PACKAGE.version, pid: process.pid };
}

async function readBody(req: IncomingMessage, limit: number): Promise<string> {
  const parts: Buffer[] = [];
  let size = 0;
  for await (const part of req) {
    const buf = part as Buffer;
    size += buf.length;
    if (size > limit) throw new HttpError(413, `The request is larger than ${limit} bytes.`);
    parts.push(buf);
  }
  return Buffer.concat(parts).toString("utf8");
}

async function readJson(req: IncomingMessage, limit: number): Promise<unknown> {
  try {
    return JSON.parse(await readBody(req, limit));
  } catch (err) {
    if (err instanceof HttpError) throw err;
    throw new HttpError(400, "The body is not valid JSON.");
  }
}

/** A short message for an error, without the stack. */
export function describe(err: unknown): string {
  if (err instanceof Anthropic.APIError) return `Claude API error ${err.status ?? "(no status)"}: ${err.message}`;
  if (err instanceof Error) return err.message;
  return String(err);
}

async function handleTurn(req: IncomingMessage, res: ServerResponse, config: Config, source: ReplySource | undefined) {
  const t0 = performance.now();
  const body = await readJson(req, config.maxBodyBytes);
  const parsed = parseTurns(body);
  if (!parsed.ok) throw new HttpError(400, `Bad request: ${parsed.error}.`);
  if (!source) throw new HttpError(503, NO_SOURCE);

  const abort = new AbortController();
  res.on("close", () => {
    if (!res.writableFinished) abort.abort();
  });

  let firstMs: number | undefined;
  let bytes = 0;
  const write = (text: string) => {
    if (text === "" || res.destroyed) return;
    if (firstMs === undefined) {
      firstMs = performance.now() - t0;
      res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
    }
    bytes += Buffer.byteLength(text);
    res.write(text);
  };

  let stats: ReplyStats;
  try {
    stats = await source(parsed.turns, write, abort.signal);
  } catch (err) {
    const total = seconds(performance.now() - t0);
    if (abort.signal.aborted) {
      log(`turn cancelled by the client after ${total}`);
      return;
    }
    if (firstMs === undefined) throw new HttpError(502, describe(err));
    log(`turn error mid-stream after ${total} (${bytes} bytes sent): ${describe(err)}`);
    res.destroy();
    return;
  }
  const total = performance.now() - t0;
  if (firstMs === undefined) {
    log(`turn ${statsLine(stats)} total=${seconds(total)} no text`);
    throw new HttpError(502, `The model returned no text (stop reason: ${stats.stopReason ?? "none"}).`);
  }
  res.end();
  log(`turn ${statsLine(stats)} first=${seconds(firstMs)} total=${seconds(total)} bytes=${bytes}`);
}

function peer(req: IncomingMessage): string {
  return (req.socket.remoteAddress ?? "?").replace(/^::ffff:/, "");
}

/** POST /kobo/ask: answers "agent", or "page <id>" / "edit <id>" once Claude writes (see ask.ts). */
async function handleAsk(req: IncomingMessage, res: ServerResponse, asker: Asker) {
  const parsed = parseAsk(await readJson(req, MAX_PAGE_REPORT_BYTES));
  if (!parsed.ok) throw new HttpError(400, `Bad ask: ${parsed.error}.`);
  const client = new AbortController();
  res.on("close", () => {
    if (!res.writableFinished) client.abort();
  });
  let r: AskRoute;
  try {
    r = await asker.route(parsed.value, peer(req), client.signal);
  } catch (err) {
    if (client.signal.aborted) return;
    if (err instanceof AskError) throw new HttpError(err.status, err.message);
    throw err;
  }
  sendText(res, 200, r.to === "agent" ? "agent\n" : `${r.how} ${r.id}\n`);
}

/**
 * Starts a new document: stops Claude's turn under way, drops the tablet's history and asks (Tablet.newDocument),
 * and makes the reply source forget its sessions, so the next ask starts a new conversation. From the tablet, a
 * retried POST for the same new document (info.doc) does nothing. Returns what was dropped, or undefined for a retry.
 */
type NewDocument = (by: "tablet" | "mcp", info?: NewDocumentReport) => { pages: number; asks: number } | undefined;

/** A press on one of Claude's answer pages that came as POST /kobo/action: the next turn of the conversation. */
function answerPress(action: KoboAction, from: string, tablet: Tablet, asker: Asker): void {
  asker.route(fromAction(action, tablet.record(action.page)), from, new AbortController().signal).then(
    (r) =>
      log(
        `/kobo/action on answer page ${action.page}: ` +
          (r.to === "agent" ? "given to the agent that listens" : `Claude writes ${r.how === "edit" ? "an edit of page" : "page"} ${r.id}`),
      ),
    (err: unknown) => {
      const message = describe(err);
      log(`/kobo/action on answer page ${action.page}: not answered: ${message}`);
      // Refused before it was recorded (busy, no source): the event log says so; later errors it has already.
      if (err instanceof AskError && err.status !== 499 && err.status !== 502) {
        tablet.opts.log.write("ask-error", { page: action.page, message });
      }
    },
  );
}

async function handleKobo(path: string, req: IncomingMessage, res: ServerResponse, tablet: Tablet, asker: Asker, newDocument: NewDocument) {
  if (path === "/kobo/listen") {
    if (req.method !== "GET") throw new HttpError(405, "Use GET /kobo/listen.");
    tablet.listen(res, listenHave(req.url ?? ""), peer(req), listenCan(req.url ?? ""));
    return;
  }
  if (req.method !== "POST") throw new HttpError(405, `Use POST ${path}.`);
  if (path === "/kobo/action") {
    const parsed = parseAction(await readJson(req, MAX_ACTION_BYTES));
    if (!parsed.ok) throw new HttpError(400, `Bad action: ${parsed.error}.`);
    // A page answers whoever wrote it: on Claude's answer page the press goes to Claude, not to the agents.
    if (tablet.isAnswerPage(parsed.value.page)) answerPress(parsed.value, peer(req), tablet, asker);
    else tablet.action(parsed.value, peer(req));
  } else if (path === "/kobo/new-document") {
    const parsed = parseNewDocument(await readJson(req, MAX_EVENT_BYTES));
    if (!parsed.ok) throw new HttpError(400, `Bad new-document: ${parsed.error}.`);
    tablet.seen(peer(req));
    if (parsed.value.reset !== undefined) tablet.documentArchived(parsed.value, peer(req));
    else newDocument("tablet", parsed.value);
  } else if (path === "/kobo/page") {
    const parsed = parsePageReport(await readJson(req, MAX_PAGE_REPORT_BYTES));
    if (!parsed.ok) throw new HttpError(400, `Bad page report: ${parsed.error}.`);
    tablet.pageReport(parsed.value, peer(req));
  } else if (path === "/kobo/view") {
    const parsed = parseView(await readJson(req, MAX_PAGE_REPORT_BYTES));
    if (!parsed.ok) throw new HttpError(400, `Bad view: ${parsed.error}.`);
    tablet.viewReport(parsed.value, peer(req));
  } else if (path === "/kobo/op") {
    const parsed = parseOpReport(await readJson(req, MAX_OP_REPORT_BYTES));
    if (!parsed.ok) throw new HttpError(400, `Bad op report: ${parsed.error}.`);
    tablet.opReport(parsed.value, peer(req));
  } else {
    const parsed = parseGesture(await readJson(req, MAX_EVENT_BYTES));
    if (!parsed.ok) throw new HttpError(400, `Bad event: ${parsed.error}.`);
    tablet.gesture(parsed.value, peer(req));
  }
  sendText(res, 200, "ok\n");
}

/** The HTTP server with every route. `source` is undefined when /turn and /kobo/ask have no model. */
export function createApp(config: Config, source: ReplySource | undefined, tablet: Tablet, texts: McpTexts): Server {
  const asker = new Asker(tablet, source, log);
  const newDocument: NewDocument = (by, info = {}) => {
    if (by === "tablet" && info.doc !== undefined && info.doc === tablet.koboDoc) return undefined;
    asker.cancel("a new document started");
    const dropped = tablet.newDocument(by, info);
    source?.forget?.();
    log(`new document (from the ${by === "mcp" ? "agent" : "tablet"}): dropped ${dropped.pages} pages, ${dropped.asks} asks`);
    return dropped;
  };
  const hooks: McpHooks = { newDocument: () => newDocument("mcp") ?? { pages: 0, asks: 0 } };
  return createServer((req, res) => {
    const path = (req.url ?? "/").split("?")[0] ?? "/";
    let route: Promise<void>;
    if (path === "/turn" && req.method === "POST") route = handleTurn(req, res, config, source);
    else if (path === "/health" && req.method === "GET") route = Promise.resolve(sendText(res, 200, "ok\n"));
    else if (path === "/bridge" && req.method === "GET") route = Promise.resolve(sendJson(res, 200, bridgeInfo()));
    else if (path === "/kobo/ask" && req.method === "POST") route = handleAsk(req, res, asker);
    else if (
      path === "/kobo/listen" ||
      path === "/kobo/action" ||
      path === "/kobo/event" ||
      path === "/kobo/page" ||
      path === "/kobo/view" ||
      path === "/kobo/op" ||
      path === "/kobo/new-document"
    )
      route = handleKobo(path, req, res, tablet, asker, newDocument);
    else if (path === "/mcp") route = handleMcp(req, res, tablet, texts, hooks);
    else route = Promise.reject(new HttpError(path === "/turn" ? 405 : 404, "Use POST /turn."));
    route.catch((err: unknown) => {
      const status = err instanceof HttpError ? err.status : 500;
      const message = describe(err);
      if (path === "/turn") log(`turn error status=${status}: ${message}`);
      else if (path.startsWith("/kobo/") || path === "/mcp") log(`${path} error status=${status}: ${message}`);
      if (!res.headersSent) sendText(res, status, `${message}\n`);
      else res.destroy();
    });
  });
}
