// The tablet's event log: one short JSON line per event, appended to
// .local/kobo-events.jsonl so a person or Claude Code's Monitor tool can
// follow it with `tail -F`. Lines never carry image data, only counts.
//
//   {"t":"2026-12-12T15:04:05.123Z","ev":"page","page":1765550645000,"chars":812,"by":"mcp ask"}

import { appendFileSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

export type EventFields = Record<string, string | number | boolean | undefined>;

export interface EventLog {
  write(ev: string, fields?: EventFields): void;
}

/** Longest string value kept in a line; longer ones are cut with "...". */
export const MAX_FIELD_CHARS = 120;

function short(value: string): string {
  const flat = value.replace(/\s+/g, " ");
  return flat.length > MAX_FIELD_CHARS ? `${flat.slice(0, MAX_FIELD_CHARS)}...` : flat;
}

/** One log line, without the newline. Undefined fields are left out. */
export function eventLine(time: Date, ev: string, fields: EventFields = {}): string {
  const out: Record<string, string | number | boolean> = { t: time.toISOString(), ev };
  for (const [key, value] of Object.entries(fields)) {
    if (value === undefined) continue;
    out[key] = typeof value === "string" ? short(value) : value;
  }
  return JSON.stringify(out);
}

/** Appends to `path` (created with its folder). A failed write is reported once on stderr, never thrown. */
export function fileEventLog(path: string, echo?: (line: string) => void): EventLog {
  let warned = false;
  let ready = false;
  return {
    write(ev, fields) {
      const line = eventLine(new Date(), ev, fields);
      echo?.(line);
      try {
        if (!ready) {
          mkdirSync(dirname(path), { recursive: true });
          ready = true;
        }
        appendFileSync(path, `${line}\n`);
      } catch (err) {
        if (!warned) console.error(`bridge: cannot write the event log ${path}: ${(err as Error).message}`);
        warned = true;
      }
    },
  };
}

/** Keeps lines in memory (tests). */
export function memoryEventLog(): EventLog & { lines: string[]; events(): Array<Record<string, unknown>> } {
  const lines: string[] = [];
  return {
    lines,
    write(ev, fields) {
      lines.push(eventLine(new Date(), ev, fields));
    },
    events() {
      return lines.map((l) => JSON.parse(l) as Record<string, unknown>);
    },
  };
}
