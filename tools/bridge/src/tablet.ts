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
// calls). While it listens, the user's asks, and a press on an answer page, go
// to it as an action of type "ask" (toAgent) instead of to the bridge's own
// Claude; one that finds no call under way waits up to agentPickupMs for the
// next one, and then goes to the bridge's Claude after all.
//
// newDocument() starts afresh (the user's hold on ✕ on the tablet, or
// new_document from an agent): the history, the asks and the page on show
// are dropped. From an agent it also sets `resetToken`, which every listen
// answer carries (X-OpenUI-Reset), so the tablet archives its document now or
// on its next connect.

import type { ServerResponse } from "node:http";
import type { EventLog } from "./events.ts";
import type { AskAction, AskSpace, KoboAction, KoboAsk, KoboGesture, KoboPageReport, NewDocumentReport, RemovedPart } from "./kobo.ts";
import { splitChars } from "./reply.ts";
import type { Turn } from "./turns.ts";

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

/** One delivery to the tablet: a page, or an edit of one. */
type Delivery = { kind: "page"; id: string; page: Page } | { kind: "edit"; id: string; edit: PageEdit };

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
}

export type ShowResult =
  | { ok: true; page: Page; streamMs: number }
  | { ok: false; page: Page; reason: "no-tablet" | "no-receipt" | "replaced" | "cancelled"; message: string };

export interface ReceivedAction extends KoboAction {
  receivedAt: Date;
  /** For type "ask" (the user's ask, or a press on an answer page, given to a listening agent). */
  ask?: { kind: "claude" | "blank"; number?: number; count?: number; press?: AskAction; auto?: boolean; space?: AskSpace };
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
  private readonly boot = Date.now().toString(36);
  private seq = 0;
  private resets = 0;
  private readonly open = new Set<Listener>();
  private unread: ReceivedAction[] = [];
  private waiters = new Set<Waiter>();
  /** Per page id: resolves when a tablet starts streaming it, and when it confirms it. */
  private started = new Map<string, ReturnType<typeof deferred<void>>>();
  private acked = new Map<string, ReturnType<typeof deferred<void>>>();
  private disconnectTimer: NodeJS.Timeout | undefined;
  /** Pages and edits the tablet has not confirmed yet, oldest first. */
  private queue: Delivery[] = [];
  private editSeq = 0;
  /** Per edit id: resolves when the tablet reports it applied (or refused) the edit. */
  private applied = new Map<string, ReturnType<typeof deferred<EditOutcome>>>();
  /** Agent calls (ask, wait_for_action) under way, and when the last one ended. */
  private agentCalls = 0;
  private agentEnded = Number.NEGATIVE_INFINITY;
  /** Asks for a listening agent that no call has taken yet. */
  private agentAsks: Array<{ action: ReceivedAction; take: () => void }> = [];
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

  /** GET /kobo/listen?have=<id>: stream the page the tablet lacks, or hold. */
  listen(res: ServerResponse, have: string | undefined, from: string): void {
    this.seen(from);
    clearTimeout(this.disconnectTimer);
    if (have !== undefined) this.confirm(have);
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
    const inForm = a.formName !== undefined && isObject(a.formState) ? a.formState[a.formName] : undefined;
    const fields = isObject(inForm) ? Object.keys(inForm).length : isObject(a.formState) ? Object.keys(a.formState).length : 0;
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
    if (!given) this.unread.push(received);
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
    });
  }

  /**
   * POST /kobo/ask: records the asked page (like a page report) and a new AskRecord. Returns it with the
   * conversation to send: the earlier asks that have a whole answer, then this page.
   */
  ask(r: KoboAsk, from: string): { ask: AskRecord; turns: Turn[] } {
    this.seen(from);
    const rec = this.applyReport(r);
    rec.askedAt = new Date();
    const ask: AskRecord = {
      page: r.page,
      note: r.action ? pressNote(r, r.action, rec) : askNote(r, rec),
      at: rec.askedAt,
      done: false,
    };
    if (r.png !== undefined) ask.png = r.png;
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
      lines: r.space?.lines,
      turns: turns.length,
      to: "background",
    });
    return { ask, turns };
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
  setPage(text: string, by: string, live = false, answer?: AnswerOf): Page {
    this.seq += 1;
    const page: Page = { id: `${this.boot}-${this.seq}`, text, shownAt: new Date(), by, live };
    if (answer) page.answers = answer.answers;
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
  queueEdit(rec: PageRecord, text: string, by: string, answer: boolean, live = false): PageEdit {
    this.editSeq += 1;
    const e: PageEdit = { id: `${this.boot}-e${this.editSeq}`, page: rec.id, text, by, at: new Date(), answer };
    if (live) e.live = true;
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
  openEdit(rec: PageRecord, text: string, by: string, answer = true, replaced?: (why: string) => void): LiveEdit {
    const edit = this.queueEdit(rec, text, by, answer, true);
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
    const edit = this.queueEdit(rec, text, by, false);
    const started = this.started.get(edit.id)!.promise;
    const acked = this.acked.get(edit.id)!.promise;
    const applied = this.applied.get(edit.id)!.promise;
    const wait1 = timeout(this.opts.connectWaitMs, "late" as const, signal);
    const first = await Promise.race([started.then(() => "started" as const), wait1.promise]);
    wait1.clear();
    if (first === "cancelled") return { ok: false, edit, reason: "cancelled", message: "Cancelled." };
    if (first === "late") {
      return {
        ok: false,
        edit,
        reason: "no-tablet",
        message:
          `No tablet took the edit within ${Math.round(this.opts.connectWaitMs / 1000)} s` +
          (this.connected ? " (it was seen recently, maybe it went to sleep)." : " (no tablet is connected).") +
          " The edit is kept and applied when the tablet connects, in order with any new pages.",
      };
    }
    const streamMs = (Array.from(edit.text).length / this.opts.cps) * 1000;
    const wait2 = timeout(streamMs + this.opts.ackSlackMs, "late" as const, signal);
    const second = await Promise.race([acked.then(() => "acked" as const), wait2.promise]);
    wait2.clear();
    if (second === "cancelled") return { ok: false, edit, reason: "cancelled", message: "Cancelled." };
    if (second === "late") {
      return { ok: false, edit, reason: "no-receipt", message: "The tablet started to receive the edit but did not confirm it." };
    }
    const wait3 = timeout(this.opts.ackSlackMs, "late" as const, signal);
    const third = await Promise.race([applied, wait3.promise]);
    wait3.clear();
    if (third === "cancelled") return { ok: false, edit, reason: "cancelled", message: "Cancelled." };
    return third === "late" ? { ok: true, edit } : { ok: true, edit, outcome: third };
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
    if (r.number !== undefined) action.ask!.number = r.number;
    if (r.count !== undefined) action.ask!.count = r.count;
    if (r.action) action.ask!.press = r.action;
    if (r.auto) action.ask!.auto = true;
    if (r.space) action.ask!.space = r.space;
    const record = () => {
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
        lines: r.space?.lines,
        to: "agent",
      });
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
   * Starts a page whose text comes while it streams (Claude writing an answer): each piece goes to the
   * listening tablets as it comes, without pacing. `replaced` runs if a newer page comes before end().
   */
  openPage(by: string, replaced?: (why: string) => void, answer?: AnswerOf): LivePage {
    const page = this.setPage("", by, true, answer);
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

  /** Shows `text` and resolves once the tablet confirms it has the whole page. */
  async show(text: string, by: string, signal?: AbortSignal): Promise<ShowResult> {
    const page = this.setPage(text, by);
    const t0 = performance.now();
    const started = this.started.get(page.id)!.promise;
    const acked = this.acked.get(page.id)!.promise;

    const wait1 = timeout(this.opts.connectWaitMs, "late" as const, signal);
    const first = await Promise.race([started.then(() => "started" as const), wait1.promise]);
    wait1.clear();
    if (first === "cancelled") return { ok: false, page, reason: "cancelled", message: "Cancelled." };
    if (this.page !== page) return this.replaced(page);
    if (first === "late") {
      return {
        ok: false,
        page,
        reason: "no-tablet",
        message:
          `No tablet took the page within ${Math.round(this.opts.connectWaitMs / 1000)} s` +
          (this.connected ? " (it was seen recently, maybe it went to sleep)." : " (no tablet is connected).") +
          " The page is kept and will be drawn when the tablet connects: on the Kobo, open Tools > OpenUI demo; " +
          '"remote" is its first example.',
      };
    }

    const streamMs = (Array.from(page.text).length / this.opts.cps) * 1000;
    const wait2 = timeout(streamMs + this.opts.ackSlackMs, "late" as const, signal);
    const second = await Promise.race([acked.then(() => "acked" as const), wait2.promise]);
    wait2.clear();
    if (second === "cancelled") return { ok: false, page, reason: "cancelled", message: "Cancelled." };
    if (this.page !== page) return this.replaced(page);
    if (second === "late") {
      return {
        ok: false,
        page,
        reason: "no-receipt",
        message: "The tablet started to receive the page but did not confirm it (Wi-Fi dropped or it went to sleep?).",
      };
    }
    return { ok: true, page, streamMs: performance.now() - t0 };
  }

  /** The next action on the page on show (an unread one first), or why there is none. */
  async waitForAction(timeoutMs: number, signal?: AbortSignal): Promise<WaitResult> {
    // The user's ask for a listening agent comes first; without a page of its own the agent waits for one.
    const asked = this.agentAsks[0];
    if (asked) {
      asked.take();
      return { kind: "action", action: asked.action };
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
    this.formState = undefined;
    this.pages.length = 0;
    this.asks.length = 0;
    if (old) this.retire(old, "a new document started");
    // Nothing of the old document goes to the tablet any more; edit_page calls under way return, a live edit ends.
    for (const d of this.queue.splice(0)) {
      if (d.kind === "edit") this.cut(d.edit, "a new document started");
      this.started.get(d.id)?.resolve();
      this.started.delete(d.id);
      this.acked.get(d.id)?.resolve();
      this.acked.delete(d.id);
      this.applied.get(d.id)?.resolve({ error: "a new document started" });
      this.applied.delete(d.id);
    }
    for (const w of [...this.waiters]) {
      this.waiters.delete(w);
      w.resolve({ kind: "new-document" });
    }
    if (by === "tablet" && info.doc !== undefined) this.koboDoc = info.doc;
    if (by === "mcp") {
      this.resets += 1;
      this.resetToken = `${this.boot}-n${this.resets}`;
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
    while (this.queue.length > MAX_HISTORY) {
      const gone = this.queue.shift()!;
      this.started.get(gone.id)?.resolve();
      this.started.delete(gone.id);
      this.acked.get(gone.id)?.resolve();
      this.acked.delete(gone.id);
    }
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
  private heads(id: string, page?: Page, edit?: PageEdit): Record<string, string> {
    const h: Record<string, string> = { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store", "X-OpenUI-Page": id };
    if (page) h["X-OpenUI-Kind"] = page.answers !== undefined ? "answer" : "agent";
    if (edit) {
      h["X-OpenUI-Edit"] = edit.page;
      h["X-OpenUI-Kind"] = edit.answer ? "answer" : "agent";
    }
    if (this.resetToken !== undefined) h["X-OpenUI-Reset"] = this.resetToken;
    return h;
  }

  /** The tablet confirmed delivery `d` (it asked again with `have` at or after it). */
  private receipt(d: Delivery): void {
    const since = d.kind === "page" ? d.page.shownAt : d.edit.at;
    this.opts.log.write("delivered", {
      page: d.kind === "page" ? d.id : d.edit.page,
      edit: d.kind === "edit" ? d.id : undefined,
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
    const item: Streamed = d.kind === "page" ? d.page : d.edit;
    res.writeHead(200, d.kind === "page" ? this.heads(d.id, d.page) : this.heads(d.id, undefined, d.edit));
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

/** The text that goes with the image of an asked page. */
export function askNote(r: KoboAsk, rec?: PageRecord): string {
  const page =
    r.kind === "blank"
      ? "a blank page they wrote on. The image shows the page."
      : "a page drawn from OpenUI Lang, with what they wrote or chose on it. The image shows the page as they see it.";
  const first = r.auto
    ? `The user wrote by hand on ${where(r)} of their tablet document and lifted the pen, so the tablet sent the page ` +
      `by itself (no button). It is ${page}`
    : `The user sent you ${where(r)} of their tablet document, ${page}`;
  return noteLines(r, [first, ...placeLines(r.space)], rec);
}

/** The text of a press or follow-up on one of Claude's answer pages: the next turn of the conversation. */
export function pressNote(r: KoboPageReport, a: AskAction, rec?: PageRecord): string {
  const form = a.formName !== undefined ? ` in form "${a.formName}"` : "";
  const lines = [
    `The user answered on your page (${where(r)} of their tablet document) with the pen: ${a.type} ` +
      `"${a.humanFriendlyMessage}"${form}. ` +
      (r.png !== undefined ? "The image shows the page as they see it, with what they wrote or chose." : "No image of the page came with it."),
  ];
  if (isObject(a.params) && Object.keys(a.params).length > 0) lines.push(`Params: ${clip(JSON.stringify(a.params))}`);
  return noteLines(r, lines, rec);
}

function clip(text: string): string {
  return text.length > MAX_NOTE_STATE_CHARS ? `${text.slice(0, MAX_NOTE_STATE_CHARS)}...` : text;
}

/** Adds the form state, the struck-out parts and the page's program to a note. */
function noteLines(r: KoboPageReport, lines: string[], rec?: PageRecord): string {
  if (isObject(r.formState) && Object.keys(r.formState).length > 0) {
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

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
