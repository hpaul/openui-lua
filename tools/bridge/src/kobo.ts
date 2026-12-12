// The tablet's side of the protocol (LAN routes). The Kobo demo's "remote"
// example (tools/koreader-emulator/demo/hand.lua) speaks it through
// hosts/koreader/stream.lua.
//
//   GET  /kobo/listen?have=<page id>
//        Long poll. When the bridge has a page other than `have`, the reply is
//        200 with header X-OpenUI-Page: <id> and the page's OpenUI Lang text,
//        paced out in small HTTP chunks (BRIDGE_PAGE_CPS characters a second).
//        Otherwise the bridge answers 200, X-OpenUI-Page: none at once (so the
//        tablet knows it is connected) and holds the empty chunked body open
//        for up to 25 s (TABLET_DEFAULTS.holdMs), or until a page comes. The
//        tablet asks again at once, with `have` set to the last page it drew
//        whole; that next request is the bridge's receipt for the page.
//        A page's head also has X-OpenUI-Kind: "answer" for Claude's answer
//        to the user (an Ask, or a press on an answer page; ask.ts), "agent"
//        for an agent's page (show, ask).
//        An edit (edit_page, or Claude's answer as an edit) comes the same
//        way, in order with the pages: X-OpenUI-Page is the edit's own id
//        (so `have` acknowledges it like a page), X-OpenUI-Edit the page it
//        changes, X-OpenUI-Kind who wrote it, and the body the OpenUI
//        edit-mode patch (spec 7). An edit from the bridge's Claude streams
//        while Claude writes it (unpaced, like a live answer page; on a
//        reconnect, the text so far again, then the rest); other edits are
//        paced like pages. The tablet draws each part as soon as its
//        statement is complete, merges the patch with the core's
//        openui.merge once whole, redraws the page in place, and reports
//        the merged text (POST /kobo/page with "edit" and "text").
//        Every head carries
//        X-OpenUI-Reset: <token> once an agent started a new document
//        (new_document); the tablet archives its document when the token is
//        new to it.
//   POST /kobo/action   an OpenUI action (see parseAction), JSON, with a PNG
//                       of the whole page as drawn. On an agent's page it is
//                       the agent's (wait_for_action); on an answer page the
//                       bridge makes it the next turn of Claude's
//                       conversation instead (a page answers whoever wrote it)
//   POST /kobo/event    a recognized pen gesture (see parseGesture), JSON
//   POST /kobo/page     a change the user made on a page of the tablet's
//                       document (see parsePageReport): a blank page added,
//                       ink kept or rubbed out, components removed; JSON
//                       with a PNG of the page. Also the page's new program
//                       after the tablet moved an answer's overflow to a
//                       continuation page ("text"), and that new page
//                       ("continues"). Fire-and-forget.
//   POST /kobo/ask      the user wrote on a page and lifted the pen (the
//                       tablet asks by itself, "auto"), or answered on an
//                       answer page (see parseAsk; ask.ts). Reply: "page <id>"
//                       (Claude writes a new page), "edit <id>" (Claude
//                       writes an edit of page <id>), or "agent" (an agent
//                       that listens got it, as an "ask" action)
//   POST /kobo/new-document  the user started a new document on the tablet
//                       (see parseNewDocument); the bridge starts afresh.
//                       With "reset", the tablet only says it archived its
//                       document for the bridge's token. Fire-and-forget.
//
// Bodies come from the tablet and are checked here; these functions never throw.

/** Largest /kobo/action body: the action, its form state and the field ink PNGs (base64). */
export const MAX_ACTION_BYTES = 8 * 1024 * 1024;
/** Largest /kobo/event body. */
export const MAX_EVENT_BYTES = 4096;
/** Most handwriting images one action may carry. */
export const MAX_INK_IMAGES = 16;
/** Longest text field (type, message, names) kept from the tablet. */
export const MAX_TEXT = 2000;
/** Longest page id the tablet may send back. */
export const MAX_PAGE_ID = 64;
/** Largest /kobo/page body: the report and its page PNG (base64). */
export const MAX_PAGE_REPORT_BYTES = 8 * 1024 * 1024;
/** Longest whole-page PNG, in base64 characters (the tablet sends about 100 to 300 thousand). */
export const MAX_PAGE_PNG_CHARS = 6 * 1024 * 1024;
/** Most removed components one report may list. */
export const MAX_REMOVED = 256;
/** Longest merged page text the tablet reports after an edit (it keeps at most 100,000 bytes). */
export const MAX_EDITED_TEXT = 200_000;
/** Most lines of room an ask may report below the user's writing; more is cut to this. */
export const MAX_SPACE_LINES = 200;
/** Most pixels of room (height or width) an ask may report; more is cut to this. */
export const MAX_SPACE_PX = 100_000;

const BASE64 = /^[A-Za-z0-9+/]+={0,2}$/;

export interface InkImage {
  /** The field's node id on the tablet. */
  id?: number;
  /** The field's name (its `name` prop), when it has one. */
  name?: string;
  /** Base64 PNG, no data: prefix. */
  png: string;
}

export interface KoboAction {
  page: string;
  type: string;
  humanFriendlyMessage: string;
  params: unknown;
  formName?: string;
  formState: unknown;
  ink: InkImage[];
  /** The whole page as drawn when the user answered (base64 PNG). */
  pagePng?: string;
}

/** A component the user struck out on the tablet: its statement name and type, and its path in the tree. */
export interface RemovedPart {
  path?: string;
  name?: string;
  type?: string;
}

export interface KoboPageReport {
  page: string;
  /** "claude" for a page from the agent, "blank" for a page the user added. */
  kind: "claude" | "blank";
  /** What changed, comma-separated: blank, keep, scrub, erase, remove, ink, clear, choose, ... */
  change: string;
  /** The page's place in the tablet's document, and how many pages it has. */
  number?: number;
  count?: number;
  /** Whether the user's ink (free or in fields) is on the page. */
  ink: boolean;
  removed: RemovedPart[];
  formState?: unknown;
  /** The page as drawn (base64 PNG). */
  png?: string;
  /**
   * After an edit: the edit's id, and the merged page text, or why it was not applied. Without an edit, `text` is
   * the page's new program after the tablet moved an answer's overflow to a continuation page (change "split").
   */
  edit?: string;
  text?: string;
  editError?: string;
  /** For a continuation page the tablet created (change "continued"): the page it continues; `text` is its program. */
  continues?: string;
}

/** A press or follow-up on an answer page, sent with POST /kobo/ask. */
export interface AskAction {
  type: string;
  humanFriendlyMessage: string;
  params: unknown;
  formName?: string;
}

/** The room left below the user's lowest ink on the asked page, where the answer goes, at that page's type size. */
export interface AskSpace {
  /** About this many short lines of prose fit. */
  lines: number;
  /** The room's height in pixels. */
  px: number;
  /** The room's width in pixels, when the tablet says. */
  width?: number;
}

/** The body of POST /kobo/ask: a page report, and the action when the user answered on an answer page. */
export interface KoboAsk extends KoboPageReport {
  action?: AskAction;
  /** The handwriting of each field written by hand, as for an action (an agent that listens gets them). */
  fieldInk?: InkImage[];
  /** True when the tablet asked by itself: the user wrote on the page and lifted the pen (no button). */
  auto?: boolean;
  /** The room left for the answer below the user's writing. */
  space?: AskSpace;
}

/** The body of POST /kobo/new-document. */
export interface NewDocumentReport {
  /** Pages the tablet archived, and how many archives it keeps now. */
  archived?: number;
  archives?: number;
  /** The tablet's new document (its epoch), so a retried POST does not start afresh twice. */
  doc?: string;
  /** The bridge's token the tablet acted on: the tablet only reports its archive. */
  reset?: string;
}

export interface KoboGesture {
  page?: string;
  gesture: string;
  action: string;
  target?: string;
}

export type Parsed<T> = { ok: true; value: T } | { ok: false; error: string };

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function text(value: unknown, max = MAX_TEXT): string | undefined {
  if (typeof value === "string") return value.length > max ? value.slice(0, max) : value;
  if (typeof value === "number" && Number.isFinite(value)) return String(value);
  return undefined;
}

/** A page id as the tablet sends it back: a short string (a number is accepted too). */
export function pageId(value: unknown): string | undefined {
  const id = text(value, MAX_PAGE_ID + 1);
  return id !== undefined && id !== "" && id.length <= MAX_PAGE_ID ? id : undefined;
}

/**
 * The body of POST /kobo/action:
 *
 *   { "page": "<id>", "type": "continue_conversation", "humanFriendlyMessage": "Send",
 *     "params": {...}, "formName": "contact", "formState": {...},
 *     "ink": [ { "id": 12, "name": "notes", "png": "<base64 PNG>" } ] }
 */
export function parseAction(body: unknown): Parsed<KoboAction> {
  if (!isRecord(body)) return { ok: false, error: "the body must be a JSON object" };
  const page = pageId(body["page"]);
  if (page === undefined) return { ok: false, error: "page must be the id of the page the action came from" };
  const type = text(body["type"]);
  if (type === undefined || type === "") return { ok: false, error: "type must be a non-empty string" };
  const action: KoboAction = {
    page,
    type,
    humanFriendlyMessage: text(body["humanFriendlyMessage"]) ?? "",
    params: body["params"] ?? {},
    formState: body["formState"] ?? {},
    ink: [],
  };
  const formName = text(body["formName"]);
  if (formName !== undefined && formName !== "") action.formName = formName;
  const pagePng = body["pagePng"];
  if (pagePng !== undefined && pagePng !== null) {
    const png = pngData(pagePng);
    if (png === undefined) return { ok: false, error: "pagePng must be base64 PNG data without a data: prefix" };
    action.pagePng = png;
  }
  const ink = inkImages(body["ink"], "ink");
  if (typeof ink === "string") return { ok: false, error: ink };
  action.ink = ink;
  return { ok: true, value: action };
}

/** The handwriting images of a body (`key` names it in the message), or a message. */
function inkImages(ink: unknown, key: string): InkImage[] | string {
  const out: InkImage[] = [];
  if (ink === undefined || ink === null) return out;
  if (!Array.isArray(ink)) return `${key} must be an array`;
  if (ink.length > MAX_INK_IMAGES) return `more than ${MAX_INK_IMAGES} ink images`;
  for (const [i, item] of ink.entries()) {
    if (!isRecord(item) || typeof item["png"] !== "string" || !BASE64.test(item["png"])) {
      return `${key}[${i}].png must be base64 PNG data without a data: prefix`;
    }
    const image: InkImage = { png: item["png"] };
    const id = item["id"];
    if (typeof id === "number" && Number.isFinite(id)) image.id = id;
    const name = text(item["name"], 200);
    if (name !== undefined && name !== "") image.name = name;
    out.push(image);
  }
  return out;
}

/** Base64 PNG data within MAX_PAGE_PNG_CHARS, or undefined. */
function pngData(value: unknown): string | undefined {
  if (typeof value !== "string" || value.length === 0 || value.length > MAX_PAGE_PNG_CHARS) return undefined;
  return BASE64.test(value) ? value : undefined;
}

function count(value: unknown, max: number): number | undefined {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= max ? value : undefined;
}

/**
 * The body of POST /kobo/page:
 *
 *   { "page": "<id>", "kind": "blank", "change": "keep,remove", "number": 3, "count": 3,
 *     "ink": true, "removed": [ { "path": "2", "name": "chart", "type": "BarChart" } ],
 *     "formState": {...}, "png": "<base64 PNG>" }
 *
 * After an edit, also "edit": "<edit id>" and "text": "<the merged page>", or
 * "editError": "<why the tablet did not apply it>". Without "edit", "text" is
 * the page's new program after the tablet moved an answer's overflow to a
 * continuation page (change "split"); with "continues": "<page id>" the report
 * is about that continuation page, new right after page <id> (change
 * "continued"), and "text" is its program.
 */
export function parsePageReport(body: unknown): Parsed<KoboPageReport> {
  if (!isRecord(body)) return { ok: false, error: "the body must be a JSON object" };
  const page = pageId(body["page"]);
  if (page === undefined) return { ok: false, error: "page must be the id of the page" };
  const kind = body["kind"] === "blank" ? "blank" : "claude";
  const report: KoboPageReport = {
    page,
    kind,
    change: text(body["change"], 200) ?? "",
    ink: body["ink"] === true,
    removed: [],
  };
  const number = count(body["number"], 100_000);
  if (number !== undefined) report.number = number;
  const total = count(body["count"], 100_000);
  if (total !== undefined) report.count = total;
  const removed = body["removed"];
  if (removed !== undefined && removed !== null) {
    if (!Array.isArray(removed)) return { ok: false, error: "removed must be an array" };
    if (removed.length > MAX_REMOVED) return { ok: false, error: `more than ${MAX_REMOVED} removed components` };
    for (const r of removed) {
      if (!isRecord(r)) continue;
      const part: RemovedPart = {};
      const path = text(r["path"], 200);
      const name = text(r["name"], 200);
      const type = text(r["type"], 200);
      if (path !== undefined) part.path = path;
      if (name !== undefined && name !== "") part.name = name;
      if (type !== undefined && type !== "") part.type = type;
      report.removed.push(part);
    }
  }
  if (body["formState"] !== undefined && body["formState"] !== null) report.formState = body["formState"];
  const png = body["png"];
  if (png !== undefined && png !== null) {
    const data = pngData(png);
    if (data === undefined) return { ok: false, error: "png must be base64 PNG data without a data: prefix" };
    report.png = data;
  }
  const program = body["text"];
  if (typeof program === "string") {
    if (program.length > MAX_EDITED_TEXT) return { ok: false, error: `text is longer than ${MAX_EDITED_TEXT} characters` };
    report.text = program;
  }
  const edit = pageId(body["edit"]);
  if (edit !== undefined) {
    report.edit = edit;
    const why = text(body["editError"]);
    if (why !== undefined && why !== "") report.editError = why;
  }
  const continues = pageId(body["continues"]);
  if (continues !== undefined && continues !== page) report.continues = continues;
  return { ok: true, value: report };
}

/**
 * The body of POST /kobo/ask: a page report (parsePageReport), with
 *
 *   "action": { "type": "continue_conversation", "humanFriendlyMessage": "Send", "params": {...}, "formName": "f" }
 *
 * when the user pressed a button or a follow-up on an answer page, and
 * "fieldInk": [ { "id", "name", "png" } ] (as an action's "ink").
 *
 * "auto": true when the tablet asked by itself (the user wrote and lifted the
 * pen), and "space": { "lines": 7, "px": 240, "width": 560 } for the room left
 * below the user's lowest ink, at that page's type size. A bad "space" is left
 * out; values above the caps are cut to them.
 */
export function parseAsk(body: unknown): Parsed<KoboAsk> {
  const parsed = parsePageReport(body);
  if (!parsed.ok) return parsed;
  const ask: KoboAsk = parsed.value;
  const a = isRecord(body) ? body["action"] : undefined;
  if (a !== undefined && a !== null) {
    if (!isRecord(a)) return { ok: false, error: "action must be an object" };
    const type = text(a["type"]);
    if (type === undefined || type === "") return { ok: false, error: "action.type must be a non-empty string" };
    ask.action = { type, humanFriendlyMessage: text(a["humanFriendlyMessage"]) ?? "", params: a["params"] ?? {} };
    const formName = text(a["formName"]);
    if (formName !== undefined && formName !== "") ask.action.formName = formName;
  }
  const ink = inkImages(isRecord(body) ? body["fieldInk"] : undefined, "fieldInk");
  if (typeof ink === "string") return { ok: false, error: ink };
  if (ink.length > 0) ask.fieldInk = ink;
  if (isRecord(body) && body["auto"] === true) ask.auto = true;
  const space = askSpace(isRecord(body) ? body["space"] : undefined);
  if (space !== undefined) ask.space = space;
  return { ok: true, value: ask };
}

/** A whole number of at least 0, cut to `max`; undefined for anything else. */
function room(value: unknown, max: number): number | undefined {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) return undefined;
  return Math.min(Math.floor(value), max);
}

/** The "space" of an ask: lines and px are required, width is optional; undefined when it is bad. */
function askSpace(value: unknown): AskSpace | undefined {
  if (!isRecord(value)) return undefined;
  const lines = room(value["lines"], MAX_SPACE_LINES);
  const px = room(value["px"], MAX_SPACE_PX);
  if (lines === undefined || px === undefined) return undefined;
  const space: AskSpace = { lines, px };
  const width = room(value["width"], MAX_SPACE_PX);
  if (width !== undefined) space.width = width;
  return space;
}

/** The body of POST /kobo/new-document: { "archived": 12, "archives": 3, "doc": "1765...", "reset": "<token>" }, all optional. */
export function parseNewDocument(body: unknown): Parsed<NewDocumentReport> {
  if (!isRecord(body)) return { ok: false, error: "the body must be a JSON object" };
  const out: NewDocumentReport = {};
  const archived = count(body["archived"], 100_000);
  if (archived !== undefined) out.archived = archived;
  const archives = count(body["archives"], 1_000_000);
  if (archives !== undefined) out.archives = archives;
  const doc = pageId(body["doc"]);
  if (doc !== undefined) out.doc = doc;
  const reset = pageId(body["reset"]);
  if (reset !== undefined) out.reset = reset;
  return { ok: true, value: out };
}

/** The body of POST /kobo/event: { "page": "<id>", "gesture": "tap", "action": "press", "target": "12" }. */
export function parseGesture(body: unknown): Parsed<KoboGesture> {
  if (!isRecord(body)) return { ok: false, error: "the body must be a JSON object" };
  const gesture = text(body["gesture"], 64);
  const action = text(body["action"], 64);
  if (gesture === undefined || gesture === "") return { ok: false, error: "gesture must be a non-empty string" };
  const out: KoboGesture = { gesture, action: action === undefined || action === "" ? "nothing" : action };
  const page = pageId(body["page"]);
  if (page !== undefined) out.page = page;
  const target = text(body["target"], 64);
  if (target !== undefined && target !== "") out.target = target;
  return { ok: true, value: out };
}

/** Reads `have` from a /kobo/listen URL. */
export function listenHave(url: string): string | undefined {
  const query = url.includes("?") ? url.slice(url.indexOf("?") + 1) : "";
  return pageId(new URLSearchParams(query).get("have") ?? undefined);
}
