// Reads the body of POST /turn: the conversation so far, as the Kobo sends it.
//
//   { "turns": [ { "role": "user", "text": "...", "images": ["<base64 PNG>"] },
//                { "role": "assistant", "text": "root = Card([...])" } ] }
//
// A bare array of turns is accepted too. The last turn must come from the
// user, because the model answers it.

import type Anthropic from "@anthropic-ai/sdk";

export type Role = "user" | "assistant";

export interface Turn {
  role: Role;
  text?: string;
  images?: string[];
}

export type ParseResult = { ok: true; turns: Turn[] } | { ok: false; error: string };

/** The most turns one request may carry. */
export const MAX_TURNS = 200;

/** Base64 data as images come in: no data: prefix (kobo.ts checks the tablet's images with it too). */
export const BASE64 = /^[A-Za-z0-9+/]+={0,2}$/;

/** Why `name` is refused when it is not BASE64 PNG data. */
export function notBase64(name: string): string {
  return `${name} must be base64 PNG data without a data: prefix`;
}

/** A plain JSON object: not null, not an array. */
export function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function parseTurn(value: unknown, index: number): Turn | string {
  const where = `turns[${index}]`;
  if (!isRecord(value)) return `${where} is not an object`;
  const { role, text, images } = value;
  if (role !== "user" && role !== "assistant") return `${where}.role must be "user" or "assistant"`;
  if (text !== undefined && typeof text !== "string") return `${where}.text must be a string`;
  let pngs: string[] | undefined;
  if (images !== undefined) {
    if (!Array.isArray(images)) return `${where}.images must be an array`;
    if (role !== "user" && images.length > 0) return `${where}: only user turns may carry images`;
    pngs = [];
    for (const [i, image] of images.entries()) {
      if (typeof image !== "string" || !BASE64.test(image)) {
        return notBase64(`${where}.images[${i}]`);
      }
      pngs.push(image);
    }
  }
  const hasText = text !== undefined && text.trim() !== "";
  if (!hasText && (pngs === undefined || pngs.length === 0)) return `${where} has neither text nor images`;
  const turn: Turn = { role };
  if (hasText) turn.text = text;
  if (pngs !== undefined && pngs.length > 0) turn.images = pngs;
  return turn;
}

/** Validates a decoded JSON body. Never throws. */
export function parseTurns(body: unknown): ParseResult {
  const list = Array.isArray(body) ? body : isRecord(body) ? body["turns"] : undefined;
  if (!Array.isArray(list)) return { ok: false, error: 'the body must be {"turns": [...]}' };
  if (list.length === 0) return { ok: false, error: "turns is empty" };
  if (list.length > MAX_TURNS) return { ok: false, error: `more than ${MAX_TURNS} turns` };
  const turns: Turn[] = [];
  for (const [i, value] of list.entries()) {
    const turn = parseTurn(value, i);
    if (typeof turn === "string") return { ok: false, error: turn };
    turns.push(turn);
  }
  if (turns[turns.length - 1]?.role !== "user") return { ok: false, error: "the last turn must be a user turn" };
  return { ok: true, turns };
}

/** The turns as Messages API messages: images first, then the text. */
export function toMessages(turns: Turn[]): Anthropic.Beta.BetaMessageParam[] {
  return turns.map((turn) => {
    const content: Anthropic.Beta.BetaContentBlockParam[] = [];
    for (const data of turn.images ?? []) {
      content.push({ type: "image", source: { type: "base64", media_type: "image/png", data } });
    }
    if (turn.text !== undefined) content.push({ type: "text", text: turn.text });
    return { role: turn.role, content };
  });
}
