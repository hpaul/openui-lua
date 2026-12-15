// Claude's marks on the user's handwriting, and the canvas tools' wire
// formats (plan §15, phase P6). The tablet draws the marks
// (adapters/eink/canvas/marks.lua); the bridge checks what an agent or the
// bridge's Claude sends, and carries it as an "openui-marks" text.
//
// openui-marks: one JSON object per line,
//
//   {"kind":"underline","target":"w3"}
//   {"kind":"note","target":"w2","text":"The"}          an arrow to a note
//   {"remove":["m3"]}                                   Claude's marks only
//   {"clear":true}                                      all of Claude's marks
//
// The bridge's Claude writes it as a fenced block tagged openui-marks, before
// or after its answer (or alone); MarksSplitter takes such blocks out of the
// answer's text as it streams, so the rest stays a page or an edit.
//
// The same block carries Claude's requests (user, 14 Dec), which the user
// confirms on the tablet before anything happens (canvasRequest):
//
//   {"clear":"canvas"}                                  clear the whole canvas
//   {"remove_cards":["ab-3","ab-5"]}                    delete Claude's own answer cards
//
// The bridge sends each as an op of its own ("clear", "remove"; tablet.ts
// requestOp), not as marks. Agents ask the same with the MCP tools
// request_clear and remove_cards. The tablet's outcome (POST /kobo/op) says
// what the user chose; requestOutcome words it for Claude.

import { z } from "zod";
import type { Rect } from "./kobo.ts";

/** The mark kinds the tablet draws, in the order the prompts list them. */
export const MARK_KINDS = [
  "underline",
  "wave",
  "circle",
  "box",
  "strike",
  "brush",
  "caret",
  "tick",
  "cross",
  "bracket",
  "note",
] as const;
export type MarkKind = (typeof MARK_KINDS)[number];

/** Longest note, in characters (the tablet cuts longer ones too). */
export const NOTE_MAX_CHARS = 80;
/** Most marks on one card, and in one annotate call. */
export const MAX_MARKS = 64;
/** Longest target id list in one mark. */
export const MAX_TARGETS = 64;
/** The opening of a marks block in the bridge's Claude's answer. */
export const MARKS_FENCE = "```openui-marks";

/** One mark as an agent asks for it. */
export interface MarkSpec {
  kind: MarkKind;
  /** "w3", "l2", "w3-w5", a list of those, or "card". */
  target: string | string[];
  /** For a note: at most NOTE_MAX_CHARS characters. */
  text?: string | undefined;
  /** caret: "before" or "after" the word; bracket: "left" or "right" of the writing. */
  side?: string | undefined;
}

const TARGET = /^(w\d+|l\d+|w\d+-w\d+|card)$/;

/** Checks one target id. */
export function checkTarget(t: string): boolean {
  return TARGET.test(t);
}

/** The wire-format lines for marks, or the first problem found. */
export function markLines(specs: MarkSpec[]): { ok: true; lines: string[] } | { ok: false; error: string } {
  if (specs.length === 0) return { ok: false, error: "No marks: give at least one." };
  if (specs.length > MAX_MARKS) return { ok: false, error: `At most ${MAX_MARKS} marks in one call.` };
  const lines: string[] = [];
  for (const [i, s] of specs.entries()) {
    const where = `marks[${i}]`;
    if (!(MARK_KINDS as readonly string[]).includes(s.kind)) return { ok: false, error: `${where}: unknown kind "${s.kind}".` };
    const targets = Array.isArray(s.target) ? s.target : [s.target];
    if (targets.length === 0 || targets.length > MAX_TARGETS) return { ok: false, error: `${where}: give 1 to ${MAX_TARGETS} targets.` };
    for (const t of targets) {
      if (!checkTarget(t)) {
        return { ok: false, error: `${where}: target "${t}" is not a word id (w3), a line id (l2), a run (w3-w5) or "card".` };
      }
    }
    const line: Record<string, unknown> = { kind: s.kind, target: s.target };
    if (s.kind === "note") {
      const text = (s.text ?? "").replace(/\s+/g, " ").trim();
      if (text === "") return { ok: false, error: `${where}: a note needs text.` };
      if (Array.from(text).length > NOTE_MAX_CHARS) {
        return { ok: false, error: `${where}: the note has ${Array.from(text).length} characters; at most ${NOTE_MAX_CHARS}.` };
      }
      line["text"] = text;
    } else if (s.text !== undefined) {
      return { ok: false, error: `${where}: only a note has text; marks never write on the user's writing.` };
    }
    if (s.side !== undefined) line["side"] = s.side;
    lines.push(JSON.stringify(line));
  }
  return { ok: true, lines };
}

/** The wire-format line that removes Claude's marks by id, or all of them. */
export function removeLine(ids: string[] | "all"): string {
  return ids === "all" ? JSON.stringify({ clear: true }) : JSON.stringify({ remove: ids });
}

/** What the tablet reports of one of Claude's marks. */
export interface MarkReport {
  id: string;
  kind: string;
  target?: string;
  box?: Rect;
  text?: string;
}

/**
 * Takes fenced openui-marks blocks out of a streamed answer. Text outside the blocks goes to `text` (held back only
 * while the start of a line could still be the fence); each complete line inside a block goes to `line`; `open` and
 * `close` mark a block's start and end. A block still open when the answer ends is closed by end().
 */
export class MarksSplitter {
  private state: "out" | "in" = "out";
  /** The current line so far: outside, only while it may still be the fence; inside, the whole line. */
  private hold = "";
  private atLineStart = true;
  /** Blocks opened so far. */
  blocks = 0;

  private readonly on: { text(text: string): void; open(): void; line(line: string): void; close(): void };

  constructor(on: { text(text: string): void; open(): void; line(line: string): void; close(): void }) {
    this.on = on;
  }

  write(chunk: string): void {
    let out = "";
    const flush = () => {
      if (out !== "") this.on.text(out);
      out = "";
    };
    for (const ch of chunk) {
      if (this.state === "in") {
        if (ch === "\n") {
          const line = this.hold;
          this.hold = "";
          if (line.trim().startsWith("```")) {
            this.state = "out";
            this.atLineStart = true;
            this.on.close();
          } else if (line.trim() !== "") this.on.line(line);
        } else this.hold += ch;
        continue;
      }
      // Outside a block.
      if (this.hold !== "" || this.atLineStart) {
        const next = this.hold + ch;
        if (ch === "\n") {
          if (next.trimEnd() === MARKS_FENCE) {
            flush();
            this.hold = "";
            this.state = "in";
            this.blocks += 1;
            this.on.open();
            continue;
          }
          out += next;
          this.hold = "";
          this.atLineStart = true;
          continue;
        }
        if (MARKS_FENCE.startsWith(next) || next.startsWith(MARKS_FENCE)) {
          this.hold = next;
          this.atLineStart = false;
          continue;
        }
        out += next;
        this.hold = "";
        this.atLineStart = false;
        continue;
      }
      out += ch;
      if (ch === "\n") this.atLineStart = true;
    }
    flush();
  }

  /** The answer ended: a held line goes out as text, an open block closes. */
  end(): void {
    if (this.state === "in") {
      if (this.hold.trim() !== "" && !this.hold.trim().startsWith("```")) this.on.line(this.hold);
      this.hold = "";
      this.state = "out";
      this.on.close();
      return;
    }
    if (this.hold.trimEnd() === MARKS_FENCE) {
      // A fence with nothing after it: an empty block.
      this.hold = "";
      this.blocks += 1;
      this.on.open();
      this.on.close();
      return;
    }
    if (this.hold !== "") this.on.text(this.hold);
    this.hold = "";
  }
}

// -- Places and layout hints for new cards (show, ask) -------------------------------------------

/** Where a new card goes on the canvas (X-OpenUI-Place). Canvas units are the card's own pixels. */
export interface CardPlace {
  /** Beside this card (its id), on `side`. */
  beside?: string;
  side?: "right" | "below" | "left" | "above";
  /** Its top left near this canvas point (moved to the nearest free place). */
  x?: number;
  y?: number;
  /** Inside this canvas rect: top left at its top left, no wider than it. */
  region?: Rect;
}

/** Size hints for a new card (X-OpenUI-Layout). */
export interface CardLayout {
  /**
   * Layout width: px from CARD_MIN_W to CARD_MAX_W, or CARD_FULL. Without it the card fits its content, up to
   * CARD_FIT_MAX_W. The tablet cuts a width to its FULL width (eink.canvas.scene full_w).
   */
  width?: number | typeof CARD_FULL;
  /** Tilt in degrees, at most ROTATE_MAX either way; the tablet turns the new card by it. */
  rotate?: number;
}

/** Narrowest card a width hint may ask for (eink.canvas.scene FIT_MIN). */
export const CARD_MIN_W = 320;
/** Widest a card grows to fit its content when no width is given (eink.canvas.scene FIT_MAX). */
export const CARD_FIT_MAX_W = 800;
/**
 * Widest card a width hint may ask for, in px (eink.canvas.scene LIMITS.card_w.max). Only the tablet knows its
 * screen, so this is a generous cap: the tablet cuts a wider hint to its FULL width, the screen width less two
 * margins (1168 px on the 1264 px portrait screen).
 */
export const CARD_MAX_W = 2400;
/** The width hint for a card as wide as the tablet's screen allows: its FULL width (eink.canvas.scene "full"). */
export const CARD_FULL = "full";
/**
 * The one rule for a card's width hint: px from CARD_MIN_W to CARD_MAX_W, or CARD_FULL. Show and ask's layout.width
 * (mcp.ts) and the bridge's Claude's openui-layout block (cardWidth) both check it here.
 */
export const cardWidthSchema = z.union([z.number().int().min(CARD_MIN_W).max(CARD_MAX_W), z.literal(CARD_FULL)]);

/** `v` as a card width hint (cardWidthSchema), or undefined when it is not a valid one. */
export function cardWidth(v: unknown): CardLayout["width"] {
  const r = cardWidthSchema.safeParse(v);
  return r.success ? r.data : undefined;
}

/** What content is wide enough for a wide card: one rule for agents (mcp.ts WIDE_CARDS) and the bridge's Claude. */
export const WIDE_CONTENT = "a Table with 4 or more columns, a chart with many points, a timeline, side-by-side views";

/** Largest tilt a hint may ask for, in degrees (eink.canvas.scene LIMITS.rot_hint). */
export const ROTATE_MAX = 15;
/** Largest canvas coordinate a tool takes (eink.canvas.scene LIMITS.coord). */
export const MAX_COORD = 10_000_000;

// -- The bridge's Claude's layout block: a wide answer card -------------------------------------
//
// On a canvas the bridge's Claude may begin its answer with a fenced block
// tagged openui-layout holding one JSON object, the answer card's layout as
// an agent gives show's layout (only "width" is read):
//
//   ```openui-layout
//   {"width": "full"}
//   ```
//
// The block may also be on one line. ask.ts takes it off the start of the
// answer (layoutHead) before the answer opens, so the width goes out with
// the answer page's head (X-OpenUI-Layout), or with the edit of a rethink.

/** The opening of the layout block at the start of the bridge's Claude's answer. */
export const LAYOUT_FENCE = "```openui-layout";
/** Longest layout block, in characters: a fence still open past this is not a layout block. */
export const MAX_LAYOUT_CHARS = 400;

/** What the start of an answer says about a layout block (layoutHead). */
export type LayoutHead =
  /** The start could still be a layout block, or is one not closed yet: wait for more text. */
  | { state: "wait" }
  /** No layout block: the answer starts here. */
  | { state: "none" }
  /** A layout block, taken off: its layout (undefined when it is not valid) and the text after it. */
  | { state: "block"; layout: CardLayout | undefined; rest: string };

/**
 * Looks for the layout block at the start of `head`, the answer so far (leading white space aside). Undecided
 * ("wait") only while `head` could still be the block; any other first character decides at once ("none"). A
 * block's body is JSON; its width is checked with cardWidth, and an invalid one gives no layout. The rest of the
 * fence's closing line goes with the block.
 */
export function layoutHead(head: string): LayoutHead {
  const t = head.trimStart();
  if (t.length <= LAYOUT_FENCE.length) return LAYOUT_FENCE.startsWith(t) ? { state: "wait" } : { state: "none" };
  if (!t.startsWith(LAYOUT_FENCE)) return { state: "none" };
  const after = t.slice(LAYOUT_FENCE.length);
  // "```openui-layouts" is another tag.
  if (/^[\w-]/.test(after)) return { state: "none" };
  const close = after.indexOf("```");
  if (close < 0) {
    if (t.length <= MAX_LAYOUT_CHARS) return { state: "wait" };
    // Never closed: not a block; the text after the fence is the answer.
    return { state: "block", layout: undefined, rest: after };
  }
  const rest = after.slice(close + 3).replace(/^[ \t]*\r?\n/, "");
  let v: unknown;
  try {
    v = JSON.parse(after.slice(0, close));
  } catch {
    return { state: "block", layout: undefined, rest };
  }
  const width = typeof v === "object" && v !== null && !Array.isArray(v) ? cardWidth((v as Record<string, unknown>)["width"]) : undefined;
  return { state: "block", layout: width === undefined ? undefined : { width }, rest };
}

/** A layout block as the bridge's Claude writes it, for the conversation it remembers. */
export function layoutBlock(layout: CardLayout): string {
  return `${LAYOUT_FENCE}\n${JSON.stringify(layout)}\n\`\`\`\n`;
}

// -- Requests the user confirms: clear the canvas, delete Claude's answer cards ---------------

/** How long the tablet's banner waits for the user's tap on a request, in seconds (the tablet takes at most 300). */
export const REQUEST_WAIT_S = 60;
/** Most cards one remove_cards names. */
export const MAX_REMOVE_CARDS = 64;

/** A request of Claude's: clear the canvas, or delete some of its own answer cards (page ids). */
export type CanvasRequest = { op: "clear" } | { op: "remove"; cards: string[] };

/** What the user chose on the tablet's banner, or "refused" when the tablet asked nothing (no card may go). */
export const REQUEST_CHOICES = ["cleared", "removed", "kept", "timeout", "refused", "failed"] as const;
export type RequestChoice = (typeof REQUEST_CHOICES)[number];

/** A card the tablet would not delete, and why (the user's writing, a card they wrote on, no such card). */
export interface Refusal {
  id: string;
  why: string;
}

/** What the tablet reported of a request. */
export interface RequestOutcome {
  choice?: RequestChoice;
  removed?: string[];
  refused?: Refusal[];
  error?: string;
}

/** A line of an openui-marks block that is a request ({"clear":"canvas"}, {"remove_cards":[...]}), else undefined. */
export function canvasRequest(line: string): CanvasRequest | undefined {
  let v: unknown;
  try {
    v = JSON.parse(line);
  } catch {
    return undefined;
  }
  if (typeof v !== "object" || v === null || Array.isArray(v)) return undefined;
  const o = v as Record<string, unknown>;
  if (o["clear"] === "canvas") return { op: "clear" };
  const cards = o["remove_cards"];
  if (Array.isArray(cards)) {
    const ids = [...new Set(cards.filter((c): c is string => typeof c === "string" && c !== "" && c.length <= 64))];
    return { op: "remove", cards: ids.slice(0, MAX_REMOVE_CARDS) };
  }
  return undefined;
}

/** The body of a request's op: JSON with the cards (remove) and how long the banner waits. */
export function requestBody(req: CanvasRequest, waitS = REQUEST_WAIT_S): string {
  return JSON.stringify(req.op === "remove" ? { cards: req.cards, wait: waitS } : { wait: waitS });
}

/**
 * What the user chose, for Claude: the MCP tools' result and the note of the bridge's Claude's next ask. `outcome`
 * undefined: the tablet did not report within the wait. Returns the text and whether it is an error.
 */
export function requestOutcome(req: CanvasRequest, outcome: RequestOutcome | undefined, waitS = REQUEST_WAIT_S): { text: string; error: boolean } {
  const refused = outcome?.refused ?? [];
  const why = refused.length > 0 ? ` Refused (not deleted, the user was not asked about them): ${refused.map((r) => `${r.id} (${r.why})`).join("; ")}.` : "";
  if (!outcome) return { text: `The tablet did not report the user's answer within ${waitS} s.`, error: true };
  if (outcome.error !== undefined && outcome.choice === undefined) return { text: `The tablet did not ask the user: ${outcome.error}.${why}`, error: true };
  switch (outcome.choice) {
    case "cleared":
      return { text: "The user tapped Clear: the canvas is archived on the tablet and a new, empty one started.", error: false };
    case "removed": {
      const gone = outcome.removed ?? [];
      return { text: `The user tapped Delete: ${gone.length} card${gone.length === 1 ? "" : "s"} deleted (${gone.join(", ")}).${why}`, error: false };
    }
    case "kept":
      return { text: `The user tapped Keep: nothing changed.${why}`, error: false };
    case "timeout":
      return { text: `The user did not answer within ${waitS} s: the question went away and nothing changed.${why}`, error: false };
    case "refused":
      return { text: `Nothing was asked: none of these cards may be deleted.${why}`, error: true };
    case "failed":
      return { text: `The user tapped Clear, but the tablet could not archive the canvas (${outcome.error ?? "no reason given"}): it stays as it was.`, error: true };
    default:
      return { text: `The tablet sent no choice.${why}`, error: true };
  }
}
