// The tablet's side of the protocol (LAN routes). The KOReader plugin's
// paper app (hosts/koreader/paper_app.lua; the bridge session in
// hosts/koreader/remote.lua) speaks it through hosts/koreader/stream.lua.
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
//   POST /kobo/ask      the user wrote on a page and lifted the pen, or
//                       underlined their writing ("underline"; the tablet
//                       asks by itself, "auto"), or answered on an answer
//                       page (see parseAsk; ask.ts). With "replace": <answer
//                       page id>, the answer is an edit of that page instead
//                       (rethink in place). Reply: "page <id>"
//                       (Claude writes a new page), "edit <id>" (Claude
//                       writes an edit of page <id>), or "agent" (an agent
//                       that listens got it, as an "ask" action)
//   POST /kobo/new-document  the user started a new document on the tablet
//                       (see parseNewDocument); the bridge starts afresh.
//                       With "reset", the tablet only says it archived its
//                       document for the bridge's token. Fire-and-forget.
//   POST /kobo/view     the canvas as drawn, for a view op (see parseView)
//   POST /kobo/op       the outcome of an op that is about no card: a request
//                       the user answered, or the view a pan shows now (see
//                       parseOpReport)
//
// The canvas (phase P6). A tablet that runs the canvas app says what it takes
// in its listen URL: /kobo/listen?have=<id>&can=marks,move,view,place,clear,remove,pan
// (listenCan). Only such a tablet gets these; an older tablet, or the paper
// app, never sees them, so the protocol stays as it was for them:
//   - a page's head may carry X-OpenUI-Place (JSON: {"beside":"<card id>",
//     "side":"right"}, {"x":..,"y":..} or {"region":{x,y,w,h}}) and
//     X-OpenUI-Layout (JSON: {"width":560,"rotate":3}; width may also be
//     "full", marks.ts CardLayout): where the new card goes and its size; the
//     tablet cuts a width to its screen width less two margins; a tablet
//     that does not know them places the card as before. The bridge's
//     Claude asks for a width with an openui-layout block (ask.ts): its
//     answer page carries X-OpenUI-Layout the same way, and so does the edit
//     of a rethink (X-OpenUI-Edit: the answer card it replaces), which the
//     tablet resizes to that width;
//   - an op: X-OpenUI-Page is the op's own id (acknowledged by `have` like
//     an edit), X-OpenUI-Op its kind and X-OpenUI-Card the card it is about:
//       marks  the body is openui-marks (one JSON object per line, marks.ts),
//              streamed while the bridge's Claude writes it; the tablet draws
//              each line once it is whole, then reports POST /kobo/page with
//              change "marked", "op", "marks" (the card's marks now) and
//              "errors" (lines it could not draw)
//       move   the body is JSON {"dx","dy"}, {"x","y"} or {"beside","side"};
//              the tablet reports change "moved" with "op" and "card" (the
//              new box), or "opError" (the user is moving that card)
//       view   no card; the body is JSON {"region":{x,y,w,h}} or {"card":id}
//              or {}; the tablet answers POST /kobo/view
//       clear  no card; Claude asks to clear the canvas; the body is JSON
//              {"wait":60}. The tablet asks the user in the banner of its own
//              Clear; only the user's tap clears (archive, then POST
//              /kobo/new-document as always); it answers POST /kobo/op with
//              "choice": cleared, kept, timeout (no tap within wait s: the
//              banner goes) or failed (the archive failed), or "error"
//              (another question is up)
//       remove no card; Claude asks to delete its own answer cards; the body
//              is JSON {"cards":["ab-3"],"wait":60}. The tablet refuses the
//              user's writing and cards they wrote on, asks about the rest in
//              the banner of its delete mark, and answers POST /kobo/op with
//              "choice" (removed, kept, timeout, or refused when it asked
//              nothing), "removed" (the ids that went, their answers too) and
//              "refused" ([{"id","why"}])
//       pan    no card; an agent moves the user's view (pan_view); the body
//              is JSON {"card":id}, {"x","y"} (a canvas point to centre) or
//              {"dx","dy"} (canvas px), with "glide" (true: a few A2 pan
//              frames, false: one). The tablet answers POST /kobo/op with
//              "view" (the canvas rect the view shows now), or "error" (the
//              user's finger or pen is down, a card is carried, a question
//              is up); "view" with "error" when the user stopped the glide
//   - asks from the canvas also carry "somPng" (the card with small grey ids
//     beside each word of the writing, set-of-mark) and "inkmap" (those ids
//     and their boxes); page reports carry "card" (the card's box) and
//     "marks" when there are any.
//
// Bodies come from the tablet and are checked here; these functions never throw.

import { MAX_REMOVE_CARDS, REQUEST_CHOICES, type MarkReport, type RequestChoice, type RequestOutcome } from "./marks.ts";
import { BASE64, isRecord, notBase64 } from "./turns.ts";

/** Largest /kobo/action body: the action, its form state and the field ink PNGs (base64). */
export const MAX_ACTION_BYTES = 8 * 1024 * 1024;
/** Largest /kobo/op body (a refusal per card of a remove_cards, each with why). */
export const MAX_OP_REPORT_BYTES = 64 * 1024;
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
  /** On a canvas: the card's paint box, canvas units. */
  card?: Rect;
  /** On a canvas: Claude's marks on the card now. */
  marks?: MarkReport[];
  /** After an op (marks, move): its id, and why it failed, or the lines the tablet could not draw. */
  op?: string;
  opError?: string;
  errors?: string[];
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

/** A word of the user's writing on a card, as the set-of-mark image labels it (adapters/eink/inkmap.lua). */
export interface InkWord {
  id: string;
  line?: string;
  /** Card-local px. */
  box?: Rect;
}

/** A rectangle in px (canvas units, or card-local where the field says so). */
export interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** The body of POST /kobo/ask: a page report, and the action when the user answered on an answer page. */
export interface KoboAsk extends KoboPageReport {
  action?: AskAction;
  /** The handwriting of each field written by hand, as for an action (an agent that listens gets them). */
  fieldInk?: InkImage[];
  /** True when the tablet asked by itself: the user wrote on the page and lifted the pen (no button). */
  auto?: boolean;
  /**
   * True when the user asked by underlining their newest writing (the tablet's "Answer when I: underline" setting);
   * the ask is still "auto" (no button). Without it, an auto ask came after a pause of the pen.
   */
  underline?: boolean;
  /**
   * On a canvas: the id of Claude's earlier answer card to the underlined writing. The new answer replaces it in
   * place, as a whole edit of that page (ask.ts), rather than as a new card.
   */
  replace?: string;
  /** The room left for the answer below the user's writing (on a canvas: in the region beside it). */
  space?: AskSpace;
  /**
   * True when the page is a card on the tablet's canvas (the canvas app): a new page that answers it is placed as a
   * card beside the user's writing, so Claude is asked for a new page rather than an edit (tablet.ts canvasLines).
   */
  canvas?: boolean;
  /** The card with a small grey id beside each word of the user's writing (base64 PNG; set-of-mark, plan §15). */
  somPng?: string;
  /** The ids on somPng: each word of the writing, its line and its box. */
  inkmap?: InkWord[];
}

/** One card in a view of the canvas (POST /kobo/view). */
export interface ViewCard {
  id: string;
  /** Its place in the canvas's z-order (1 = bottom), as list_pages numbers pages. */
  number?: number;
  /** Its paint box, canvas units. */
  box: Rect;
  kind?: string;
  /** The card it answers (D15). */
  from?: string;
  words?: InkWord[];
  marks?: MarkReport[];
}

/** The body of POST /kobo/view: the canvas as drawn for a view op. */
export interface KoboView {
  op: string;
  /** The canvas rect shown, canvas units. */
  view?: Rect;
  png?: string;
  somPng?: string;
  /** Canvas px per image px (the image may be scaled down). */
  scale?: number;
  cards: ViewCard[];
  error?: string;
}

/** The body of POST /kobo/op: what came of an op that is about no card (clear, remove), or why it was not done. */
export interface KoboOpReport extends RequestOutcome {
  op: string;
  /** pan: the canvas rect the user's view shows now (its JSON field "view"). */
  shown?: Rect;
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

/** Why a body is refused when it is not a JSON object. */
const NOT_OBJECT = "the body must be a JSON object";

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
  if (!isRecord(body)) return { ok: false, error: NOT_OBJECT };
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
    if (png === undefined) return { ok: false, error: notBase64("pagePng") };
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
      return notBase64(`${key}[${i}].png`);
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
  if (!isRecord(body)) return { ok: false, error: NOT_OBJECT };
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
    if (data === undefined) return { ok: false, error: notBase64("png") };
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
  const card = rect(body["card"]);
  if (card !== undefined) report.card = card;
  const marks = markReports(body["marks"]);
  if (marks !== undefined) report.marks = marks;
  const op = pageId(body["op"]);
  if (op !== undefined) {
    report.op = op;
    const why = text(body["opError"]);
    if (why !== undefined && why !== "") report.opError = why;
    const errors = body["errors"];
    if (Array.isArray(errors)) {
      report.errors = errors.slice(0, MAX_MARK_REPORTS).flatMap((e) => {
        const t = text(e, 200);
        return t !== undefined && t !== "" ? [t] : [];
      });
    }
  }
  return { ok: true, value: report };
}

/** Most marks (or words) one report may list. */
export const MAX_MARK_REPORTS = 256;
/** Most cards one view may list. */
export const MAX_VIEW_CARDS = 200;

/** A rect of finite numbers within MAX_SPACE_PX * 100 (canvas units may be large), or undefined. */
function rect(value: unknown): Rect | undefined {
  if (!isRecord(value)) return undefined;
  const out: Record<string, number> = {};
  for (const k of ["x", "y", "w", "h"]) {
    const v = value[k];
    if (typeof v !== "number" || !Number.isFinite(v) || Math.abs(v) > 1e8) return undefined;
    out[k] = Math.round(v);
  }
  if (out["w"]! < 0 || out["h"]! < 0) return undefined;
  return out as unknown as Rect;
}

function markReports(value: unknown): MarkReport[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const out: MarkReport[] = [];
  for (const m of value.slice(0, MAX_MARK_REPORTS)) {
    if (!isRecord(m)) continue;
    const id = text(m["id"], 16);
    const kind = text(m["kind"], 20);
    if (id === undefined || kind === undefined) continue;
    const r: MarkReport = { id, kind };
    const target = text(m["target"], 400);
    if (target !== undefined) r.target = target;
    const box = rect(m["box"]);
    if (box !== undefined) r.box = box;
    const note = text(m["text"], 400);
    if (note !== undefined) r.text = note;
    out.push(r);
  }
  return out;
}

function inkWords(value: unknown): InkWord[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const out: InkWord[] = [];
  for (const w of value.slice(0, MAX_MARK_REPORTS)) {
    if (!isRecord(w)) continue;
    const id = text(w["id"], 16);
    if (id === undefined || !/^w\d+$/.test(id)) continue;
    const word: InkWord = { id };
    const line = text(w["line"], 16);
    if (line !== undefined && /^l\d+$/.test(line)) word.line = line;
    const box = rect(w["box"]);
    if (box !== undefined) word.box = box;
    out.push(word);
  }
  return out;
}

/**
 * The body of POST /kobo/view:
 *
 *   { "op": "<op id>", "view": {x,y,w,h}, "png": "<base64>", "somPng": "<base64>", "scale": 1,
 *     "cards": [ { "id", "number", "box", "kind", "from", "words": [...], "marks": [...] } ] }
 *
 * or { "op", "error": "<why>" }.
 */
export function parseView(body: unknown): Parsed<KoboView> {
  if (!isRecord(body)) return { ok: false, error: NOT_OBJECT };
  const op = pageId(body["op"]);
  if (op === undefined) return { ok: false, error: "op must be the id of the view op" };
  const out: KoboView = { op, cards: [] };
  const why = text(body["error"]);
  if (why !== undefined && why !== "") out.error = why;
  const view = rect(body["view"]);
  if (view !== undefined) out.view = view;
  for (const key of ["png", "somPng"] as const) {
    const v = body[key];
    if (v === undefined || v === null) continue;
    const png = pngData(v);
    if (png === undefined) return { ok: false, error: notBase64(key) };
    out[key] = png;
  }
  const scale = body["scale"];
  if (typeof scale === "number" && Number.isFinite(scale) && scale > 0 && scale < 100) out.scale = scale;
  const cards = body["cards"];
  if (Array.isArray(cards)) {
    for (const c of cards.slice(0, MAX_VIEW_CARDS)) {
      if (!isRecord(c)) continue;
      const id = pageId(c["id"]);
      const box = rect(c["box"]);
      if (id === undefined || box === undefined) continue;
      const card: ViewCard = { id, box };
      const number = count(c["number"], 100_000);
      if (number !== undefined) card.number = number;
      const kind = text(c["kind"], 20);
      if (kind !== undefined) card.kind = kind;
      const from = pageId(c["from"]);
      if (from !== undefined) card.from = from;
      const words = inkWords(c["words"]);
      if (words !== undefined && words.length > 0) card.words = words;
      const marks = markReports(c["marks"]);
      if (marks !== undefined && marks.length > 0) card.marks = marks;
      out.cards.push(card);
    }
  }
  return { ok: true, value: out };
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
 * out; values above the caps are cut to them. "underline": true when the user
 * underlined their writing to ask, and on a canvas "replace": "<page id>", the
 * answer card the new answer replaces (a bad id is left out).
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
  if (isRecord(body) && body["canvas"] === true) ask.canvas = true;
  if (isRecord(body) && body["underline"] === true) ask.underline = true;
  const replace = isRecord(body) ? pageId(body["replace"]) : undefined;
  if (replace !== undefined) ask.replace = replace;
  const space = askSpace(isRecord(body) ? body["space"] : undefined);
  if (space !== undefined) ask.space = space;
  if (isRecord(body) && body["somPng"] !== undefined && body["somPng"] !== null) {
    const som = pngData(body["somPng"]);
    if (som === undefined) return { ok: false, error: notBase64("somPng") };
    ask.somPng = som;
  }
  const words = inkWords(isRecord(body) ? body["inkmap"] : undefined);
  if (words !== undefined && words.length > 0) ask.inkmap = words;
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

/** The body of POST /kobo/op: { "op": "<op id>", "choice": "removed", "removed": ["ab-3"], "refused": [{ "id", "why" }], "view": {x,y,w,h}, "error": "..." }. */
export function parseOpReport(body: unknown): Parsed<KoboOpReport> {
  if (!isRecord(body)) return { ok: false, error: NOT_OBJECT };
  const op = pageId(body["op"]);
  if (op === undefined) return { ok: false, error: "op must be the id of the op" };
  const out: KoboOpReport = { op };
  const choice = body["choice"];
  if (typeof choice === "string" && (REQUEST_CHOICES as readonly string[]).includes(choice)) out.choice = choice as RequestChoice;
  const why = text(body["error"]);
  if (why !== undefined && why !== "") out.error = why;
  const shown = rect(body["view"]);
  if (shown !== undefined) out.shown = shown;
  const removed = body["removed"];
  if (Array.isArray(removed)) {
    out.removed = removed.map((id) => (typeof id === "string" ? pageId(id) : undefined)).filter((id): id is string => id !== undefined).slice(0, MAX_REMOVE_CARDS * 4);
  }
  const refused = body["refused"];
  if (Array.isArray(refused)) {
    out.refused = [];
    for (const r of refused.slice(0, MAX_REMOVE_CARDS)) {
      const id = isRecord(r) && typeof r["id"] === "string" ? pageId(r["id"]) : undefined;
      if (id !== undefined) out.refused.push({ id, why: text(isRecord(r) ? r["why"] : undefined, 200) ?? "refused" });
    }
  }
  return { ok: true, value: out };
}

/** The body of POST /kobo/new-document: { "archived": 12, "archives": 3, "doc": "1765...", "reset": "<token>" }, all optional. */
export function parseNewDocument(body: unknown): Parsed<NewDocumentReport> {
  if (!isRecord(body)) return { ok: false, error: NOT_OBJECT };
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
  if (!isRecord(body)) return { ok: false, error: NOT_OBJECT };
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

/** What the tablet's app takes beyond pages and edits, from a /kobo/listen URL: "can=marks,move,view,place,clear,remove,pan". */
export const CAN = ["marks", "move", "view", "place", "clear", "remove", "pan"] as const;
export type Can = (typeof CAN)[number];

export function listenCan(url: string): Set<Can> {
  const query = url.includes("?") ? url.slice(url.indexOf("?") + 1) : "";
  const raw = new URLSearchParams(query).get("can") ?? "";
  const out = new Set<Can>();
  for (const part of raw.split(",")) {
    const p = part.trim();
    if ((CAN as readonly string[]).includes(p)) out.add(p as Can);
  }
  return out;
}
