// POST /kobo/ask: the user wrote on a page of the tablet's document and
// lifted the pen, so the tablet asked by itself ("auto"; there is no Ask
// button).
//
// The body is a page report (kobo.ts, parsePageReport) with "png" required:
// the page as drawn. The bridge records it (tablet.ts, Tablet.ask), sends
// the ask conversation to the reply source (the earlier asked pages and
// Claude's answers, then this page), and streams Claude's answer into a
// new live page that the tablet gets through GET /kobo/listen while Claude
// writes it.
//
// The reply to POST /kobo/ask comes once Claude starts writing:
// 200 "page <id>\n", the id of the answer page. Before that, an error is a
// short plain-text body: 400 (bad body), 409 (Claude is already answering),
// 503 (no reply source) or 502 (the source failed). If the tablet drops the
// request before Claude writes, the turn is cancelled (the tablet does so
// when the user writes more before the answer starts). After that the turn
// goes on by itself; a newer page (an agent's show) or a new document
// cancels it.
//
// The same route takes a press or follow-up on one of Claude's answer pages
// ("action" in the body, kobo.ts parseAsk): a page answers whoever wrote it,
// so the press is the next turn of the conversation, with the press's
// message, params and form state and the page image (png may be left out
// then). fromAction() makes such an ask of a POST /kobo/action that came for
// an answer page.
//
// route() decides who answers: an agent that listens (tablet.ts, toAgent:
// its ask or wait_for_action gets an action of type "ask"), else the reply
// source as above. The reply to the tablet says which: "agent", "page <id>"
// or "edit <id>".
//
// Claude may answer with an edit of the asked page instead of a new page
// (edit-note.txt): its answer then starts with a fenced block tagged
// openui-edit (EDIT_FENCE). The bridge looks at the start of the answer: a
// new page streams into a live page as before; an edit streams too, into a
// live edit of the asked page (tablet.ts, openEdit), fence included, and the
// reply says "edit <page id>". The tablet draws each part as soon as its
// statement is complete. An edit that grows past MAX_PAGE_CHARS, or a turn
// that fails or is cancelled after the edit started, ends the edit with what
// was written; the tablet merges what it got.
//
// Rethink in place: an underlined ask on the canvas may name Claude's earlier
// answer card to that writing ("replace", kobo.ts parseAsk; Tablet.replaceOf).
// Claude is told to write the whole answer again (tablet.ts replaceLines),
// and the whole answer, fenced or plain, streams as an edit of that answer
// page instead of the asked page: the tablet redraws the same card, and the
// reply says "edit <answer page id>". A plain page is a valid patch: it
// re-declares root, and the merge drops what the old root used.
//
// On the canvas (phase P6) Claude may also mark the user's writing: fenced
// blocks tagged openui-marks (marks.ts), before or after its answer, or
// alone. MarksSplitter takes them out of the answer as it streams; each block
// is a marks op on the asked card (tablet.ts, openOp), streamed line by line,
// and the rest is the page or the edit as before. An answer that is only
// marks is a whole answer too; the reply then says "edit <page id>" (the
// asked card), as for an edit. A line of such a block that is a request
// ({"clear":"canvas"}, {"remove_cards":[...]}, marks.ts canvasRequest) is
// not a mark: it becomes an op of its own (tablet.ts requestOp), which the
// user confirms on the tablet.
//
// A wide answer card: on the canvas Claude may begin its answer with a
// fenced block tagged openui-layout ({"width":"full"} or a width in px,
// marks.ts layoutHead, checked by the same rule as show's layout.width).
// The bridge takes it off the start of the answer before the answer opens:
// the new page goes out with X-OpenUI-Layout, as show's does, and so does
// the edit of a rethink (the tablet resizes that card). An edit of the asked
// card, an answer that is only marks, and any answer on paper ignore it. No
// block, or an invalid one: the card fits its content, as before. Only the
// start is looked at: once the first statement begins, there is no block.

import { NO_SOURCE } from "./config.ts";
import type { KoboAction, KoboAsk } from "./kobo.ts";
import { canvasRequest, type CardLayout, LAYOUT_FENCE, layoutBlock, layoutHead, MARKS_FENCE, MarksSplitter, MAX_MARKS } from "./marks.ts";
import { MAX_PAGE_CHARS } from "./mcp.ts";
import { seconds, statsLine, type ReplySource } from "./reply.ts";
import type { LiveEdit, LiveOp, LivePage, PageRecord, Tablet } from "./tablet.ts";

/** Who the answer pages are from, in the page history and the event log. */
export const ASK_BY = "claude ask";

/** The opening of an answer that is an edit of the asked page: a fenced block tagged openui-edit. */
export const EDIT_FENCE = "```openui-edit";

/** Who answers an ask: an agent that listens, or the bridge's Claude with a new page or an edit of page `id`. */
export type AskRoute = { to: "agent" } | { to: "background"; id: string; how: "page" | "edit" };

/** Why an ask failed before Claude wrote, with the HTTP status for the tablet. */
export class AskError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

export class Asker {
  private readonly tablet: Tablet;
  private readonly source: ReplySource | undefined;
  private readonly log: (line: string) => void;
  private running: AbortController | undefined;
  private why: ((reason: string) => void) | undefined;

  constructor(tablet: Tablet, source: ReplySource | undefined, log: (line: string) => void) {
    this.tablet = tablet;
    this.source = source;
    this.log = log;
  }

  /** Whether a turn is under way. */
  get busy(): boolean {
    return this.running !== undefined;
  }

  /**
   * The ask goes to an agent that listens (it gets an action of type "ask"); when there is none, or none takes it
   * in time, to Claude (start). Rejects like start().
   */
  async route(report: KoboAsk, from: string, client: AbortSignal): Promise<AskRoute> {
    if (this.tablet.agentListening) {
      if (report.png === undefined && !report.action) throw new AskError(400, "Bad ask: png (the page as drawn) is required.");
      if (await this.tablet.toAgent(report, from, client)) {
        this.log(`ask on page ${report.page}: given to the agent that listens`);
        return { to: "agent" };
      }
      if (client.aborted) throw new AskError(499, "the tablet dropped the request");
      this.log(`ask on page ${report.page}: no agent call took it, the bridge's Claude answers`);
    }
    const r = await this.start(report, from, client);
    return { to: "background", ...r };
  }

  /**
   * Starts Claude on the asked page. Resolves once Claude writes: with the answer page's id (how "page"), or with
   * the asked page's id when the answer is an edit of it (how "edit"); rejects (an AskError) before that.
   * `client` aborts when the tablet drops the request.
   */
  start(report: KoboAsk, from: string, client: AbortSignal): Promise<{ id: string; how: "page" | "edit" }> {
    const source = this.source;
    if (!source) return Promise.reject(new AskError(503, NO_SOURCE));
    if (this.running) return Promise.reject(new AskError(409, "Claude is already answering a page."));
    if (report.png === undefined && !report.action) {
      return Promise.reject(new AskError(400, "Bad ask: png (the page as drawn) is required."));
    }

    const { ask, turns } = this.tablet.ask(report, from);
    /** The page the answer is an edit of: the asked page, or the answer page it replaces (see the top of the file). */
    const editPage = this.tablet.replaceOf(report)?.id ?? ask.page;
    const replacing = editPage !== ask.page;
    const ctl = new AbortController();
    this.running = ctl;
    const t0 = performance.now();
    let live: LivePage | undefined;
    let edit: LiveEdit | undefined;
    let editChars = 0;
    let firstMs: number | undefined;
    let bytes = 0;
    let why = "";
    const stop = (reason: string) => {
      if (!ctl.signal.aborted) why = reason;
      ctl.abort();
    };
    this.why = stop;

    let started!: (r: { id: string; how: "page" | "edit" }) => void;
    let failed!: (err: unknown) => void;
    const result = new Promise<{ id: string; how: "page" | "edit" }>((resolve, reject) => {
      started = resolve;
      failed = reject;
    });
    /** "page" or "edit" once the start of the answer tells; its text until then. */
    let mode: "page" | "edit" | undefined;
    let head = "";
    /** The layout block at the start of the answer: not looked at yet, taken off (with its layout, if valid), or none. */
    let layoutState: "open" | "taken" | "none" = "open";
    let layout: CardLayout | undefined;
    /** Only a canvas places cards: elsewhere the block is taken off and ignored. */
    const useLayout = () => (report.canvas === true && layout !== undefined ? layout : undefined);
    /** Claude's marks (openui-marks blocks): the one being written, how many lines so far, and all of them. */
    let marks: LiveOp | undefined;
    let marksSent = 0;
    let marksText = "";
    let marksBegun = false;
    const canMarks = report.canvas === true && this.tablet.can.has("marks");
    const begun = () => live !== undefined || edit !== undefined || marksBegun;
    const onClient = () => {
      if (!begun()) {
        why = "the tablet dropped the request";
        ctl.abort();
      }
    };
    client.addEventListener("abort", onClient, { once: true });
    if (client.aborted) onClient();

    const openLive = () => {
      firstMs ??= performance.now() - t0;
      const of = report.action ? { answers: ask.page, press: report.action.humanFriendlyMessage } : { answers: ask.page };
      const l = useLayout();
      live = this.tablet.openPage(ASK_BY, stop, of, l ? { layout: l } : undefined);
      ask.answer = live.page.id;
      client.removeEventListener("abort", onClient);
      started({ id: live.page.id, how: "page" });
    };
    const tooLong = `the edit is too long; the limit is ${MAX_PAGE_CHARS} characters`;
    /** Adds to the live edit; a piece that would take it past MAX_PAGE_CHARS is dropped and the turn stops. */
    const addEdit = (text: string) => {
      const chars = Array.from(text).length;
      if (editChars + chars > MAX_PAGE_CHARS) {
        stop(tooLong);
        return;
      }
      editChars += chars;
      edit!.append(text);
    };
    /** The answer is an edit of the asked page (or the page it replaces): it streams from here, starting with what came so far. */
    const openEdit = () => {
      const rec = this.tablet.record(editPage);
      if (!rec) {
        stop("the asked page is no longer in the document");
        return;
      }
      const chars = Array.from(head).length;
      if (chars > MAX_PAGE_CHARS) {
        stop(tooLong);
        return;
      }
      mode = "edit";
      firstMs = performance.now() - t0;
      // A rethink resizes the answer card it replaces; an edit of the asked card keeps its size.
      edit = this.tablet.openEdit(rec, head, ASK_BY, true, stop, replacing ? useLayout() : undefined);
      editChars = chars;
      ask.answer = editPage;
      ask.edit = edit.edit.id;
      client.removeEventListener("abort", onClient);
      started({ id: editPage, how: "edit" });
    };
    /** The answer with its layout and marks blocks in front, as the conversation remembers it. */
    const withMarks = (text: string) =>
      (layout !== undefined ? layoutBlock(layout) : "") + (marksText === "" ? text : `${MARKS_FENCE}\n${marksText}\`\`\`\n${text}`);
    const split = new MarksSplitter({
      text: (t) => writeRest(t),
      open: () => {
        // Only a canvas tablet of phase P6 draws marks; anywhere else the block is dropped.
        if (!canMarks || !this.tablet.record(ask.page)) return;
        marks = this.tablet.openOp("marks", ask.page, ASK_BY, true, stop);
        if (!begun()) {
          marksBegun = true;
          firstMs ??= performance.now() - t0;
          client.removeEventListener("abort", onClient);
          started({ id: ask.page, how: "edit" });
        }
      },
      line: (l) => {
        const req = canvasRequest(l);
        if (req) {
          // A request, not a mark: an op of its own, after the marks before it (the user confirms it on the tablet).
          if (report.canvas === true && this.tablet.requestOp(req, ASK_BY)) marksText += `${l}\n`;
          return;
        }
        if (!marks || marksSent >= MAX_MARKS) return;
        marksSent += 1;
        marks.append(`${l}\n`);
        marksText += `${l}\n`;
      },
      close: () => {
        marks?.end();
        marks = undefined;
      },
    });
    const write = (text: string) => {
      if (text === "" || ctl.signal.aborted) return;
      bytes += Buffer.byteLength(text);
      split.write(text);
    };
    const writeRest = (text: string) => {
      if (text === "" || ctl.signal.aborted) return;
      if (mode === undefined) {
        head += text;
        if (layoutState === "open") {
          const l = layoutHead(head);
          if (l.state === "wait") return;
          if (l.state === "block") {
            layoutState = "taken";
            layout = l.layout;
            head = l.rest;
          } else layoutState = "none";
        }
        // After a block, the answer starts at its first character that is not white space.
        if (layoutState === "taken") head = head.trimStart();
        if (head === "") return;
        const t = head.trimStart();
        // Undecided while the start could still be the edit fence.
        if (t.length < EDIT_FENCE.length && EDIT_FENCE.startsWith(t)) return;
        if (t.startsWith(EDIT_FENCE) || replacing) {
          openEdit();
          return;
        }
        mode = "page";
        openLive();
        live!.append(head);
        return;
      }
      if (mode === "edit") addEdit(text);
      else live!.append(text);
    };

    source(turns, write, ctl.signal)
      .then((stats) => {
        const total = performance.now() - t0;
        // A source that finished after all although the turn was stopped: the stop wins (the catch below).
        if (ctl.signal.aborted) throw new Error("aborted");
        split.end();
        if (mode === undefined && layoutState === "open") {
          // The answer ended while its start could still be a layout block: a fence never closed is taken off.
          const t = head.trimStart();
          if (t.startsWith(LAYOUT_FENCE)) head = t.slice(LAYOUT_FENCE.length).trimStart();
          layoutState = "none";
        }
        if (mode === undefined && head.trim() !== "") {
          // A short answer that looked like the start of the fence: a page after all (or the edit that replaces one).
          if (replacing) {
            openEdit();
          } else {
            mode = "page";
            openLive();
            live!.append(head);
          }
        }
        if (edit !== undefined) {
          edit.end();
          ask.done = true;
          ask.answerText = withMarks(edit.edit.text);
          this.log(`ask ${statsLine(stats)} first=${seconds(firstMs ?? 0)} total=${seconds(total)} bytes=${bytes} edit=${edit.edit.id}`);
          this.tablet.opts.log.write("answer", {
            page: ask.page,
            edit: edit.edit.id,
            to: ask.page,
            chars: edit.edit.text.length,
            first_s: Number(((firstMs ?? 0) / 1000).toFixed(1)),
            s: Number((total / 1000).toFixed(1)),
            model: stats.model,
          });
          return;
        }
        if (live === undefined && marksBegun) {
          // Only marks: a whole answer.
          ask.done = true;
          ask.answer = ask.page;
          ask.answerText = withMarks("");
          this.log(`ask ${statsLine(stats)} first=${seconds(firstMs ?? 0)} total=${seconds(total)} bytes=${bytes} marks=${marksSent}`);
          this.tablet.opts.log.write("answer", {
            page: ask.page,
            to: ask.page,
            marks: marksSent,
            first_s: Number(((firstMs ?? 0) / 1000).toFixed(1)),
            s: Number((total / 1000).toFixed(1)),
            model: stats.model,
          });
          return;
        }
        if (live === undefined) {
          this.log(`ask ${statsLine(stats)} total=${seconds(total)} no text`);
          this.tablet.opts.log.write("ask-error", { page: ask.page, message: "no text" });
          failed(new AskError(502, `The model returned no text (stop reason: ${stats.stopReason ?? "none"}).`));
          return;
        }
        live.end();
        ask.done = true;
        ask.answerText = withMarks(live.page.text);
        this.log(`ask ${statsLine(stats)} first=${seconds(firstMs ?? 0)} total=${seconds(total)} bytes=${bytes}`);
        this.tablet.opts.log.write("answer", {
          page: live.page.id,
          to: ask.page,
          chars: live.page.text.length,
          first_s: Number(((firstMs ?? 0) / 1000).toFixed(1)),
          s: Number((total / 1000).toFixed(1)),
          model: stats.model,
        });
      })
      .catch((err: unknown) => {
        const total = seconds(performance.now() - t0);
        const message = ctl.signal.aborted ? `cancelled: ${why || "aborted"}` : err instanceof Error ? err.message : String(err);
        // What was written stays: text the marks splitter still holds goes out first (a line that could have
        // been a fence, a mark line without its newline), then a live page ends there, and the tablet merges the
        // edit it got.
        split.end();
        live?.end();
        edit?.end();
        marks?.end();
        if (!begun()) {
          // The route logs the error it answers; a cancelled ask has nobody to answer.
          if (ctl.signal.aborted) this.log(`ask ${message} after ${total}`);
          failed(ctl.signal.aborted ? new AskError(499, message) : new AskError(502, message));
        } else {
          this.log(`ask error mid-stream after ${total} (${bytes} bytes written): ${message}`);
        }
        this.tablet.opts.log.write("ask-error", {
          page: ask.page,
          answer: live?.page.id,
          edit: edit ? "cut" : undefined,
          edit_id: edit?.edit.id,
          chars: edit ? edit.edit.text.length : undefined,
          message,
        });
      })
      .finally(() => {
        client.removeEventListener("abort", onClient);
        if (this.running === ctl) {
          this.running = undefined;
          this.why = undefined;
        }
      });
    return result;
  }

  /** Stops the turn under way, if any (a new document). Returns whether there was one. */
  cancel(reason: string): boolean {
    if (!this.running || !this.why) return false;
    this.why(reason);
    return true;
  }
}

/** An ask from a POST /kobo/action that came for an answer page (the tablet did not know it was one). */
export function fromAction(a: KoboAction, rec: PageRecord | undefined): KoboAsk {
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
