// The tablet as the MCP tools see it: the page on show, the Kobo's open
// listen requests, the actions that came back, and whether a tablet is
// connected. One instance per bridge process. The HTTP routes are in
// kobo.ts (protocol) and app.ts (wiring).
//
// The tablet keeps a document: every page the agent shows is added at the
// end, the user adds blank pages, draws, rubs out and removes components on
// any page. The bridge keeps what it knows of that document in `pages`
// (the page history): each page's text, and the latest form state, removed
// components and image the tablet sent (with an answer, or as a page
// report). `page` is still the latest page from the agent, the one actions
// and wait_for_action are about.
//
// When the user writes on any page and lifts the pen, the tablet asks by
// itself (POST /kobo/ask, ask.ts; there is no Ask button): the page's image
// goes to Claude, and Claude's answer streams to the tablet while Claude
// writes it, as an edit of that page (a live edit, openEdit) or as a new page
// (a live page, openPage). `asks` keeps that conversation: the image of each
// asked page and the answer.
//
// A page answers whoever wrote it: a press or follow-up on one of Claude's
// answer pages is the next turn of that conversation (ask.ts), not an action
// for the agents (the tablet sends it with POST /kobo/ask; one that comes as
// POST /kobo/action is turned into it, app.ts). Answer pages go out with
// X-OpenUI-Kind: answer, so the tablet knows.
//
// Pages and edits go to the tablet in order, through one delivery queue
// (`queue`): each GET /kobo/listen gets the oldest delivery the tablet has
// not confirmed yet, and the tablet's `have` (the last delivery it got whole)
// confirms it and everything before it. So pages shown while the tablet was
// offline all come on its next connect, in order, and an edit always comes
// after the page it changes. An edit (edit_page, or the bridge's Claude
// answering with an edit) is an OpenUI edit-mode patch (spec 7); the tablet
// merges it with the Lua core, redraws the page in place and reports the
// merged text back (POST /kobo/page with "edit" and "text"), which then
// becomes the page's text here. Until then the page's text is the text before
// the edit, and the patch waits in `pending`. When an answer does not fit
// under the user's writing, the tablet moves the rest to a continuation page
// it creates right after (a page report with "continues"), and reports the
// first page's new program ("text" without "edit").
//
// An agent "listens" while one of its ask or wait_for_action calls is under
// way, or one ended less than agentGraceMs ago (an agent that loops between
// calls). Who answers the user's ask, or a press on an answer page (routeAsk,
// in this order):
//   1. a listening agent, as an action of type "ask" (toAgent); one that
//      finds no call under way waits up to agentPickupMs for the next one;
//   2. else the Claude Code channel session that was active last (channel.ts):
//      the same action, pushed as a channel event while the session may sit
//      idle at its prompt; the agent's edit_page on that page answers it;
//   3. else it is queued: the next channel session that opens, or the next
//      wait_for_action, gets it, and the tablet hears "queued" (it says it
//      waits for a Claude session).
// An edit_page that answers an ask given to a channel session or an agent
// (answering) goes out as an answer (X-OpenUI-Kind: answer): a blank page
// it writes on becomes an answer page, so presses on it go out as asks and
// come back here through routeAsk, like an underline. Any other edit_page
// is an agent's edit, and presses on agent pages stay actions.
// The bridge's own Claude (ask.ts) no longer answers asks. A press on an
// agent's own page that no call waits for goes to the channel session too
// (else it stays unread for the next wait_for_action, as before).
//
// newDocument() starts afresh (the user's hold on ✕ on the tablet, or
// new_document from an agent): the history, the asks and the page on show
// are dropped. From an agent it also sets `resetToken`, which every listen
// answer carries (X-OpenUI-Reset), so the tablet archives its document now or
// on its next connect.

import type { ServerResponse } from "node:http";
import { Channels } from "./channel.ts";
import type { EventLog } from "./events.ts";
import type {
  AskAction,
  AskSpace,
  Can,
  InkWord,
  KoboAction,
  KoboAsk,
  KoboGesture,
  KoboOpReport,
  KoboPageReport,
  KoboView,
  NewDocumentReport,
  Rect,
  RemovedPart,
} from "./kobo.ts";
import {
  CARD_FIT_MAX_W,
  CARD_FULL,
  LAYOUT_FENCE,
  MARK_KINDS,
  NOTE_MAX_CHARS,
  REQUEST_WAIT_S,
  requestBody,
  requestOutcome,
  type CanvasRequest,
  type CardLayout,
  type CardPlace,
  type MarkReport,
  type RequestOutcome,
  WIDE_CONTENT,
} from "./marks.ts";
import { splitChars } from "./reply.ts";
import { isRecord, type Turn } from "./turns.ts";

export interface TabletOptions {
  log: EventLog;
  /** Characters per second at which a page is paced out. */
  cps: number;
  /** Characters per HTTP chunk. */
  chunk: number;
  /** How long an idle /kobo/listen is held before an empty answer. */
  holdMs: number;
  /** How long show() waits for a tablet to start receiving the page. */
  connectWaitMs: number;
  /** How long show() waits for the receipt beyond the page's own streaming time. */
  ackSlackMs: number;
  /** A tablet with no open listen request this long is disconnected. */
  disconnectGraceMs: number;
  /** An agent whose last ask or wait_for_action ended this long ago still listens (default TABLET_DEFAULTS). */
  agentGraceMs?: number;
  /** How long an ask waits for a listening agent's next call before the bridge's Claude answers it. */
  agentPickupMs?: number;
}

/** Defaults for the bridge; tests pass shorter times. */
export const TABLET_DEFAULTS = {
  /** Below common idle timeouts of Wi-Fi routers and proxies, so a held request is not cut. */
  holdMs: 25_000,
  connectWaitMs: 10_000,
  ackSlackMs: 15_000,
  disconnectGraceMs: 10_000,
  /** An agent looping between wait_for_action calls takes a few seconds per turn. */
  agentGraceMs: 20_000,
  agentPickupMs: 20_000,
} as const;

export interface Page {
  id: string;
  text: string;
  shownAt: Date;
  by: string;
  /** True while the text still grows (Claude writes it); listeners get each piece as it comes. */
  live?: boolean;
  /** For Claude's answer to the user: the page the user asked or answered on. */
  answers?: string;
  /** On a canvas: where the new card goes, and its size hints (X-OpenUI-Place, X-OpenUI-Layout). */
  place?: CardPlace;
  layout?: CardLayout;
}

/** What an answer page answers: the page, and the press when the user answered on an answer page. */
export interface AnswerOf {
  answers: string;
  press?: string;
}

/** A page that streams while it is written (openPage). */
export interface LivePage {
  page: Page;
  /** Adds text at the end; nothing once the page ended or was replaced. */
  append(text: string): void;
  /** The page is whole: listeners get the rest and the end. */
  end(): void;
}

/** An edit that streams while it is written (openEdit). */
export interface LiveEdit {
  edit: PageEdit;
  /** Adds text at the end; nothing once the edit ended. */
  append(text: string): void;
  /** The edit is whole (or cut): listeners get the rest and the end. */
  end(): void;
}

/** What a listener streams: a page or an edit, with its text so far, and whether it still grows. */
interface Streamed {
  id: string;
  text: string;
  live?: boolean;
}

/** An edit-mode patch for a page of the document (spec 7), on its way to the tablet. */
export interface PageEdit {
  /** Its own id: X-OpenUI-Page of its listen answer, and the tablet's `have` once it has it. */
  id: string;
  /** The page it changes. */
  page: string;
  /** The patch, as written (a fenced patch is merged by its fence only). */
  text: string;
  by: string;
  at: Date;
  /** Written by the bridge's Claude (X-OpenUI-Kind: answer), else by an agent. */
  answer: boolean;
  /** True while the patch still grows (Claude writes it); listeners get each piece as it comes. */
  live?: boolean;
  /** On a canvas: the card's new size hints (X-OpenUI-Layout), for a rethink that asked for a wide card. */
  layout?: CardLayout;
}

/** What the tablet answered about an edit. */
export interface EditOutcome {
  /** The merged page, once the tablet applied the edit. */
  text?: string;
  /** Why the tablet did not apply it. */
  error?: string;
}

export type EditResult =
  | { ok: true; edit: PageEdit; outcome?: EditOutcome }
  | { ok: false; edit: PageEdit; reason: "no-tablet" | "no-receipt" | "cancelled"; message: string };

/**
 * What a canvas op does: draw or remove marks on a card, move a card, send a view of the canvas, ask the user to
 * clear the canvas or to delete some of Claude's answer cards (requests: the user confirms on the tablet), or move
 * the user's view (pan).
 */
export type OpKind = "marks" | "move" | "view" | "clear" | "remove" | "pan";

/** An op on the tablet's canvas (phase P6), on its way to the tablet (kobo.ts, "The canvas"). */
export interface CardOp {
  /** Its own id: X-OpenUI-Page of its listen answer, and the tablet's `have` once it has it. */
  id: string;
  op: OpKind;
  /** The card it is about (none for a view). */
  card?: string;
  /** The body: openui-marks lines, or JSON. */
  text: string;
  by: string;
  at: Date;
  /** Written by the bridge's Claude (X-OpenUI-Kind: answer), else by an agent. */
  answer: boolean;
  /** True while the body still grows (Claude writes marks). */
  live?: boolean;
}

/** What the tablet answered about an op (clear, remove: the user's choice, RequestOutcome). */
export interface OpOutcome extends RequestOutcome {
  error?: string;
  /** marks: the card's marks now, and the lines it could not draw. */
  marks?: MarkReport[];
  errors?: string[];
  /** move, marks: the card's box now. */
  card?: Rect;
  /** view: the canvas as drawn. */
  view?: KoboView;
  /** pan: the canvas rect the user's view shows now. */
  shown?: Rect;
}

export type OpResult =
  | { ok: true; op: CardOp; outcome?: OpOutcome }
  | { ok: false; op: CardOp; reason: "no-tablet" | "no-receipt" | "cancelled" | "not-canvas"; message: string };

/** An op whose body comes while it streams (openOp). */
export interface LiveOp {
  op: CardOp;
  append(text: string): void;
  end(): void;
}

/** The tablet capability each op needs (kobo.ts listenCan). */
const OP_NEEDS: Record<OpKind, Can> = { marks: "marks", move: "move", view: "view", clear: "clear", remove: "remove", pan: "pan" };

/** The ops every canvas plugin of phase P6 takes; a later op needs a newer plugin. */
const P6_OPS: ReadonlySet<OpKind> = new Set<OpKind>(["marks", "move", "view"]);

/** Most outcomes of the bridge's Claude's requests kept for its next ask. */
export const MAX_REQUEST_NOTES = 8;
/** Most of its answer cards the bridge's Claude is told about (the newest), for remove_cards. */
export const MAX_LISTED_ANSWERS = 12;

/** The ops the user confirms on the tablet before anything happens. */
function isRequest(op: OpKind): op is "clear" | "remove" {
  return op === "clear" || op === "remove";
}

/** One delivery to the tablet: a page, an edit of one, or a canvas op. */
type Delivery =
  | { kind: "page"; id: string; page: Page }
  | { kind: "edit"; id: string; edit: PageEdit }
  | { kind: "op"; id: string; op: CardOp };

/** One ask (the user wrote and lifted the pen, or pressed on an answer page): the page as asked, and Claude's answer. */
export interface AskRecord {
  /** The asked page. */
  page: string;
  /** The page as drawn when the user asked (base64 PNG); a press may come without one. */
  png?: string;
  /** For a press or follow-up on an answer page: the action. */
  action?: AskAction;
  /** The text that goes with the image (where it comes from, the form state). */
  note: string;
  at: Date;
  /** The answer page, once Claude writes (for an edit: the asked page), and its text once whole. */
  answer?: string;
  /** When Claude answered with an edit of the asked page: the edit's id. */
  edit?: string;
  answerText?: string;
  /** True once the answer is whole; only those asks count as conversation. */
  done: boolean;
}

/** Most asks remembered (two turns each: within MAX_TURNS of turns.ts). */
export const MAX_ASKS = 100;

/** Most pages the bridge remembers; past this the oldest is dropped. */
export const MAX_HISTORY = 200;

/** One page of the tablet's document, as the bridge knows it. */
export interface PageRecord {
  id: string;
  /** "claude": a page the agent showed; "blank": a page the user added on the tablet. */
  kind: "claude" | "blank";
  /** The OpenUI text ("" for a blank page, or for a page shown before this bridge started). */
  text: string;
  /** Whether the bridge has the page's text (it showed the page itself). */
  textKnown: boolean;
  createdAt: Date;
  by: string;
  formState?: unknown;
  removed: RemovedPart[];
  hasInk: boolean;
  /** The latest image of the page as drawn (base64 PNG), and when it came. */
  png?: string;
  pngAt?: Date;
  /** The latest change the tablet reported, and when. */
  change?: string;
  changedAt?: Date;
  /** The page's place in the tablet's document when it last reported. */
  koboNumber?: number;
  koboCount?: number;
  /** When the agent last got this page's image (read_page or an answer). */
  readAt?: Date;
  /** When the user last asked from this page. */
  askedAt?: Date;
  /** For Claude's answer to an ask: the id of the asked page. */
  answers?: string;
  /** For a continuation page the tablet created: the page it continues (the rest of that page's answer is here). */
  continues?: string;
  /** For Claude's answer to a press on an answer page: the press's message. */
  press?: string;
  /** Edits on their way to the tablet, oldest first; `text` is from before them. */
  pending?: PageEdit[];
  /** Edits the tablet applied, the last one's time, and why the last one failed, if it did. */
  edits?: number;
  editedAt?: Date;
  editError?: string;
  /** On a canvas: the card's paint box (canvas units), Claude's marks on it, and the ink map of its last ask. */
  box?: Rect;
  marks?: MarkReport[];
  inkmap?: InkWord[];
  /** The card with set-of-mark ids, from its last ask (base64 PNG). */
  somPng?: string;
}

export type ShowResult =
  | { ok: true; page: Page; streamMs: number }
  | { ok: false; page: Page; reason: "no-tablet" | "no-receipt" | "replaced" | "cancelled"; message: string };

export interface ReceivedAction extends KoboAction {
  receivedAt: Date;
  /** For type "ask" (the user's ask, or a press on an answer page, given to a listening agent). */
  ask?: {
    kind: "claude" | "blank";
    number?: number;
    count?: number;
    press?: AskAction;
    auto?: boolean;
    /** The user underlined their writing to ask (KoboAsk.underline). */
    underline?: boolean;
    /** The answer page the new answer replaces, when the bridge knows it (KoboAsk.replace, Tablet.replaceOf). */
    replace?: string;
    space?: AskSpace;
    canvas?: boolean;
    inkmap?: InkWord[];
    somPng?: string;
  };
}

export type WaitResult =
  | { kind: "action"; action: ReceivedAction }
  | { kind: "timeout" }
  | { kind: "replaced"; by: Page }
  | { kind: "cancelled" }
  | { kind: "no-page" }
  | { kind: "new-document" };

interface Listener {
  res: ServerResponse;
  from: string;
  timer?: NodeJS.Timeout;
  /** The page this request is streaming, once it streams. */
  page?: string;
}

interface Waiter {
  page: string | undefined;
  resolve: (result: WaitResult) => void;
}

/** A promise with its resolve function outside. */
function deferred<T>(): { promise: Promise<T>; resolve: (v: T) => void } {
  let resolve!: (v: T) => void;
  const promise = new Promise<T>((r) => (resolve = r));
  return { promise, resolve };
}

/** Resolves with `value` after `ms`, or early with "cancelled" when `signal` aborts. */
function timeout<T>(ms: number, value: T, signal?: AbortSignal): { promise: Promise<T | "cancelled">; clear: () => void } {
  let timer: NodeJS.Timeout | undefined;
  let onAbort: (() => void) | undefined;
  const promise = new Promise<T | "cancelled">((resolve) => {
    timer = setTimeout(() => resolve(value), ms);
    if (signal) {
      onAbort = () => resolve("cancelled");
      if (signal.aborted) onAbort();
      else signal.addEventListener("abort", onAbort, { once: true });
    }
  });
  return {
    promise,
    clear: () => {
      clearTimeout(timer);
      if (signal && onAbort) signal.removeEventListener("abort", onAbort);
    },
  };
}

export class Tablet {
  readonly opts: TabletOptions;
  page: Page | undefined;
  connected = false;
  lastSeen: Date | undefined;
  from: string | undefined;
  formState: unknown;
  /** The document as the bridge knows it, oldest first (see PageRecord). */
  readonly pages: PageRecord[] = [];
  /** The ask conversation, oldest first (see AskRecord). */
  readonly asks: AskRecord[] = [];
  /** Set by an agent's new_document; every listen answer carries it (X-OpenUI-Reset). */
  resetToken: string | undefined;
  /** The tablet's document (its epoch) from its last POST /kobo/new-document, so a retried POST is a no-op. */
  koboDoc: string | undefined;
  /** What the tablet's app takes beyond pages and edits (its last listen's can=..., kobo.ts listenCan). */
  can = new Set<Can>();
  private readonly boot = Date.now().toString(36);
  /** The last number of each kind of id made here (nextId). */
  private readonly counts = new Map<string, number>();
  /** Per op id: resolves when the tablet reports the op's outcome. */
  private opDone = new Map<string, ReturnType<typeof deferred<OpOutcome>>>();
  /** What came of the bridge's Claude's requests (requestOp), for the note of its next ask. */
  private requestNotes: string[] = [];
  private readonly open = new Set<Listener>();
  private unread: ReceivedAction[] = [];
  private waiters = new Set<Waiter>();
  /** Per page id: resolves when a tablet starts streaming it, and when it confirms it. */
  private started = new Map<string, ReturnType<typeof deferred<void>>>();
  private acked = new Map<string, ReturnType<typeof deferred<void>>>();
  private disconnectTimer: NodeJS.Timeout | undefined;
  /** Pages and edits the tablet has not confirmed yet, oldest first. */
  private queue: Delivery[] = [];
  /** Per edit id: resolves when the tablet reports it applied (or refused) the edit. */
  private applied = new Map<string, ReturnType<typeof deferred<EditOutcome>>>();
  /** Agent calls (ask, wait_for_action) under way, and when the last one ended. */
  private agentCalls = 0;
  private agentEnded = Number.NEGATIVE_INFINITY;
  /** Asks for a listening agent that no call has taken yet. */
  private agentAsks: Array<{ action: ReceivedAction; take: () => void }> = [];
  /** The Claude Code channel sessions whose fronts have their stream open (channel.ts). */
  readonly channels = new Channels<ReceivedAction>();
  /** Asks that came while no agent listened and no channel session was open, oldest first (routeAsk). */
  private channelQueue: ReceivedAction[] = [];
  /** Asks given to a channel session or an agent, by the page whose edit answers them (answering, answeredOn). */
  private channelPending = new Map<string, { page: string; at: Date; via: "channel" | "agent" }>();
  /** Per live page or edit id: the listeners to wake on new text, and what to do if a newer page comes first. */
  private wake = new Map<string, Set<() => void>>();
  private onReplaced = new Map<string, (why: string) => void>();

  constructor(opts: TabletOptions) {
    this.opts = opts;
  }

  /** Open /kobo/listen requests. */
  get listening(): number {
    return this.open.size;
  }

  /** Whether the tablet runs the canvas app (its listen said it takes canvas ops). */
  get canvas(): boolean {
    return this.can.size > 0;
  }

  // -- The tablet's side ------------------------------------------------------

  /** Any request from the tablet. */
  seen(from: string): void {
    this.lastSeen = new Date();
    this.from = from;
    if (!this.connected) {
      this.connected = true;
      this.opts.log.write("connect", { from });
    }
  }

  /** GET /kobo/listen?have=<id>&can=...: stream the page the tablet lacks, or hold. */
  listen(res: ServerResponse, have: string | undefined, from: string, can?: Set<Can>): void {
    this.seen(from);
    clearTimeout(this.disconnectTimer);
    if (can !== undefined) this.can = can;
    if (have !== undefined) this.confirm(have);
    this.dropUntakeable();
    const l: Listener = { res, from };
    this.open.add(l);
    res.on("close", () => {
      clearTimeout(l.timer);
      this.open.delete(l);
      this.lastSeen = new Date();
      this.watchDisconnect();
    });
    const next = this.queue[0];
    if (next) {
      this.stream(l, next);
      return;
    }
    // Hold: the head goes out at once (so the tablet knows it is connected),
    // the empty body ends after holdMs, or as soon as a new page comes.
    res.writeHead(200, this.heads("none"));
    res.flushHeaders();
    l.timer = setTimeout(() => this.idle(l), this.opts.holdMs);
  }

  /** POST /kobo/event. */
  gesture(g: KoboGesture, from: string): void {
    this.seen(from);
    this.opts.log.write("gesture", {
      gesture: g.gesture,
      action: g.action,
      target: g.target,
      // A gesture on an older page of the document, or on the user's own blank page, is not stale.
      stale: g.page !== undefined && g.page !== this.page?.id && !this.record(g.page) ? true : undefined,
    });
  }

  /** POST /kobo/action. */
  action(a: KoboAction, from: string): void {
    this.seen(from);
    const stale = a.page !== this.page?.id;
    this.formState = a.formState;
    const rec = this.record(a.page);
    if (rec) {
      rec.formState = a.formState;
      if (a.pagePng !== undefined) {
        rec.png = a.pagePng;
        rec.pngAt = new Date();
      }
    }
    // formState is {form: {field: ...}} inside a form, else {field: ...}.
    const inForm = a.formName !== undefined && isRecord(a.formState) ? a.formState[a.formName] : undefined;
    const fields = isRecord(inForm) ? Object.keys(inForm).length : isRecord(a.formState) ? Object.keys(a.formState).length : 0;
    this.opts.log.write("action", {
      type: a.type,
      message: a.humanFriendlyMessage,
      form: a.formName,
      fields,
      ink: a.ink.length > 0 ? `${a.ink.length} ink image${a.ink.length === 1 ? "" : "s"}` : undefined,
      page_png: a.pagePng !== undefined ? kb(a.pagePng) : undefined,
      stale: stale ? true : undefined,
    });
    if (stale) return;
    const received: ReceivedAction = { ...a, receivedAt: new Date() };
    let given = false;
    for (const w of [...this.waiters]) {
      if (w.page !== a.page) continue;
      this.waiters.delete(w);
      w.resolve({ kind: "action", action: received });
      given = true;
    }
    if (given) return;
    // Nobody waits and no agent loops between calls: the channel session that was active last gets the press.
    const s = this.agentListening ? undefined : this.channels.target();
    if (s && this.pushTo(s, received)) return;
    this.unread.push(received);
  }

  /** POST /kobo/page: a change the user made on a page of the tablet's document. */
  pageReport(r: KoboPageReport, from: string): void {
    this.seen(from);
    this.applyReport(r);
    this.opts.log.write("page-report", {
      page: r.page,
      kind: r.kind,
      change: r.change,
      at: r.number !== undefined && r.count !== undefined ? `${r.number}/${r.count}` : undefined,
      ink: r.ink,
      removed: r.removed.length > 0 ? r.removed.length : undefined,
      png: r.png !== undefined ? kb(r.png) : undefined,
      op: r.op,
      marks: r.marks !== undefined ? r.marks.length : undefined,
      op_error: r.opError,
      errors: r.errors !== undefined && r.errors.length > 0 ? r.errors.length : undefined,
    });
    if (r.op !== undefined) {
      const outcome: OpOutcome = {};
      if (r.opError !== undefined) outcome.error = r.opError;
      if (r.marks !== undefined) outcome.marks = r.marks;
      if (r.errors !== undefined) outcome.errors = r.errors;
      if (r.card !== undefined) outcome.card = r.card;
      this.finishOp(r.op, outcome);
    }
  }

  /** POST /kobo/view: the canvas as drawn, for view op v.op. */
  viewReport(v: KoboView, from: string): void {
    this.seen(from);
    for (const c of v.cards) {
      const rec = this.record(c.id);
      if (!rec) continue;
      rec.box = c.box;
      if (c.marks !== undefined) rec.marks = c.marks;
    }
    this.opts.log.write("view", {
      op: v.op,
      cards: v.cards.length,
      png: v.png !== undefined ? kb(v.png) : undefined,
      som: v.somPng !== undefined ? kb(v.somPng) : undefined,
      error: v.error,
    });
    this.finishOp(v.op, v.error !== undefined ? { error: v.error, view: v } : { view: v });
  }

  /** POST /kobo/op: the outcome of op r.op that is about no card (a request the user answered, a pan). */
  opReport(r: KoboOpReport, from: string): void {
    this.seen(from);
    this.opts.log.write("op-report", {
      op: r.op,
      choice: r.choice,
      removed: r.removed !== undefined && r.removed.length > 0 ? r.removed.join(",") : undefined,
      refused: r.refused !== undefined && r.refused.length > 0 ? r.refused.map((x) => x.id).join(",") : undefined,
      view: r.shown !== undefined ? `${r.shown.x},${r.shown.y} ${r.shown.w}x${r.shown.h}` : undefined,
      error: r.error,
    });
    const { op, ...outcome } = r;
    this.finishOp(op, outcome);
  }

  /**
   * POST /kobo/ask: records the asked page (like a page report) and a new AskRecord. Returns it with the
   * conversation to send: the earlier asks that have a whole answer, then this page.
   */
  ask(r: KoboAsk, from: string): { ask: AskRecord; turns: Turn[] } {
    this.seen(from);
    const rec = this.applyReport(r);
    rec.askedAt = new Date();
    const marks = r.canvas === true && this.can.has("marks");
    const replacing = this.replaceOf(r);
    const ask: AskRecord = {
      page: r.page,
      note: r.action ? pressNote(r, r.action, rec, this.requests(r)) : askNote(r, rec, marks, this.requests(r), replacing?.id),
      at: rec.askedAt,
      done: false,
    };
    // What came of its requests since its last ask: the user chose on the tablet after that answer ended.
    if (this.requestNotes.length > 0) ask.note += `\n${this.requestNotes.splice(0).join("\n")}`;
    // D14: the bridge's Claude gets one image, the set-of-mark one (the ids it may mark), when the tablet sent it.
    if (r.png !== undefined) ask.png = marks && r.somPng !== undefined ? r.somPng : r.png;
    if (r.action) ask.action = r.action;
    const turns = this.conversation();
    turns.push(askTurn(ask));
    this.asks.push(ask);
    if (this.asks.length > MAX_ASKS) this.asks.splice(0, this.asks.length - MAX_ASKS);
    this.opts.log.write("ask", {
      page: r.page,
      kind: r.kind,
      at: r.number !== undefined && r.count !== undefined ? `${r.number}/${r.count}` : undefined,
      png: r.png !== undefined ? kb(r.png) : undefined,
      action: r.action?.type,
      message: r.action?.humanFriendlyMessage,
      auto: r.auto ? true : undefined,
      underline: r.underline ? true : undefined,
      replace: replacing?.id,
      canvas: r.canvas ? true : undefined,
      lines: r.space?.lines,
      words: r.inkmap !== undefined ? r.inkmap.length : undefined,
      som: r.somPng !== undefined ? kb(r.somPng) : undefined,
      turns: turns.length,
      to: "background",
    });
    return { ask, turns };
  }

  /** On a canvas ask: what the bridge's Claude may ask of the canvas (requestLines), and its answer cards. */
  requests(r: KoboAsk): CanvasRequests | undefined {
    if (r.canvas !== true) return undefined;
    const answers = this.pages
      .filter((p) => p.answers !== undefined)
      .slice(-MAX_LISTED_ANSWERS)
      .map((p) => ({ id: p.id, answers: p.answers! }));
    return { clear: this.can.has("clear"), remove: this.can.has("remove"), answers };
  }

  /**
   * The answer page an ask's new answer replaces in place (KoboAsk.replace): a page of the document other than the
   * asked one, never for a press; undefined when there is none or the bridge does not know it (then the ask is
   * answered as any other).
   */
  replaceOf(r: KoboAsk): PageRecord | undefined {
    if (r.replace === undefined || r.action || r.replace === r.page) return undefined;
    return this.record(r.replace);
  }

  /** Whether page `id` is Claude's answer to the user (to an ask, or a press on an answer page). */
  isAnswerPage(id: string): boolean {
    if (this.page?.id === id) return this.page.answers !== undefined;
    return this.record(id)?.answers !== undefined;
  }

  /** The ask conversation so far: for each ask with a whole answer, the page image and the answer's text. */
  conversation(): Turn[] {
    const turns: Turn[] = [];
    for (const a of this.asks) {
      if (!a.done || a.answerText === undefined || a.answerText.trim() === "") continue;
      turns.push(askTurn(a), { role: "assistant", text: a.answerText });
    }
    return turns;
  }

  /** Updates (or adds) the page a report is about. */
  private applyReport(r: KoboPageReport): PageRecord {
    let rec = this.record(r.page);
    const parent = r.continues !== undefined ? this.record(r.continues) : undefined;
    if (!rec) {
      rec = { id: r.page, kind: r.kind, text: "", textKnown: false, createdAt: new Date(), by: "tablet", removed: [], hasInk: false };
      this.remember(rec, parent);
    }
    if (r.continues !== undefined) this.continued(rec, r.continues, parent);
    rec.kind = r.continues !== undefined ? "claude" : r.kind;
    rec.hasInk = r.ink;
    rec.removed = r.removed;
    if (r.formState !== undefined) rec.formState = r.formState;
    if (r.png !== undefined) {
      rec.png = r.png;
      rec.pngAt = new Date();
    }
    rec.change = r.change;
    rec.changedAt = new Date();
    if (r.number !== undefined) rec.koboNumber = r.number;
    if (r.count !== undefined) rec.koboCount = r.count;
    if (r.card !== undefined) rec.box = r.card;
    if (r.marks !== undefined) rec.marks = r.marks;
    const ask = r as KoboAsk;
    if (ask.inkmap !== undefined) rec.inkmap = ask.inkmap;
    if (ask.somPng !== undefined) rec.somPng = ask.somPng;
    if (r.edit !== undefined) this.editDone(rec, r);
    else if (r.text !== undefined) {
      // The page's own program, as the tablet has it now (after a split, or on a continuation page).
      rec.text = r.text;
      rec.textKnown = true;
    }
    return rec;
  }

  /**
   * `rec` is a continuation page the tablet made right after page `of` (`parent`, when the bridge knows it): it
   * holds the rest of that page's answer, so it is written by the same hand and answers the same page.
   */
  private continued(rec: PageRecord, of: string, parent: PageRecord | undefined): void {
    rec.continues = of;
    if (!parent) return;
    rec.by = parent.by;
    if (parent.answers !== undefined) rec.answers = parent.answers;
    if (parent.press !== undefined) rec.press = parent.press;
  }

  /** The tablet applied (or refused) edit r.edit of `rec`: the merged text becomes the page's text. */
  private editDone(rec: PageRecord, r: KoboPageReport): void {
    const pending = rec.pending ?? [];
    const i = pending.findIndex((e) => e.id === r.edit);
    if (i >= 0) pending.splice(0, i + 1);
    const outcome: EditOutcome = {};
    if (r.text !== undefined && r.editError === undefined) {
      rec.text = r.text;
      rec.textKnown = true;
      rec.edits = (rec.edits ?? 0) + 1;
      rec.editedAt = new Date();
      delete rec.editError;
      outcome.text = r.text;
      this.opts.log.write("edited", { page: rec.id, edit: r.edit, chars: r.text.length });
    } else {
      rec.editError = r.editError ?? "the tablet did not say";
      outcome.error = rec.editError;
      this.opts.log.write("edit-error", { page: rec.id, edit: r.edit, message: rec.editError });
    }
    const d = this.applied.get(r.edit!);
    this.applied.delete(r.edit!);
    d?.resolve(outcome);
  }

  /** A page of the history by its place in it (1 is the oldest) or by its id. */
  record(ref: number | string): PageRecord | undefined {
    if (typeof ref === "number") return Number.isInteger(ref) && ref >= 1 ? this.pages[ref - 1] : undefined;
    return this.pages.find((p) => p.id === ref);
  }

  /** Pages the user changed on the tablet since the agent last saw them, except `except`. */
  changedSinceRead(except?: string): PageRecord[] {
    return this.pages.filter(
      (p) => p.id !== except && p.changedAt !== undefined && (p.readAt === undefined || p.changedAt > p.readAt),
    );
  }

  // -- The MCP side -------------------------------------------------------------

  /**
   * Makes `text` the page on show and hands it to every tablet that listens. `live`: see openPage. `answer`: the page
   * is Claude's answer to the user (it goes out with X-OpenUI-Kind: answer).
   */
  setPage(text: string, by: string, live = false, answer?: AnswerOf, where?: { place?: CardPlace; layout?: CardLayout }): Page {
    const page: Page = { id: this.nextId(""), text, shownAt: new Date(), by, live };
    if (answer) page.answers = answer.answers;
    if (where?.place !== undefined) page.place = where.place;
    if (where?.layout !== undefined) page.layout = where.layout;
    const old = this.page;
    this.page = page;
    this.unread = [];
    if (old) this.retire(old, "a newer page replaced the answer");
    // An edit still being written ends with what it has, so the new page does not wait behind it.
    for (const d of this.queue) if (d.kind === "edit" && d.edit.live) this.cut(d.edit, "a newer page came while Claude wrote the edit");
    this.started.set(page.id, deferred<void>());
    this.acked.set(page.id, deferred<void>());
    for (const w of [...this.waiters]) {
      this.waiters.delete(w);
      w.resolve({ kind: "replaced", by: page });
    }
    const rec: PageRecord = { id: page.id, kind: "claude", text, textKnown: true, createdAt: page.shownAt, by, removed: [], hasInk: false };
    if (answer) {
      rec.answers = answer.answers;
      if (answer.press !== undefined) rec.press = answer.press;
    }
    this.remember(rec);
    this.opts.log.write("page", { page: page.id, chars: page.text.length, by, n: this.pages.length, live: live ? true : undefined });
    this.enqueue({ kind: "page", id: page.id, page });
    return page;
  }

  /**
   * Queues an edit of page `rec` (an OpenUI edit-mode patch) for the tablet, after everything queued before it.
   * `answer`: written by the bridge's Claude; a blank page it edits becomes its answer page (presses there go
   * to it). `live`: see openEdit. Logs one "edit" line.
   */
  queueEdit(rec: PageRecord, text: string, by: string, answer: boolean, live = false, layout?: CardLayout): PageEdit {
    const e: PageEdit = { id: this.nextId("e"), page: rec.id, text, by, at: new Date(), answer };
    if (live) e.live = true;
    if (layout !== undefined) e.layout = layout;
    (rec.pending ??= []).push(e);
    if (answer && rec.kind === "blank" && rec.answers === undefined) rec.answers = rec.id;
    this.started.set(e.id, deferred<void>());
    this.acked.set(e.id, deferred<void>());
    this.applied.set(e.id, deferred<EditOutcome>());
    this.opts.log.write("edit", { page: rec.id, edit: e.id, chars: text.length, by, n: this.pages.indexOf(rec) + 1, live: live ? true : undefined });
    this.enqueue({ kind: "edit", id: e.id, edit: e });
    return e;
  }

  /**
   * Starts an edit of page `rec` whose patch comes while it streams (Claude writing an answer on the page): it
   * is queued like any edit, starting with `text`; a listener streaming it gets the text so far at once, then each
   * piece as it comes, without pacing, then the end. The tablet confirms it with its next listen once whole.
   * `replaced` runs if a newer page comes before end() (the edit then ends with what it has).
   */
  openEdit(rec: PageRecord, text: string, by: string, answer = true, replaced?: (why: string) => void, layout?: CardLayout): LiveEdit {
    const edit = this.queueEdit(rec, text, by, answer, true, layout);
    if (replaced) this.onReplaced.set(edit.id, replaced);
    return {
      edit,
      append: (more) => {
        if (!edit.live || more === "") return;
        edit.text += more;
        this.wakeAll(edit.id);
      },
      end: () => {
        if (!edit.live) return;
        edit.live = false;
        this.onReplaced.delete(edit.id);
        this.wakeAll(edit.id);
      },
    };
  }

  /**
   * Queues an edit (queueEdit) and resolves once the tablet has merged it, as show() does for a page: an error
   * when no tablet takes it within connectWaitMs (the edit stays queued), or does not confirm it.
   */
  async editPage(rec: PageRecord, text: string, by: string, signal?: AbortSignal): Promise<EditResult> {
    // An edit that answers the user's ask is an answer (see the top of the file).
    const edit = this.queueEdit(rec, text, by, this.channelPending.has(rec.id));
    this.answeredOn(rec.id, by);
    const streamMs = (Array.from(edit.text).length / this.opts.cps) * 1000;
    const applied = { done: this.applied.get(edit.id)!.promise, ms: this.opts.ackSlackMs };
    const r = await this.delivered(edit.id, streamMs + this.opts.ackSlackMs, signal, applied);
    if (r.status === "cancelled") return { ok: false, edit, reason: "cancelled", message: "Cancelled." };
    if (r.status === "no-tablet") {
      const kept = " The edit is kept and applied when the tablet connects, in order with any new pages.";
      return { ok: false, edit, reason: "no-tablet", message: this.noTablet("the edit", kept) };
    }
    if (r.status === "no-receipt") {
      return { ok: false, edit, reason: "no-receipt", message: "The tablet started to receive the edit but did not confirm it." };
    }
    return r.status === "delivered" && r.outcome !== undefined ? { ok: true, edit, outcome: r.outcome } : { ok: true, edit };
  }

  // -- Canvas ops (phase P6) -------------------------------------------------------------

  /**
   * Queues an op on the tablet's canvas, after everything queued before it: marks on card `card`, a move of it, or
   * a view of the canvas (no card). `live`: see openOp. Logs one "op" line.
   */
  queueOp(op: OpKind, card: string | undefined, text: string, by: string, answer: boolean, live = false): CardOp {
    const o: CardOp = { id: this.nextId("o"), op, text, by, at: new Date(), answer };
    if (card !== undefined) o.card = card;
    if (live) o.live = true;
    this.started.set(o.id, deferred<void>());
    this.acked.set(o.id, deferred<void>());
    this.opDone.set(o.id, deferred<OpOutcome>());
    this.opts.log.write("op", { op, id: o.id, card, chars: text.length, by, live: live ? true : undefined });
    this.enqueue({ kind: "op", id: o.id, op: o });
    return o;
  }

  /** An op whose body comes while it streams (the bridge's Claude writing marks): as openEdit. */
  openOp(op: OpKind, card: string, by: string, answer = true, replaced?: (why: string) => void): LiveOp {
    const o = this.queueOp(op, card, "", by, answer, true);
    if (replaced) this.onReplaced.set(o.id, replaced);
    return {
      op: o,
      append: (more) => {
        if (!o.live || more === "") return;
        o.text += more;
        this.wakeAll(o.id);
      },
      end: () => {
        if (!o.live) return;
        o.live = false;
        this.onReplaced.delete(o.id);
        this.wakeAll(o.id);
      },
    };
  }

  /**
   * Queues an op and resolves once the tablet reports its outcome, as editPage does for an edit. Refused at once
   * when a connected tablet does not take this op (the paper app, or an older canvas app). A request (clear, remove)
   * waits up to `waitS` more for the user's tap (the wait its body names, marks.ts requestBody).
   */
  async runOp(op: OpKind, card: string | undefined, text: string, by: string, signal?: AbortSignal, waitS = REQUEST_WAIT_S): Promise<OpResult> {
    if (this.connected && !this.can.has(OP_NEEDS[op])) {
      const o: CardOp = { id: "-", op, text, by, at: new Date(), answer: false };
      if (card !== undefined) o.card = card;
      return {
        ok: false,
        op: o,
        reason: "not-canvas",
        message:
          "The tablet's app does not take this: it works on the OpenUI canvas (Tools > OpenUI canvas on the Kobo), " +
          (P6_OPS.has(op)
            ? "with a plugin from phase P6 or later."
            : `with a plugin that takes "${OP_NEEDS[op]}"${isRequest(op) ? " requests" : ""}; the user's plugin is older (it has to be updated).`),
      };
    }
    const o = this.queueOp(op, card, text, by, false);
    // A request waits for the user's tap on the tablet (at most waitS there), the rest only for the tablet.
    const done = { done: this.opDone.get(o.id)!.promise, ms: this.opts.ackSlackMs + (isRequest(op) ? waitS * 1000 : 0) };
    const r = await this.delivered(o.id, this.opts.ackSlackMs, signal, done);
    if (r.status === "cancelled") return { ok: false, op: o, reason: "cancelled", message: "Cancelled." };
    if (r.status === "no-tablet") {
      const kept = " It is kept and done when the tablet connects, in order with new pages.";
      return { ok: false, op: o, reason: "no-tablet", message: this.noTablet("it", kept) };
    }
    if (r.status === "no-receipt") return { ok: false, op: o, reason: "no-receipt", message: "The tablet started to receive it but did not confirm it." };
    return r.status === "delivered" && r.outcome !== undefined ? { ok: true, op: o, outcome: r.outcome } : { ok: true, op: o };
  }

  /**
   * A request of the bridge's Claude (an openui-marks line, marks.ts canvasRequest): queued as its own op, unless the
   * tablet does not take it (then dropped, logged). What the user chose goes into the note of Claude's next ask.
   */
  requestOp(req: CanvasRequest, by: string): CardOp | undefined {
    if (!this.can.has(OP_NEEDS[req.op])) {
      this.opts.log.write("op-dropped", { op: req.op, by, why: "the tablet's app does not take it" });
      return undefined;
    }
    const o = this.queueOp(req.op, undefined, requestBody(req), by, true);
    void this.opDone.get(o.id)!.promise.then((outcome) => {
      const what = req.op === "clear" ? "to clear the canvas" : `to delete cards ${req.cards.join(", ")}`;
      this.requestNotes.push(`After your earlier answer you asked ${what}. ${requestOutcome(req, outcome).text}`);
      if (this.requestNotes.length > MAX_REQUEST_NOTES) this.requestNotes.splice(0, this.requestNotes.length - MAX_REQUEST_NOTES);
    });
    return o;
  }

  /** The tablet reported op `id`'s outcome (or it can no longer come). */
  private finishOp(id: string, outcome: OpOutcome): void {
    const d = this.opDone.get(id);
    this.opDone.delete(id);
    d?.resolve(outcome);
  }

  /**
   * Ops at the head of the queue that the listening tablet does not take (kobo.ts listenCan) are dropped, so an
   * older tablet, or the paper app, never gets one.
   */
  private dropUntakeable(): void {
    while (this.queue.length > 0) {
      const d = this.queue[0]!;
      if (d.kind !== "op" || this.can.has(OP_NEEDS[d.op.op])) return;
      this.queue.shift();
      this.opts.log.write("op-dropped", { op: d.op.op, id: d.id, card: d.op.card, why: "the tablet's app does not take it" });
      this.dropped(d, "the tablet's app does not take it (it is not the OpenUI canvas of phase P6 or later)");
    }
  }

  /**
   * Delivery `d` left the queue without reaching the tablet: whoever waits for it returns (an edit_page or canvas op
   * call gets `why` as its error), and a live edit or op ends.
   */
  private dropped(d: Delivery, why: string): void {
    if (d.kind === "edit") this.cut(d.edit, why);
    if (d.kind === "op") {
      this.cut(d.op, why);
      this.finishOp(d.id, { error: why });
    }
    this.started.get(d.id)?.resolve();
    this.started.delete(d.id);
    this.acked.get(d.id)?.resolve();
    this.acked.delete(d.id);
    this.applied.get(d.id)?.resolve({ error: why });
    this.applied.delete(d.id);
  }

  // -- Agents that listen for the user's asks ---------------------------------------

  /** Runs an agent's ask or wait_for_action call; while it runs, and agentGraceMs after, the agent listens. */
  async agentCall<T>(work: () => Promise<T>): Promise<T> {
    this.agentCalls += 1;
    try {
      return await work();
    } finally {
      this.agentCalls -= 1;
      this.agentEnded = Date.now();
    }
  }

  /** Whether an agent listens (see the top of the file). */
  get agentListening(): boolean {
    return this.agentCalls > 0 || Date.now() - this.agentEnded <= (this.opts.agentGraceMs ?? TABLET_DEFAULTS.agentGraceMs);
  }

  /**
   * Gives the user's ask (or press on an answer page) to a listening agent as an action of type "ask": at once to
   * a call that waits, else to its next call within agentPickupMs (longer while a call is under way). Resolves
   * true when an agent took it (recorded and logged as "ask" to=agent), false when none did or `signal` aborted.
   */
  toAgent(r: KoboAsk, from: string, signal: AbortSignal): Promise<boolean> {
    this.seen(from);
    const { action, record: recordAs } = this.askAction(r);
    const record = () => {
      recordAs("agent");
      this.answering(action, "agent");
    };
    const w = this.waiters.values().next().value;
    if (w) {
      this.waiters.delete(w);
      record();
      w.resolve({ kind: "action", action });
      return Promise.resolve(true);
    }
    if (signal.aborted) return Promise.resolve(false);
    return new Promise<boolean>((resolve) => {
      let timer: NodeJS.Timeout | undefined;
      let done = false;
      const item = {
        action,
        take: () => {
          if (finish(true)) record();
        },
      };
      const finish = (v: boolean): boolean => {
        if (done) return false;
        done = true;
        clearTimeout(timer);
        signal.removeEventListener("abort", onAbort);
        const i = this.agentAsks.indexOf(item);
        if (i >= 0) this.agentAsks.splice(i, 1);
        resolve(v);
        return true;
      };
      const onAbort = () => finish(false);
      const pickup = this.opts.agentPickupMs ?? TABLET_DEFAULTS.agentPickupMs;
      const arm = () => {
        timer = setTimeout(() => (this.agentCalls > 0 ? arm() : finish(false)), pickup);
      };
      arm();
      signal.addEventListener("abort", onAbort, { once: true });
      this.agentAsks.push(item);
    });
  }

  /**
   * Routes the user's ask (or a press on an answer page; see the top of the file): to a listening agent (toAgent),
   * else pushed to the channel session that was active last (channel.ts), else queued for the next agent call or
   * channel session ("queued": the tablet says it waits for a Claude session). The bridge's own Claude never answers
   * any more. "cancelled": the tablet dropped the request while it waited for a listening agent.
   */
  async routeAsk(r: KoboAsk, from: string, signal: AbortSignal): Promise<"agent" | "channel" | "queued" | "cancelled"> {
    if (this.agentListening && (await this.toAgent(r, from, signal))) return "agent";
    if (signal.aborted) return "cancelled";
    this.seen(from);
    const { action, record } = this.askAction(r);
    // Recorded first: the event names the page by its number in the document.
    const s = this.channels.target();
    record(s ? "channel" : "queued");
    if (s && this.pushTo(s, action)) return "channel";
    this.enqueueAsk(action);
    return "queued";
  }

  /** A press on one of Claude's answer pages that came as POST /kobo/action, as the ask it is (the tablet did not know). */
  pressAsk(a: KoboAction): KoboAsk {
    const rec = this.record(a.page);
    const ask: KoboAsk = {
      page: a.page,
      kind: "claude",
      change: "press",
      ink: rec?.hasInk ?? false,
      removed: rec?.removed ?? [],
      formState: a.formState,
      action: { type: a.type, humanFriendlyMessage: a.humanFriendlyMessage, params: a.params },
    };
    if (a.formName !== undefined) ask.action!.formName = a.formName;
    if (a.pagePng !== undefined) ask.png = a.pagePng;
    if (a.ink.length > 0) ask.fieldInk = a.ink;
    if (rec?.koboNumber !== undefined) ask.number = rec.koboNumber;
    if (rec?.koboCount !== undefined) ask.count = rec.koboCount;
    return ask;
  }

  /**
   * GET /channel of a front's channel session (mcp.ts handleChannel): asks queued for a Claude session go to it now,
   * oldest first (it is the session active last). Returns the function that closes it.
   */
  openChannel(id: string, deliver: (a: ReceivedAction) => boolean): () => void {
    const close = this.channels.open(id, deliver);
    this.opts.log.write("channel", { session: id, open: this.channels.size, queued: this.channelQueue.length || undefined });
    const s = this.channels.target();
    while (s && this.channelQueue.length > 0) {
      if (!this.pushTo(s, this.channelQueue[0]!)) break;
      this.channelQueue.shift();
    }
    return () => {
      close();
      this.opts.log.write("channel-closed", { session: id, open: this.channels.size });
    };
  }

  /** Session `id` sent an MCP request: it is the active one now (channel.ts target). */
  touchSession(id: string): void {
    this.channels.touch(id);
  }

  /** Asks queued for an agent or a channel session, and asks given to a session or an agent that no edit_page answered yet. */
  get channelState(): { sessions: number; queued: string[]; unanswered: string[] } {
    return {
      sessions: this.channels.size,
      queued: this.channelQueue.map((a) => a.page),
      unanswered: [...this.channelPending.keys()],
    };
  }

  /**
   * Pushes `a` to channel session `s`; once pushed, an edit_page by an agent on the page it is about (the page to
   * rewrite, for a rethink) counts as its answer (answeredOn). Logs one "ask-push" line.
   */
  private pushTo(s: { id: string; deliver: (a: ReceivedAction) => boolean }, a: ReceivedAction): boolean {
    if (!s.deliver(a)) return false;
    this.answering(a, "channel");
    this.opts.log.write("ask-push", { page: a.page, session: s.id, type: a.type === "ask" ? undefined : a.type, replace: a.ask?.replace });
    return true;
  }

  /** An ask for the next channel session or agent call; a newer ask about the same page (not a press) replaces it. */
  private enqueueAsk(a: ReceivedAction): void {
    if (!a.ask?.press && a.type === "ask") {
      const i = this.channelQueue.findIndex((q) => q.page === a.page && q.type === "ask" && !q.ask?.press);
      if (i >= 0) this.channelQueue.splice(i, 1);
    }
    this.channelQueue.push(a);
    if (this.channelQueue.length > MAX_ASKS) this.channelQueue.splice(0, this.channelQueue.length - MAX_ASKS);
  }

  /**
   * Ask (or press) `a` went to a channel session or an agent: an edit_page by an agent on the page it is about (the
   * page to rewrite, for a rethink) is its answer (editPage, answeredOn).
   */
  private answering(a: ReceivedAction, via: "channel" | "agent"): void {
    this.channelPending.set(a.ask?.replace ?? a.page, { page: a.page, at: new Date(), via });
  }

  /** An agent edited page `id`: an ask about it given to a session or an agent is answered. */
  private answeredOn(id: string, by: string): void {
    const p = this.channelPending.get(id);
    if (!p) return;
    this.channelPending.delete(id);
    this.opts.log.write("answer", { page: p.page, to: id, by, via: p.via, s: Number(((Date.now() - p.at.getTime()) / 1000).toFixed(1)) });
  }

  /**
   * The user's ask as an action of type "ask" for an agent (ReceivedAction.ask), and the function that records it
   * (the page report, askedAt, the form state, one "ask" log line) once it is given to `to`.
   */
  private askAction(r: KoboAsk): { action: ReceivedAction; record: (to: "agent" | "channel" | "queued") => void } {
    const action: ReceivedAction = {
      page: r.page,
      type: "ask",
      humanFriendlyMessage: r.action ? r.action.humanFriendlyMessage : "Ask",
      params: r.action?.params ?? {},
      formState: r.formState ?? {},
      ink: r.fieldInk ?? [],
      receivedAt: new Date(),
      ask: { kind: r.kind },
    };
    if (r.action?.formName !== undefined) action.formName = r.action.formName;
    if (r.png !== undefined) action.pagePng = r.png;
    if (r.canvas) action.ask!.canvas = true;
    if (r.inkmap !== undefined) action.ask!.inkmap = r.inkmap;
    if (r.somPng !== undefined) action.ask!.somPng = r.somPng;
    if (r.number !== undefined) action.ask!.number = r.number;
    if (r.count !== undefined) action.ask!.count = r.count;
    if (r.action) action.ask!.press = r.action;
    if (r.auto) action.ask!.auto = true;
    if (r.underline) action.ask!.underline = true;
    const replacing = this.replaceOf(r);
    if (replacing) action.ask!.replace = replacing.id;
    if (r.space) action.ask!.space = r.space;
    const record = (to: "agent" | "channel" | "queued") => {
      const rec = this.applyReport(r);
      rec.askedAt = new Date();
      if (r.formState !== undefined) this.formState = r.formState;
      this.opts.log.write("ask", {
        page: r.page,
        kind: r.kind,
        at: r.number !== undefined && r.count !== undefined ? `${r.number}/${r.count}` : undefined,
        png: r.png !== undefined ? kb(r.png) : undefined,
        action: r.action?.type,
        message: r.action?.humanFriendlyMessage,
        ink: r.fieldInk && r.fieldInk.length > 0 ? `${r.fieldInk.length} ink image${r.fieldInk.length === 1 ? "" : "s"}` : undefined,
        auto: r.auto ? true : undefined,
        underline: r.underline ? true : undefined,
        replace: replacing?.id,
        lines: r.space?.lines,
        to,
      });
    };
    return { action, record };
  }

  /**
   * Starts a page whose text comes while it streams (Claude writing an answer): each piece goes to the
   * listening tablets as it comes, without pacing. `replaced` runs if a newer page comes before end().
   */
  openPage(by: string, replaced?: (why: string) => void, answer?: AnswerOf, where?: { layout?: CardLayout }): LivePage {
    const page = this.setPage("", by, true, answer, where);
    const rec = this.record(page.id);
    if (replaced) this.onReplaced.set(page.id, replaced);
    return {
      page,
      append: (text) => {
        if (!page.live || text === "") return;
        page.text += text;
        if (rec) rec.text = page.text;
        this.wakeAll(page.id);
      },
      end: () => {
        if (!page.live) return;
        page.live = false;
        this.onReplaced.delete(page.id);
        this.wakeAll(page.id);
      },
    };
  }

  /** Shows `text` and resolves once the tablet confirms it has the whole page. `where`: on a canvas, its place and size. */
  async show(text: string, by: string, signal?: AbortSignal, where?: { place?: CardPlace; layout?: CardLayout }): Promise<ShowResult> {
    const page = this.setPage(text, by, false, undefined, where);
    const t0 = performance.now();
    const streamMs = (Array.from(page.text).length / this.opts.cps) * 1000;
    const r = await this.delivered(page.id, streamMs + this.opts.ackSlackMs, signal, undefined, () => this.page === page);
    if (r.status === "cancelled") return { ok: false, page, reason: "cancelled", message: "Cancelled." };
    if (r.status === "replaced") return this.replaced(page);
    if (r.status === "no-tablet") {
      const kept =
        " The page is kept and will be drawn when the tablet connects: on the Kobo, open Tools > OpenUI canvas; " +
        '"remote" is its first example.';
      return { ok: false, page, reason: "no-tablet", message: this.noTablet("the page", kept) };
    }
    if (r.status === "no-receipt") {
      return {
        ok: false,
        page,
        reason: "no-receipt",
        message: "The tablet started to receive the page but did not confirm it (Wi-Fi dropped or it went to sleep?).",
      };
    }
    return { ok: true, page, streamMs: performance.now() - t0 };
  }

  /**
   * Waits for queued page, edit or op `id` to reach the tablet: taken by a listen within connectWaitMs, else
   * "no-tablet"; its receipt within `receiptMs`, else "no-receipt"; then, when given, `outcome.done` within
   * `outcome.ms` (no outcome when late). `current` false after a step ends the wait as "replaced" (a page that a
   * newer one replaced). "cancelled" when `signal` aborts.
   */
  private async delivered<T>(
    id: string,
    receiptMs: number,
    signal: AbortSignal | undefined,
    outcome?: { done: Promise<T>; ms: number },
    current: () => boolean = () => true,
  ): Promise<{ status: "cancelled" | "no-tablet" | "no-receipt" | "replaced" } | { status: "delivered"; outcome?: T }> {
    const started = this.started.get(id)!.promise;
    const acked = this.acked.get(id)!.promise;
    const wait1 = timeout(this.opts.connectWaitMs, "late" as const, signal);
    const first = await Promise.race([started.then(() => "started" as const), wait1.promise]);
    wait1.clear();
    if (first === "cancelled") return { status: "cancelled" };
    if (!current()) return { status: "replaced" };
    if (first === "late") return { status: "no-tablet" };
    const wait2 = timeout(receiptMs, "late" as const, signal);
    const second = await Promise.race([acked.then(() => "acked" as const), wait2.promise]);
    wait2.clear();
    if (second === "cancelled") return { status: "cancelled" };
    if (!current()) return { status: "replaced" };
    if (second === "late") return { status: "no-receipt" };
    if (!outcome) return { status: "delivered" };
    const wait3 = timeout(outcome.ms, "late" as const, signal);
    const third = await Promise.race([outcome.done, wait3.promise]);
    wait3.clear();
    if (third === "cancelled") return { status: "cancelled" };
    return third === "late" ? { status: "delivered" } : { status: "delivered", outcome: third };
  }

  /** Why a page, an edit or an op (`what`) did not reach the tablet within connectWaitMs; `kept` says what happens to it. */
  private noTablet(what: string, kept: string): string {
    return (
      `No tablet took ${what} within ${Math.round(this.opts.connectWaitMs / 1000)} s` +
      (this.connected ? " (it was seen recently, maybe it went to sleep)." : " (no tablet is connected).") +
      kept
    );
  }

  /** The next id of kind `tag` ("" a page, "e" an edit, "o" an op, "n" a new document): `<boot>-<tag><n>`. */
  private nextId(tag: string): string {
    const n = (this.counts.get(tag) ?? 0) + 1;
    this.counts.set(tag, n);
    return `${this.boot}-${tag}${n}`;
  }

  /** The next action on the page on show (an unread one first), or why there is none. */
  async waitForAction(timeoutMs: number, signal?: AbortSignal): Promise<WaitResult> {
    // The user's ask for a listening agent comes first; without a page of its own the agent waits for one.
    const asked = this.agentAsks[0];
    if (asked) {
      asked.take();
      return { kind: "action", action: asked.action };
    }
    // Then an ask that waited for a Claude session (routeAsk: already recorded).
    const queued = this.channelQueue.shift();
    if (queued) {
      this.opts.log.write("ask-taken", { page: queued.page, by: "wait" });
      this.answering(queued, "agent");
      return { kind: "action", action: queued };
    }
    const page = this.page;
    const ready = page ? this.unread.shift() : undefined;
    if (ready) return { kind: "action", action: ready };
    const d = deferred<WaitResult>();
    const w: Waiter = { page: page?.id, resolve: d.resolve };
    this.waiters.add(w);
    const t = timeout(timeoutMs, { kind: "timeout" } as WaitResult, signal);
    const result = await Promise.race([d.promise, t.promise]);
    t.clear();
    this.waiters.delete(w);
    return result === "cancelled" ? { kind: "cancelled" } : result;
  }

  /**
   * Starts afresh: drops the page on show (a live page or edit ends and its writer stops), the page history, the asks, the
   * unread actions; waiting agents get "new-document". `by` "mcp" (an agent's new_document) also sets a new
   * resetToken and ends held listens, so the tablet hears of it at once (or on its next connect). Logs one
   * "new-document" line. Returns how many pages and asks were dropped.
   */
  newDocument(by: "tablet" | "mcp", info: NewDocumentReport = {}): { pages: number; asks: number } {
    const pages = this.pages.length;
    const asks = this.asks.length;
    const old = this.page;
    this.page = undefined;
    this.unread = [];
    this.channelQueue = [];
    this.channelPending.clear();
    this.formState = undefined;
    this.pages.length = 0;
    this.asks.length = 0;
    this.requestNotes.length = 0;
    if (old) this.retire(old, "a new document started");
    // Nothing of the old document goes to the tablet any more; edit_page calls under way return, a live edit ends.
    for (const d of this.queue.splice(0)) this.dropped(d, "a new document started");
    for (const w of [...this.waiters]) {
      this.waiters.delete(w);
      w.resolve({ kind: "new-document" });
    }
    if (by === "tablet" && info.doc !== undefined) this.koboDoc = info.doc;
    if (by === "mcp") {
      this.resetToken = this.nextId("n");
    }
    this.opts.log.write("new-document", {
      by,
      archived: info.archived,
      archives: info.archives,
      pages,
      asks: asks > 0 ? asks : undefined,
      reset: by === "mcp" ? this.resetToken : undefined,
    });
    // Held requests end now; the tablet asks again at once and gets the new token.
    if (by === "mcp") for (const l of this.open) if (l.page === undefined) this.idle(l);
    return { pages, asks };
  }

  /** POST /kobo/new-document with "reset": the tablet archived its document for the bridge's token. */
  documentArchived(info: NewDocumentReport, from: string): void {
    this.seen(from);
    this.opts.log.write("document-archived", { archived: info.archived, archives: info.archives, reset: info.reset });
  }

  /** Ends every held request (the bridge is closing). */
  close(): void {
    clearTimeout(this.disconnectTimer);
    for (const l of this.open) {
      clearTimeout(l.timer);
      l.res.destroy();
    }
    this.open.clear();
  }

  // -- Inside -------------------------------------------------------------------

  /** Queues a delivery for the tablet; held listens end, so the tablet asks again at once and gets it. */
  private enqueue(d: Delivery): void {
    this.queue.push(d);
    // A tablet away for long gets the newest MAX_HISTORY deliveries.
    while (this.queue.length > MAX_HISTORY) this.dropped(this.queue.shift()!, "newer deliveries took its place in the queue");
    for (const l of this.open) if (l.page === undefined) this.idle(l);
  }

  /** The tablet has delivery `have` whole: it and every one before it are done. */
  private confirm(have: string): void {
    const i = this.queue.findIndex((d) => d.id === have);
    if (i < 0) return;
    for (const d of this.queue.splice(0, i + 1)) this.receipt(d);
  }

  /** Whether a page was queued after `d` (or `d` was dropped): then `d` goes out at once, unpaced. */
  private overtaken(d: Delivery): boolean {
    const i = this.queue.indexOf(d);
    return i < 0 || this.queue.slice(i + 1).some((x) => x.kind === "page");
  }

  /** Adds a page to the history (right after `after` when given, else at the end), dropping the oldest past MAX_HISTORY. */
  private remember(rec: PageRecord, after?: PageRecord): void {
    const i = after ? this.pages.indexOf(after) : -1;
    if (i >= 0) this.pages.splice(i + 1, 0, rec);
    else this.pages.push(rec);
    if (this.pages.length > MAX_HISTORY) this.pages.splice(0, this.pages.length - MAX_HISTORY);
  }

  private replaced(page: Page): ShowResult {
    return {
      ok: false,
      page,
      reason: "replaced",
      message: this.page
        ? `A newer page (${this.page.id}) replaced page ${page.id} before the tablet had it.`
        : `A new document started before the tablet had page ${page.id}.`,
    };
  }

  /** The page on show gives way (a newer page, or a new document): a live one ends and its writer stops; show() returns. */
  private retire(old: Page, why: string): void {
    this.cut(old, why);
    this.started.get(old.id)?.resolve();
    this.started.delete(old.id);
    this.acked.get(old.id)?.resolve();
    this.acked.delete(old.id);
  }

  /** The head of a listen answer: the page (or "none"), its kind, the page an edit changes, and the reset token. */
  private heads(id: string, page?: Page, edit?: PageEdit, op?: CardOp): Record<string, string> {
    const h: Record<string, string> = { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store", "X-OpenUI-Page": id };
    if (page) {
      h["X-OpenUI-Kind"] = page.answers !== undefined ? "answer" : "agent";
      // Only a canvas app reads these; header values stay ASCII (ids and numbers).
      if (page.place !== undefined) h["X-OpenUI-Place"] = JSON.stringify(page.place);
      if (page.layout !== undefined) h["X-OpenUI-Layout"] = JSON.stringify(page.layout);
    }
    if (edit) {
      h["X-OpenUI-Edit"] = edit.page;
      h["X-OpenUI-Kind"] = edit.answer ? "answer" : "agent";
      if (edit.layout !== undefined) h["X-OpenUI-Layout"] = JSON.stringify(edit.layout);
    }
    if (op) {
      h["X-OpenUI-Op"] = op.op;
      if (op.card !== undefined) h["X-OpenUI-Card"] = op.card;
      h["X-OpenUI-Kind"] = op.answer ? "answer" : "agent";
    }
    if (this.resetToken !== undefined) h["X-OpenUI-Reset"] = this.resetToken;
    return h;
  }

  /** The tablet confirmed delivery `d` (it asked again with `have` at or after it). */
  private receipt(d: Delivery): void {
    const since = d.kind === "page" ? d.page.shownAt : d.kind === "edit" ? d.edit.at : d.op.at;
    this.opts.log.write("delivered", {
      page: d.kind === "page" ? d.id : d.kind === "edit" ? d.edit.page : d.op.card,
      edit: d.kind === "edit" ? d.id : undefined,
      op: d.kind === "op" ? `${d.op.op} ${d.id}` : undefined,
      s: Number(((Date.now() - since.getTime()) / 1000).toFixed(1)),
    });
    this.started.get(d.id)?.resolve();
    this.started.delete(d.id);
    const a = this.acked.get(d.id);
    this.acked.delete(d.id);
    a?.resolve();
  }

  /** Ends a held request with its empty body. */
  private idle(l: Listener): void {
    clearTimeout(l.timer);
    if (l.res.destroyed || l.page !== undefined) return;
    l.res.end();
  }

  /** A live page or edit ends where it is: its listeners get the end, and its writer stops (`why`). */
  private cut(item: Streamed, why: string): void {
    if (!item.live) return;
    item.live = false;
    this.wakeAll(item.id);
    const replaced = this.onReplaced.get(item.id);
    this.onReplaced.delete(item.id);
    replaced?.(why);
  }

  /** Wakes the listeners of a live page or edit (new text, or its end). */
  private wakeAll(id: string): void {
    const set = this.wake.get(id);
    if (!set) return;
    for (const fn of [...set]) fn();
    if (set.size === 0) this.wake.delete(id);
  }

  /** Sends a live page or edit to one listener: the text so far at once, then each piece as it comes, then the end. */
  private follow(l: Listener, item: Streamed): void {
    const res = l.res;
    let set = this.wake.get(item.id);
    if (!set) {
      set = new Set();
      this.wake.set(item.id, set);
    }
    const waiting = set;
    let sent = 0;
    const leave = () => {
      waiting.delete(pump);
      if (waiting.size === 0 && !item.live) this.wake.delete(item.id);
    };
    function pump(): void {
      if (res.destroyed) return leave();
      if (item.text.length > sent) {
        res.write(item.text.slice(sent));
        sent = item.text.length;
      }
      if (!item.live) {
        leave();
        res.end();
      }
    }
    waiting.add(pump);
    res.on("close", leave);
    pump();
  }

  /**
   * Sends delivery `d` (a page or an edit) to one listener: a live one as it is written (follow), else paced; a
   * newer page makes it send the rest at once.
   */
  private stream(l: Listener, d: Delivery): void {
    clearTimeout(l.timer);
    l.page = d.id;
    this.started.get(d.id)?.resolve();
    const res = l.res;
    const item: Streamed = d.kind === "page" ? d.page : d.kind === "edit" ? d.edit : d.op;
    res.writeHead(
      200,
      d.kind === "page" ? this.heads(d.id, d.page) : d.kind === "edit" ? this.heads(d.id, undefined, d.edit) : this.heads(d.id, undefined, undefined, d.op),
    );
    if (item.live) {
      this.follow(l, item);
      return;
    }
    const pieces = splitChars(item.text, this.opts.chunk);
    const delayMs = (this.opts.chunk / this.opts.cps) * 1000;
    let i = 0;
    const tick = () => {
      if (res.destroyed) return;
      if (this.overtaken(d)) {
        // A newer page waits: finish this one at once, so the tablet comes back for it.
        if (i < pieces.length) res.write(pieces.slice(i).join(""));
        res.end();
        return;
      }
      const piece = pieces[i++];
      if (piece !== undefined) res.write(piece);
      if (i >= pieces.length) {
        res.end();
        return;
      }
      l.timer = setTimeout(tick, delayMs);
    };
    tick();
  }

  private watchDisconnect(): void {
    clearTimeout(this.disconnectTimer);
    if (this.open.size > 0 || !this.connected) return;
    this.disconnectTimer = setTimeout(() => {
      if (this.open.size > 0 || !this.connected) return;
      this.connected = false;
      this.opts.log.write("disconnect", { from: this.from, quiet_s: Math.round(this.opts.disconnectGraceMs / 1000) });
    }, this.opts.disconnectGraceMs);
    this.disconnectTimer.unref();
  }
}

/** Longest form state quoted in an ask's note. */
export const MAX_NOTE_STATE_CHARS = 4000;

/** The user turn of an ask or a press: its text, and the page image when there is one. */
function askTurn(a: AskRecord): Turn {
  return a.png !== undefined ? { role: "user", text: a.note, images: [a.png] } : { role: "user", text: a.note };
}

function where(r: KoboPageReport): string {
  return r.number !== undefined && r.count !== undefined ? `page ${r.number} of ${r.count}` : "a page";
}

/** Longest page program quoted in a note; a longer page is answered with a new page. */
export const MAX_NOTE_PROGRAM_CHARS = 40_000;

/** The asked page's current OpenUI program, for an edit of it (spec, prompt.md 6.4: edit mode sends it). */
function programLines(rec: PageRecord | undefined): string[] {
  if (!rec) return [];
  if (rec.kind === "blank" && rec.text === "") {
    return ["The page has no OpenUI program yet (a blank page): an edit of it is your whole reply (root and its statements)."];
  }
  if (!rec.textKnown) return ["The bridge does not have this page's OpenUI program, so answer with a new page."];
  if (rec.text.length > MAX_NOTE_PROGRAM_CHARS) return ["The page's OpenUI program is too long to quote, so answer with a new page."];
  const before = rec.pending && rec.pending.length > 0 ? " (an edit is still on its way to the tablet; this is the text before it)" : "";
  return [`The page's current OpenUI program${before}:`, "```openui", rec.text, "```"];
}

/** Where the answer to an ask goes, and how much room it has: the same lines for the bridge's Claude and for agents. */
export function placeLines(space: AskSpace | undefined): string[] {
  const lines = ["Your answer appears directly under the user's handwriting on this page; their writing is in the image."];
  if (space) {
    lines.push(
      `About ${space.lines} short line${space.lines === 1 ? "" : "s"} fit below the user's writing (${space.px} px at this ` +
        "page's type size); keep the answer inside that, or the rest moves to a new page.",
    );
  }
  lines.push("Refer to the user's words briefly when it helps; never restate their question.");
  return lines;
}

/**
 * Where the answer goes when the asked page is a card on the tablet's canvas (KoboAsk.canvas): beside the writing, as
 * a new card, so the answer is a whole new page there; an edit still changes the asked card itself. The card starts on
 * the screen, but its width and height are the free space between cards, not the screen (decision D20), so it may
 * continue past the screen's edge.
 */
export function canvasLines(space: AskSpace | undefined): string[] {
  const room =
    space && space.width !== undefined
      ? ` It is placed about ${space.width} px wide, and about ${space.lines} short line${space.lines === 1 ? "" : "s"} ` +
        "fit before it reaches other cards (more is fine: the cards below move down). It may continue past the edge " +
        "of the screen, because the user pans to read it; still keep it compact when you can."
      : "";
  return [
    "This page is a card on the user's canvas; their writing is in the image.",
    "Answer with a whole new page (plain OpenUI Lang, no openui-edit fence): the tablet places it as a new card beside " +
      `their writing.${room}`,
    wideLine(),
    "Write an openui-edit only to change this card itself (fill in or fix its own parts).",
    "Refer to the user's words briefly when it helps; never restate their question.",
  ];
}

/**
 * How the bridge's Claude asks for a wide answer card on a canvas: a layout block at the start of its answer (marks.ts
 * layoutHead), for the same wide content as an agent's layout.width (mcp.ts WIDE_CARDS).
 */
export function wideLine(): string {
  return (
    `Start with ${LAYOUT_FENCE} {"width": "${CARD_FULL}"}\`\`\` only for wide content: ${WIDE_CONTENT}. The card is then ` +
    `as wide as the screen; without it, it fits its content, up to ${CARD_FIT_MAX_W} px wide.`
  );
}

/**
 * How the bridge's Claude may mark the user's writing on a canvas card (plan §15): the openui-marks block, the kinds,
 * the rules, the ids on the image, and its marks already on the card.
 */
export function marksLines(words: InkWord[] | undefined, marks: MarkReport[] | undefined): string[] {
  if (!words || words.length === 0) return [];
  const byLine = new Map<string, string[]>();
  for (const w of words) {
    const key = w.line ?? "?";
    byLine.set(key, [...(byLine.get(key) ?? []), w.id]);
  }
  const ids = [...byLine.entries()].map(([line, ws]) => `${line}: ${ws.join(" ")}`).join("; ");
  const lines = [
    `The small grey ids on the image name the user's words (${ids}). You may mark their writing as a teacher marks ` +
      "a page: write a fenced block tagged openui-marks, with one JSON object per line, before or after your answer, " +
      'or alone when a mark says all, for example {"kind":"underline","target":"w2"} or ' +
      `{"kind":"note","target":"w3","text":"their"}. Kinds: ${MARK_KINDS.join(", ")} (wave is a wavy underline, ` +
      "brush hatches over something wrong, caret takes side before or after, bracket marks lines in the margin, side " +
      `left or right; note is an arrow to a note of at most ${NOTE_MAX_CHARS} characters, which the tablet puts in ` +
      'free space beside the writing). A target is a word (w3), a line (l2), a run of words (w3-w5), or "card". Marks ' +
      "go on or around the writing; your words never go on it, only in a note. Mark only what helps (a wrong word, the " +
      "key word, a tick for a right answer); most answers need no marks.",
  ];
  if (marks && marks.length > 0) {
    lines.push(
      `Your marks on this card now: ${marks.map((m) => `${m.id} ${m.kind} ${m.target ?? ""}${m.text ? ` "${m.text}"` : ""}`.trim()).join("; ")}. ` +
        'To take one away: {"remove":["m2"]}; all: {"clear":true}. Never remove the user\'s ink.',
    );
  }
  return lines;
}

/** What the bridge's Claude may ask of the canvas: which requests the tablet takes, and Claude's answer cards. */
export interface CanvasRequests {
  clear: boolean;
  remove: boolean;
  /** Its answer cards (newest last): the page id and the page it answers. */
  answers: Array<{ id: string; answers: string }>;
}

/**
 * What the bridge's Claude is told on a canvas about clearing the canvas and deleting cards (user, 14 Dec): the
 * requests the tablet takes (openui-marks lines, marks.ts canvasRequest), that the user always confirms, and that it
 * never offers what it cannot do.
 */
export function requestLines(q: CanvasRequests): string[] {
  const can: string[] = [];
  if (q.clear) can.push('{"clear":"canvas"} asks to clear the whole canvas (the tablet archives it; nothing is deleted)');
  if (q.remove) can.push('{"remove_cards":["<card id>"]} asks to delete some of your own answer cards (their follow-up answers go too)');
  const lines: string[] = [];
  if (can.length > 0) {
    const yours =
      q.remove && q.answers.length > 0 ? ` Your answer cards: ${q.answers.map((a) => `${a.id} (answers ${a.answers})`).join(", ")}.` : "";
    lines.push(
      `When the user asks for it, you may also write, in an openui-marks block (one JSON object per line, alone or ` +
        `before or after your answer): ${can.join("; ")}. The tablet then asks the user, and only their tap on ` +
        "Clear or Delete does it; Keep, or no answer, changes nothing. You learn their choice with their next ask. " +
        (q.remove ? "You may delete only your own answers, never the user's writing or a card they wrote on." : "") +
        yours,
    );
  }
  const only = [q.clear ? "" : "clear the canvas (Clear in its header)", q.remove ? "" : "delete a card (hold it, then tap its cross)"]
    .filter((x) => x !== "")
    .join(" or ");
  lines.push(
    (only !== "" ? `Only the user can ${only}; tell them how when they ask. ` : "") +
      "Never offer an action you cannot do yourself: no form, button or follow-up for it.",
  );
  return lines;
}

/**
 * What the bridge's Claude and an agent are told when the new answer replaces an earlier one (KoboAsk.replace): `ref`
 * names that answer page, `how` says how to write it there ("write ... page X", "answer with edit_page(...)").
 */
export function replaceLines(ref: string, how: string): string[] {
  return [
    `This replaces your earlier answer on page ${ref}: the user underlined their writing to ask again (they may have ` +
      `added to it or changed it), so rethink that answer and ${how}: re-declare root with all its parts, written in ` +
      "full. The old answer is cleared and the tablet draws the new one in the same card; do not write a new page.",
  ];
}

/**
 * The text that goes with the image of an asked page. `marks`: the tablet draws Claude's marks (canvas, P6).
 * `replacing`: the id of the answer page the answer replaces (Tablet.replaceOf); the asked page's program is then
 * left out, since the answer is an edit of that other page.
 */
export function askNote(r: KoboAsk, rec?: PageRecord, marks = false, requests?: CanvasRequests, replacing?: string): string {
  const page =
    r.kind === "blank"
      ? "a blank page they wrote on. The image shows the page."
      : "a page drawn from OpenUI Lang, with what they wrote or chose on it. The image shows the page as they see it.";
  const first = r.underline
    ? `The user underlined what they wrote on ${where(r)} of their tablet document to ask you (no button). It is ${page}`
    : r.auto
      ? `The user wrote by hand on ${where(r)} of their tablet document and lifted the pen, so the tablet sent the page ` +
        `by itself (no button). It is ${page}`
      : `The user sent you ${where(r)} of their tablet document, ${page}`;
  const room =
    replacing !== undefined
      ? [
          ...(r.canvas ? ["This page is a card on the user's canvas; their writing is in the image."] : []),
          ...replaceLines(replacing, `write the whole answer again as one openui-edit block of page ${replacing}`),
          ...(r.canvas ? [wideLine()] : []),
          "Refer to the user's words briefly when it helps; never restate their question.",
        ]
      : r.canvas
        ? canvasLines(r.space)
        : placeLines(r.space);
  const asks = requests ? requestLines(requests) : [];
  return noteLines(r, [first, ...room, ...(marks ? marksLines(r.inkmap, rec?.marks) : []), ...asks], replacing === undefined ? rec : undefined);
}

/** The text of a press or follow-up on one of Claude's answer pages: the next turn of the conversation. */
export function pressNote(r: KoboAsk, a: AskAction, rec?: PageRecord, requests?: CanvasRequests): string {
  const form = a.formName !== undefined ? ` in form "${a.formName}"` : "";
  const lines = [
    `The user answered on your page (${where(r)} of their tablet document) with the pen: ${a.type} ` +
      `"${a.humanFriendlyMessage}"${form}. ` +
      (r.png !== undefined ? "The image shows the page as they see it, with what they wrote or chose." : "No image of the page came with it."),
  ];
  if (isRecord(a.params) && Object.keys(a.params).length > 0) lines.push(`Params: ${clip(JSON.stringify(a.params))}`);
  if (r.canvas) {
    lines.push(
      "This page is a card on the user's canvas: answer with a whole new page (plain OpenUI Lang, no openui-edit " +
        "fence), which the tablet places as a new card beside it.",
      wideLine(),
    );
  }
  if (requests) lines.push(...requestLines(requests));
  return noteLines(r, lines, rec);
}

function clip(text: string): string {
  return text.length > MAX_NOTE_STATE_CHARS ? `${text.slice(0, MAX_NOTE_STATE_CHARS)}...` : text;
}

/** Adds the form state, the struck-out parts and the page's program to a note. */
function noteLines(r: KoboPageReport, lines: string[], rec?: PageRecord): string {
  if (isRecord(r.formState) && Object.keys(r.formState).length > 0) {
    lines.push(`Form state: ${clip(JSON.stringify(r.formState))}`);
  }
  if (r.removed.length > 0) {
    lines.push(`They struck out (hidden on the page): ${r.removed.map((p) => p.name ?? p.type ?? p.path ?? "?").join(", ")}.`);
  }
  lines.push(...programLines(rec));
  return lines.join("\n");
}

/** The size of base64 data once decoded, for the log ("12 KB"). */
function kb(base64: string): string {
  return `${Math.round((base64.length * 3) / 4 / 1024)} KB`;
}
