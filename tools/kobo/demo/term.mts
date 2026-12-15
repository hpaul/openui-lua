// Draws the Kobo's frames in the terminal with the kitty graphics protocol
// (Rex supports it; iTerm2 inline images and sixel are not used), for
// tools/kobo/mirror.sh --term. Development tooling.
//
// One image id, transmitted again for each changed frame (so it replaces the
// last one in place: no scrolling), as a greyscale PNG scaled down to the
// pane's pixel size, in 4096-byte chunks. The image fills the pane above one
// status line and keeps the Kobo's aspect ratio; a resized pane is redrawn.
// The alternate screen is used, and left (image deleted, cursor shown) by
// close().

import { crc32, deflateSync } from "node:zlib";

const ESC = "\x1b";
const ST = `${ESC}\\`;
const IMAGE_ID = 4711;
const CHUNK = 4096;
/** Deletes the image (kitty graphics, quietly). */
const DELETE_IMAGE = `${ESC}_Ga=d,d=I,i=${IMAGE_ID},q=2${ST}`;
/** Back to the start of the line and clear it (a status line rewritten in place). */
export const CLEAR_LINE = `\r${ESC}[K`;

/** Cell and pane size in pixels, as the terminal reports them (undefined: it did not answer). */
export interface TermGeometry {
  cols: number;
  rows: number;
  cellW: number;
  cellH: number;
  measured: boolean;
}

/** Asks the terminal for its cell size in pixels (CSI 16 t, then CSI 14 t); falls back to a 1:2 guess. */
export async function measure(timeoutMs = 400): Promise<TermGeometry> {
  const cols = process.stdout.columns || 80;
  const rows = process.stdout.rows || 24;
  const fallback: TermGeometry = { cols, rows, cellW: 8, cellH: 16, measured: false };
  if (!process.stdin.isTTY) return fallback;
  const answer = await query(`${ESC}[16t${ESC}[14t`, /\x1b\[6;(\d+);(\d+)t|\x1b\[4;(\d+);(\d+)t/g, 2, timeoutMs);
  let cellW = 0;
  let cellH = 0;
  for (const m of answer) {
    if (m[1] && m[2]) {
      cellH = Number(m[1]);
      cellW = Number(m[2]);
    } else if (m[3] && m[4] && !cellW) {
      cellH = Number(m[3]) / rows;
      cellW = Number(m[4]) / cols;
    }
  }
  if (cellW > 0 && cellH > 0) return { cols, rows, cellW, cellH, measured: true };
  return fallback;
}

/** Writes `ask`, collects matches of `re` from stdin until `want` came or the time is up. */
function query(ask: string, re: RegExp, want: number, timeoutMs: number): Promise<RegExpExecArray[]> {
  return new Promise((resolve) => {
    const stdin = process.stdin;
    const wasRaw = stdin.isRaw;
    const wasFlowing = stdin.readableFlowing === true;
    stdin.setRawMode(true);
    stdin.resume();
    let got = "";
    const found: RegExpExecArray[] = [];
    const finish = () => {
      clearTimeout(timer);
      stdin.off("data", onData);
      stdin.setRawMode(wasRaw);
      if (!wasFlowing) stdin.pause();
      resolve(found);
    };
    const onData = (d: Buffer) => {
      got += d.toString("latin1");
      found.length = 0;
      re.lastIndex = 0;
      for (let m = re.exec(got); m; m = re.exec(got)) found.push(m);
      if (found.length >= want) finish();
    };
    const timer = setTimeout(finish, timeoutMs);
    stdin.on("data", onData);
    process.stdout.write(ask);
  });
}

/** A greyscale 8-bit PNG of `pixels` (w*h bytes). */
export function greyPNG(pixels: Uint8Array, w: number, h: number): Buffer {
  const raw = Buffer.alloc((w + 1) * h);
  for (let y = 0; y < h; y++) {
    raw[y * (w + 1)] = 0; // filter: none
    raw.set(pixels.subarray(y * w, (y + 1) * w), y * (w + 1) + 1);
  }
  const chunk = (type: string, data: Buffer) => {
    const len = Buffer.alloc(4);
    len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type, "latin1"), data]);
    const crc = Buffer.alloc(4);
    crc.writeUInt32BE(crc32(td));
    return Buffer.concat([len, td, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0);
  ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 0; // greyscale
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", ihdr),
    chunk("IDAT", deflateSync(raw, { level: 3 })),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

/** `src` (sw*sh grey) averaged down to dw*dh (box filter); the same buffer when no scaling is needed. */
export function shrink(src: Uint8Array, sw: number, sh: number, dw: number, dh: number): Uint8Array {
  if (dw >= sw && dh >= sh) return src;
  const out = new Uint8Array(dw * dh);
  const xs = new Int32Array(dw + 1);
  for (let x = 0; x <= dw; x++) xs[x] = Math.min(sw, Math.floor((x * sw) / dw));
  for (let y = 0; y < dh; y++) {
    const y0 = Math.floor((y * sh) / dh);
    const y1 = Math.max(y0 + 1, Math.floor(((y + 1) * sh) / dh));
    for (let x = 0; x < dw; x++) {
      const x0 = xs[x] ?? 0;
      const x1 = Math.max(x0 + 1, xs[x + 1] ?? sw);
      let sum = 0;
      for (let yy = y0; yy < y1; yy++) {
        const row = yy * sw;
        for (let xx = x0; xx < x1; xx++) sum += src[row + xx] ?? 0;
      }
      out[y * dw + x] = sum / ((y1 - y0) * (x1 - x0));
    }
  }
  return out;
}

export class KittyView {
  geo: TermGeometry;
  status = "";
  frame: { pixels: Uint8Array; w: number; h: number } | undefined;
  frames = 0;
  busy = false;
  dirty = false;
  layout = { col: 1, cols: 1, rows: 1, pw: 1, ph: 1 };
  closed = false;

  constructor(geo: TermGeometry) {
    this.geo = geo;
    process.stdout.write(`${ESC}[?1049h${ESC}[?25l${ESC}[2J`);
    process.stdout.on("resize", () => void this.resize());
  }

  async resize(): Promise<void> {
    if (this.closed) return;
    this.geo = await measure(300);
    process.stdout.write(`${DELETE_IMAGE}${ESC}[2J`);
    this.place();
    this.dirty = true;
    this.draw();
  }

  /** Where the image goes: the largest box of whole cells above the status line, with the frame's aspect ratio. */
  place(): void {
    const f = this.frame;
    const fw = f?.w ?? 1264;
    const fh = f?.h ?? 1680;
    const { cols, rows, cellW, cellH } = this.geo;
    const availW = cols * cellW;
    const availH = Math.max(1, rows - 1) * cellH;
    const s = Math.min(availW / fw, availH / fh);
    const c = Math.max(1, Math.min(cols, Math.round((fw * s) / cellW)));
    const r = Math.max(1, Math.min(rows - 1, Math.round((fh * s) / cellH)));
    this.layout = {
      col: Math.max(1, Math.floor((cols - c) / 2) + 1),
      cols: c,
      rows: r,
      pw: Math.max(1, Math.round(fw * s)),
      ph: Math.max(1, Math.round(fh * s)),
    };
  }

  show(pixels: Uint8Array, w: number, h: number): void {
    const resized = !this.frame || this.frame.w !== w || this.frame.h !== h;
    this.frame = { pixels, w, h };
    if (resized) this.place();
    this.dirty = true;
    this.draw();
  }

  setStatus(text: string): void {
    this.status = text;
    if (!this.busy && !this.closed) this.writeStatus();
  }

  writeStatus(): void {
    const line = this.status.length > this.geo.cols ? this.status.slice(0, this.geo.cols) : this.status;
    process.stdout.write(`${ESC}[${this.geo.rows};1H${ESC}[2K${line}`);
  }

  /** Sends the newest frame when the terminal took the last one (stdout drained). */
  draw(): void {
    if (this.busy || !this.dirty || !this.frame || this.closed) return;
    this.dirty = false;
    const { pixels, w, h } = this.frame;
    const L = this.layout;
    const png = greyPNG(shrink(pixels, w, h, L.pw, L.ph), Math.min(w, L.pw), Math.min(h, L.ph)).toString("base64");
    let out = `${ESC}[1;${L.col}H`;
    for (let i = 0; i < png.length; i += CHUNK) {
      const more = i + CHUNK < png.length ? 1 : 0;
      const keys = i === 0 ? `a=T,f=100,i=${IMAGE_ID},p=1,q=2,C=1,c=${L.cols},r=${L.rows},m=${more}` : `m=${more}`;
      out += `${ESC}_G${keys};${png.slice(i, i + CHUNK)}${ST}`;
    }
    this.frames++;
    this.busy = true;
    const done = () => {
      this.busy = false;
      this.writeStatus();
      this.draw();
    };
    if (process.stdout.write(out)) setImmediate(done);
    else process.stdout.once("drain", done);
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    process.stdout.write(`${DELETE_IMAGE}${ESC}[?25h${ESC}[?1049l`);
  }
}
