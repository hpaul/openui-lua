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
  /** Layout width in px, CARD_MIN_W to CARD_MAX_W. */
  width?: number;
  /** Tilt in degrees, at most ROTATE_MAX either way; the tablet turns the new card by it. */
  rotate?: number;
}

/** Narrowest and widest card a width hint may ask for (eink.canvas.scene FIT_MIN, FIT_MAX). */
export const CARD_MIN_W = 320;
export const CARD_MAX_W = 800;
/** Largest tilt a hint may ask for, in degrees (eink.canvas.scene LIMITS.rot_hint). */
export const ROTATE_MAX = 15;
/** Largest canvas coordinate a tool takes (eink.canvas.scene LIMITS.coord). */
export const MAX_COORD = 10_000_000;
