// Page edits (edit_page, and the bridge's Claude answering with an edit) and
// the Ask going to an agent that listens, inside the bridge over real HTTP:
// the claude-code source with the fake `claude` (test/fake-claude.ts), a fake
// tablet that reads /kobo/listen and reports merged pages, and MCP clients.
// The merge itself runs on the tablet (the Lua core, tests/doc.lua); the fake
// tablet here reports a merged text of its own. Run: npm test.

import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import type { Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, beforeEach, describe, it } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { createApp } from "../src/app.ts";
import { ASK_BY, EDIT_FENCE } from "../src/ask.ts";
import { claudeCodeSource } from "../src/claude-code.ts";
import { memoryEventLog } from "../src/events.ts";
import { listenCan, parseAsk, parseOpReport, parsePageReport, parseView } from "../src/kobo.ts";
import { CARD_FULL, CARD_MAX_W, canvasRequest, MarksSplitter, markLines, REQUEST_WAIT_S, requestBody } from "../src/marks.ts";
import { MAX_PAGE_CHARS } from "../src/mcp.ts";
import { MAX_HISTORY, Tablet, type TabletOptions } from "../src/tablet.ts";
import { config, FAKE, inputOf, mcpClient, OWN_CLAUDE_GONE, PNG, proxyTo, readRuns, serve, tabletOptions, text, until } from "./harness.ts";

const PAGE = 'root = Card([head, b])\nhead = CardHeader("Lunch", "Pick one")\nb = Buttons([Button("Yes", Action([@ToAssistant("Yes")]))])';
const PATCH = 'head = CardHeader("Dinner", "Pick one")';
const GRACE = 300;
const PICKUP = 300;

let dir: string;
let logFile: string;
let server: Server;
let base: string;
let tablet: Tablet;
let events: ReturnType<typeof memoryEventLog>;
const env: NodeJS.ProcessEnv = { ...process.env };

function newTablet(extra: Partial<TabletOptions> = {}): Tablet {
  events = memoryEventLog();
  return new Tablet(tabletOptions(events, { agentGraceMs: GRACE, agentPickupMs: PICKUP, ...extra }));
}

before(async () => {
  chmodSync(FAKE, 0o755);
  dir = mkdtempSync(join(tmpdir(), "bridge-edit-test-"));
  logFile = join(dir, "runs.jsonl");
  env["FAKE_CLAUDE_LOG"] = logFile;
  tablet = newTablet();
  const source = claudeCodeSource({ bin: FAKE, model: "claude-test", effort: "low", system: ["S"], cwd: join(dir, "cwd"), env });
  server = createApp(config(), source, proxyTo(() => tablet), { systemPrompt: "S", einkNote: "E" });
  base = await serve(server);
});

after(() => {
  tablet.close();
  server.closeAllConnections();
  server.close();
  rmSync(dir, { recursive: true, force: true });
});

beforeEach(() => {
  tablet.close();
  tablet = newTablet();
  env["FAKE_CLAUDE_MODE"] = "ok";
  env["FAKE_CLAUDE_DELAY_MS"] = "20";
  delete env["FAKE_CLAUDE_TEXT"];
  delete env["FAKE_CLAUDE_CHUNK"];
});

// -- Helpers --------------------------------------------------------------------------

interface Got {
  id: string;
  kind: string | null;
  edit: string | null;
  text: string;
  /** A canvas op (phase P6): X-OpenUI-Op, -Card; a page's X-OpenUI-Place, -Layout. */
  op?: string | null;
  card?: string | null;
  place?: string | null;
  layout?: string | null;
}

/** One /kobo/listen, read to the end. `can`: what the tablet takes beyond pages and edits (the canvas app). */
async function listenOnce(have: string, can = ""): Promise<Got> {
  const res = await fetch(`${base}/kobo/listen?have=${encodeURIComponent(have)}${can ? `&can=${can}` : ""}`);
  const text = await res.text();
  const h = (name: string) => res.headers.get(name);
  return {
    id: h("x-openui-page") ?? "",
    kind: h("x-openui-kind"),
    edit: h("x-openui-edit"),
    text,
    op: h("x-openui-op"),
    card: h("x-openui-card"),
    place: h("x-openui-place"),
    layout: h("x-openui-layout"),
  };
}

/**
 * One /kobo/listen with each piece as it arrives, and whether Claude's answer had ended then (its "answer" log
 * line). `cutAfter` drops the request after that many pieces, as a tablet that loses Wi-Fi.
 */
async function listenPieces(have: string, cutAfter?: number) {
  const ac = new AbortController();
  const t0 = performance.now();
  const res = await fetch(`${base}/kobo/listen?have=${encodeURIComponent(have)}`, { signal: ac.signal });
  const head = { id: res.headers.get("x-openui-page") ?? "", kind: res.headers.get("x-openui-kind"), edit: res.headers.get("x-openui-edit") };
  const reader = res.body!.getReader();
  const decoder = new TextDecoder();
  const pieces: Array<{ text: string; at: number; ended: boolean }> = [];
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    const ended = events.events().some((x) => x["ev"] === "answer");
    pieces.push({ text: decoder.decode(value, { stream: true }), at: performance.now() - t0, ended });
    if (cutAfter !== undefined && pieces.length >= cutAfter) {
      ac.abort();
      break;
    }
  }
  return { ...head, pieces, text: pieces.map((p) => p.text).join("") };
}

/**
 * A tablet that listens in a loop and applies each edit by reporting `merge(old, patch)` back. With `can` (the
 * canvas app), canvas ops go to `onOp`, which by default draws every mark line as m1, m2, ... and reports it.
 */
class FakeKobo {
  have = "";
  got: Got[] = [];
  texts = new Map<string, string>();
  running = true;
  done: Promise<void>;
  can: string;
  merge: (old: string, patch: string) => string = (old, patch) => `${old}\n# merged: ${patch}`;
  onOp: (g: Got) => Promise<void> = (g) => this.reportOp(g);
  /** What the user taps on a request's banner (clear, remove); undefined: the tablet reports nothing. */
  tap: "yes" | "no" | "timeout" | undefined = "yes";
  constructor(have = "", can = "") {
    this.have = have;
    this.can = can;
    this.done = this.loop();
  }
  /** The default canvas: each mark line becomes a mark; a move puts the card at 10,20; a view has one card. */
  async reportOp(g: Got) {
    if (g.op === "marks") {
      const marks = g.text
        .split("\n")
        .filter((l) => l.includes('"kind"'))
        .map((l, i) => ({ id: `m${i + 1}`, kind: (JSON.parse(l) as { kind: string }).kind, box: { x: 1, y: 2, w: 3, h: 4 } }));
      await post("/kobo/page", { page: g.card, kind: "blank", change: "marked", ink: true, removed: [], op: g.id, marks, errors: [] });
    } else if (g.op === "move") {
      await post("/kobo/page", { page: g.card, kind: "blank", change: "moved", ink: true, removed: [], op: g.id, card: { x: 10, y: 20, w: 300, h: 100 } });
    } else if (g.op === "clear" || g.op === "remove") {
      if (this.tap === undefined) return;
      const body = JSON.parse(g.text) as { cards?: string[] };
      const yes = g.op === "clear" ? "cleared" : "removed";
      const choice = this.tap === "yes" ? yes : this.tap === "no" ? "kept" : "timeout";
      // The fake canvas refuses cards whose id starts with "kobo" (the user's writing).
      const cards = body.cards ?? [];
      const mine = cards.filter((c) => !c.startsWith("kobo"));
      const refused = cards.filter((c) => c.startsWith("kobo")).map((id) => ({ id, why: "the user's writing" }));
      await post("/kobo/op", {
        op: g.id,
        choice: g.op === "remove" && mine.length === 0 ? "refused" : choice,
        removed: choice === "removed" ? mine : undefined,
        refused,
      });
    } else if (g.op === "pan") {
      await post("/kobo/op", { op: g.id, view: { x: 100, y: 200, w: 1264, h: 1504 } });
    } else if (g.op === "view") {
      await post("/kobo/view", {
        op: g.id,
        view: { x: 0, y: 0, w: 1264, h: 1504 },
        png: PNG,
        somPng: PNG,
        cards: [{ id: [...this.texts.keys()][0] ?? "c1", number: 1, box: { x: 10, y: 20, w: 300, h: 100 }, kind: "blank", words: [{ id: "w1", line: "l1", box: { x: 1, y: 2, w: 3, h: 4 } }] }],
      });
    }
  }
  private async loop() {
    while (this.running) {
      try {
        const g = await listenOnce(this.have, this.can);
        if (g.id === "none") continue;
        this.got.push(g);
        if (g.op) {
          await this.onOp(g);
        } else if (g.edit) {
          const merged = this.merge(this.texts.get(g.edit) ?? "", g.text);
          this.texts.set(g.edit, merged);
          await post("/kobo/page", { page: g.edit, kind: "claude", change: "edit", ink: false, removed: [], edit: g.id, text: merged });
        } else {
          this.texts.set(g.id, g.text);
        }
        this.have = g.id;
      } catch {
        await sleep(20);
      }
    }
  }
  async stop() {
    this.running = false;
    tablet.close();
    await this.done;
  }
}

async function post(path: string, body: unknown): Promise<Response> {
  const res = await fetch(`${base}${path}`, { method: "POST", body: JSON.stringify(body) });
  await res.clone().text();
  return res;
}

const mcp = () => mcpClient(base);
const runs = () => readRuns<{ argv: string[]; input: string }>(logFile);

/** The last text the fake claude got in its last run (the note after the page). */
function lastNote(): string {
  return inputOf(runs().at(-1)!).at(-1)?.text ?? "";
}

function parsePageReportOk(body: unknown) {
  const r = parsePageReport(body);
  assert.ok(r.ok);
  return r.value;
}

function askBody(page: string, extra: Record<string, unknown> = {}) {
  return { page, kind: "claude", change: "ask", number: 1, count: 1, ink: true, removed: [], formState: { n: 1 }, png: PNG, ...extra };
}

// -- edit_page --------------------------------------------------------------------------

describe("edit_page", () => {
  it("sends the patch to the tablet after the page, and the merged text it reports becomes the page's text", async () => {
    const kobo = new FakeKobo();
    const client = await mcp();
    assert.match(text(await client.callTool({ name: "show", arguments: { openui: PAGE } })), /^Shown: page 1/);
    const r = (await client.callTool({ name: "edit_page", arguments: { patch: PATCH } })) as CallToolResult;
    assert.equal(r.isError, undefined, text(r));
    assert.match(text(r), /^Edited page 1 \(\S+\): the tablet merged the patch/);
    const page = tablet.pages[0]!;
    assert.equal(page.text, `${PAGE}\n# merged: ${PATCH}`, "the merged text the tablet reported");
    assert.equal(page.edits, 1);
    assert.deepEqual(page.pending, []);
    const edit = kobo.got[1]!;
    assert.equal(edit.edit, page.id, "X-OpenUI-Edit names the page");
    assert.notEqual(edit.id, page.id, "the edit has its own id");
    assert.equal(edit.kind, "agent");
    assert.equal(edit.text, PATCH, "the patch, whole");
    const read = text(await client.callTool({ name: "read_page", arguments: { page: 1 } }));
    assert.match(read, /Edited 1 time/);
    assert.ok(read.includes(`# merged: ${PATCH}`));
    const evs = events.events();
    const e = evs.find((x) => x["ev"] === "edit");
    assert.deepEqual([e?.["page"], e?.["chars"], e?.["by"], e?.["n"]], [page.id, PATCH.length, "mcp edit", 1]);
    assert.ok(evs.some((x) => x["ev"] === "delivered" && x["edit"] === edit.id));
    assert.ok(evs.some((x) => x["ev"] === "edited" && x["page"] === page.id));
    await client.close();
    await kobo.stop();
  });

  it("works offline: the edit waits, and pages and edits come on connect in order", async () => {
    const client = await mcp();
    const a = text(await client.callTool({ name: "show", arguments: { openui: PAGE } }));
    assert.match(a, /No tablet took the page/);
    const e = (await client.callTool({ name: "edit_page", arguments: { page: 1, patch: PATCH } })) as CallToolResult;
    assert.equal(e.isError, true);
    assert.match(text(e), /No tablet took the edit .* kept and applied when the tablet connects, in order/);
    const pageB = 'root = Card([TextContent("B")])';
    await client.callTool({ name: "show", arguments: { openui: pageB } });
    const read = text(await client.callTool({ name: "read_page", arguments: { page: 1 } }));
    assert.ok(read.includes(PAGE) && read.includes(`An edit (`) && read.includes(PATCH), "the patch waits, the text is from before it");
    assert.match(text(await client.callTool({ name: "list_pages", arguments: {} })), /1 edit on the way/);
    const kobo = new FakeKobo("old-1");
    await until(() => kobo.got.length === 3);
    assert.deepEqual(
      kobo.got.map((g) => (g.edit ? `edit of ${g.edit}` : g.text)),
      [PAGE, `edit of ${tablet.pages[0]!.id}`, pageB],
      "the page, its edit, then the newer page",
    );
    await until(() => tablet.pages[0]!.edits === 1);
    await client.close();
    await kobo.stop();
  });

  it("refuses an empty or too long patch and an unknown page; a blank page can be edited", async () => {
    const client = await mcp();
    let r = (await client.callTool({ name: "edit_page", arguments: { patch: PATCH } })) as CallToolResult;
    assert.equal(r.isError, true);
    assert.match(text(r), /no pages yet/);
    tablet.setPage(PAGE, "mcp show");
    r = (await client.callTool({ name: "edit_page", arguments: { patch: "  " } })) as CallToolResult;
    assert.match(text(r), /patch is empty/);
    r = (await client.callTool({ name: "edit_page", arguments: { patch: "x".repeat(MAX_PAGE_CHARS + 1) } })) as CallToolResult;
    assert.match(text(r), /limit is 20000/);
    r = (await client.callTool({ name: "edit_page", arguments: { page: 7, patch: PATCH } })) as CallToolResult;
    assert.match(text(r), /No page 7/);
    assert.equal(events.events().filter((x) => x["ev"] === "edit").length, 0);
    // The user's blank page, the default (last) page.
    await post("/kobo/page", { page: "kobo-2", kind: "blank", change: "blank", ink: true, number: 2, count: 2 });
    const kobo = new FakeKobo(tablet.pages[0]!.id);
    kobo.merge = (_old, patch) => patch;
    const done = (await client.callTool({ name: "edit_page", arguments: { patch: 'root = Card([TextContent("Hi")])' } })) as CallToolResult;
    assert.match(text(done), /^Edited page 2 \(kobo-2\)/);
    assert.equal(tablet.record("kobo-2")?.text, 'root = Card([TextContent("Hi")])');
    assert.equal(tablet.isAnswerPage("kobo-2"), false, "an agent's edit keeps the page the agent's");
    await client.close();
    await kobo.stop();
  });

  it("an edit the tablet refuses is reported", async () => {
    const kobo = new FakeKobo();
    tablet.setPage(PAGE, "mcp show");
    await until(() => kobo.got.length === 1);
    kobo.running = false; // answer the next listen by hand
    const client = await mcp();
    const pending = client.callTool({ name: "edit_page", arguments: { patch: PATCH } });
    await kobo.done;
    await until(() => events.events().some((x) => x["ev"] === "edit"));
    const g = await listenOnce(kobo.have);
    assert.ok(g.edit);
    await post("/kobo/page", { page: g.edit, kind: "claude", change: "edit", ink: false, edit: g.id, editError: "the merged page is too large" });
    void listenOnce(g.id).catch(() => {});
    const r = (await pending) as CallToolResult;
    assert.equal(r.isError, true);
    assert.match(text(r), /did not apply the edit .*too large/);
    assert.ok(events.events().some((x) => x["ev"] === "edit-error"));
    await client.close();
    await kobo.stop();
  });

  it("parses the edit fields of a page report and the field ink of an ask", () => {
    const r = parsePageReport({ page: "p", edit: "k-e1", text: "root = Card([])", editError: "" });
    assert.ok(r.ok);
    assert.deepEqual(r.ok && [r.value.edit, r.value.text, r.value.editError], ["k-e1", "root = Card([])", undefined]);
    assert.equal(parsePageReport({ page: "p", edit: "k-e1", text: "x".repeat(200_001) }).ok, false);
    const a = parseAsk({ page: "p", png: PNG, fieldInk: [{ id: 3, name: "notes", png: PNG }] });
    assert.ok(a.ok && a.value.fieldInk?.[0]?.name === "notes");
    assert.equal(parseAsk({ page: "p", fieldInk: [{ png: "data:x" }] }).ok, false);
  });

  it("an agent's edit is paced like a page, and edit_page waits for the stream", async () => {
    tablet.close();
    tablet = newTablet({ cps: 2000, chunk: 20 });
    const page = tablet.setPage(PAGE, "mcp show");
    assert.equal((await listenOnce("")).id, page.id);
    const client = await mcp();
    const patch = `root = Card([head, b, more])\nmore = TextContent("${"slow ".repeat(70)}")`;
    const pending = client.callTool({ name: "edit_page", arguments: { page: 1, patch } });
    await until(() => events.events().some((x) => x["ev"] === "edit"));
    const g = await listenPieces(page.id);
    assert.equal(g.edit, page.id);
    assert.equal(g.kind, "agent");
    assert.equal(g.text, patch);
    assert.ok(g.pieces.length >= 5, `${g.pieces.length} pieces`);
    const minMs = (Array.from(patch).length / 2000) * 1000;
    assert.ok(g.pieces.at(-1)!.at - g.pieces[0]!.at >= minMs * 0.6, `paced over ${minMs} ms`);
    await post("/kobo/page", { page: page.id, kind: "claude", change: "edit", ink: false, removed: [], edit: g.id, text: "merged" });
    void listenOnce(g.id).catch(() => {});
    assert.match(text(await pending), /^Edited page 1 /);
    await client.close();
  });
});

// -- The bridge's Claude answering with an edit --------------------------------------------

describe("the bridge's Claude answers on the page", { skip: OWN_CLAUDE_GONE }, () => {
  it("an answer that starts with the openui-edit fence is an edit of the asked page, streamed to the tablet", async () => {
    const file = join(dir, "edit.oui");
    const patch = `${EDIT_FENCE}\nroot = Card([head, b, reply])\nreply = TextContent("Fish today")\n\`\`\`\n`;
    writeFileSync(file, patch);
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_CHUNK"] = "5";
    tablet.setPage(PAGE, "mcp show");
    const id = tablet.page!.id;
    const kobo = new FakeKobo(id);
    const res = await post("/kobo/ask", askBody(id));
    assert.equal(res.status, 200);
    assert.equal(await res.text(), `edit ${id}\n`, "the reply says Claude edits the page");
    await until(() => tablet.asks[0]?.done === true);
    await until(() => kobo.got.length === 1);
    const g = kobo.got[0]!;
    assert.equal(g.edit, id);
    assert.equal(g.kind, "answer");
    assert.equal(g.text, patch, "the whole patch, as Claude wrote it");
    assert.equal(tablet.pages.length, 1, "no new page");
    assert.equal(tablet.asks[0]?.answerText, patch, "the conversation keeps the patch");
    assert.equal(tablet.conversation().at(-1)?.text, patch);
    await until(() => tablet.pages[0]!.edits === 1);
    // The asked page's program went to Claude with the image (edit mode sends the current program).
    assert.ok(lastNote().includes(`current OpenUI program:\n\`\`\`openui\n${PAGE}`));
    const ev = events.events();
    assert.ok(ev.some((x) => x["ev"] === "answer" && x["edit"] !== undefined));
    assert.equal(ev.find((x) => x["ev"] === "ask")?.["to"], "background");
    await kobo.stop();
  });

  it("the edit streams while Claude writes it; a tablet that reconnects gets the text so far, then the rest", async () => {
    const file = join(dir, "live.oui");
    const patch = `${EDIT_FENCE}\nroot = Card([head, b, reply])\nreply = TextContent("Fish today, and soup")\n\`\`\`\n`;
    writeFileSync(file, patch);
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_CHUNK"] = "12";
    env["FAKE_CLAUDE_DELAY_MS"] = "60";
    tablet.setPage(PAGE, "mcp show");
    const id = tablet.page!.id;
    const res = await post("/kobo/ask", askBody(id, { auto: true }));
    assert.equal(await res.text(), `edit ${id}\n`);
    // The tablet loses the first listen after one piece, then listens again with the same `have`.
    const cut = await listenPieces(id, 1);
    assert.equal(cut.edit, id);
    const g = await listenPieces(id);
    assert.equal(g.edit, id, "X-OpenUI-Edit names the asked page");
    assert.equal(g.kind, "answer");
    assert.notEqual(g.id, id, "the edit has its own id");
    assert.equal(g.text, patch, "the whole patch, fence included");
    assert.ok(g.pieces[0]!.text.startsWith(cut.text), "first the text so far");
    const early = g.pieces.filter((p) => !p.ended);
    assert.ok(early.length >= 2, `${early.length} pieces came before Claude ended`);
    await until(() => tablet.asks[0]?.done === true);
    assert.equal(tablet.asks[0]?.answerText, patch);
    assert.equal(events.events().find((x) => x["ev"] === "edit")?.["live"], true);
    // The next listen is the receipt.
    await listenOnce(g.id);
    assert.ok(events.events().some((x) => x["ev"] === "delivered" && x["edit"] === g.id));
  });

  it("a turn cancelled mid-edit ends the edit with what was written", async () => {
    env["FAKE_CLAUDE_MODE"] = "hang";
    const file = join(dir, "hang.oui");
    writeFileSync(file, `${EDIT_FENCE}\nroot = Card([head, b, reply])\nreply = TextContent("x")\n\`\`\``);
    env["FAKE_CLAUDE_TEXT"] = file;
    // The first delta holds the fence and opens the edit; then Claude hangs.
    env["FAKE_CLAUDE_CHUNK"] = "30";
    tablet.setPage(PAGE, "mcp show");
    const id = tablet.page!.id;
    const res = await post("/kobo/ask", askBody(id));
    assert.equal(await res.text(), `edit ${id}\n`);
    const listening = listenPieces(id);
    await sleep(100);
    tablet.setPage('root = Card([TextContent("from an agent")])', "mcp show");
    const g = await listening;
    assert.equal(g.edit, id);
    assert.equal(g.text, readFileSync(file, "utf8").slice(0, 30), "what Claude wrote so far, then the end");
    await until(() => events.events().some((x) => x["ev"] === "ask-error"));
    const err = events.events().find((x) => x["ev"] === "ask-error");
    assert.equal(err?.["edit"], "cut");
    assert.match(String(err?.["message"]), /cancelled: a newer page came/);
  });

  it("an edit of a blank page makes it Claude's answer page; a plain answer is still a new page", async () => {
    const file = join(dir, "blank.oui");
    writeFileSync(file, `  ${EDIT_FENCE}\nroot = Card([t])\nt = TextContent("Yes")\n\`\`\``);
    env["FAKE_CLAUDE_TEXT"] = file;
    const res = await post("/kobo/ask", askBody("kobo-1", { kind: "blank" }));
    assert.equal(await res.text(), "edit kobo-1\n");
    await until(() => tablet.asks[0]?.done === true);
    assert.equal(tablet.isAnswerPage("kobo-1"), true, "presses on it go to the bridge's Claude");
    assert.match(lastNote(), /blank page\): an edit of it is your whole reply/);
    delete env["FAKE_CLAUDE_TEXT"];
    const again = await post("/kobo/ask", askBody("kobo-1", { kind: "blank" }));
    assert.match(await again.text(), /^page \S+\n$/);
    await until(() => tablet.asks[1]?.done === true);
  });

  it("a patch that grows over the limit stops the turn; the edit ends with what was written", async () => {
    const file = join(dir, "big.oui");
    writeFileSync(file, `${EDIT_FENCE}\n${"x".repeat(MAX_PAGE_CHARS + 10)}\n\`\`\``);
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_CHUNK"] = "4000";
    tablet.setPage(PAGE, "mcp show");
    const res = await post("/kobo/ask", askBody(tablet.page!.id));
    assert.match(await res.text(), /^edit /);
    await until(() => events.events().some((x) => x["ev"] === "ask-error"));
    const err = events.events().find((x) => x["ev"] === "ask-error");
    assert.match(String(err?.["message"]), /limit is 20000/);
    assert.equal(err?.["edit"], "cut");
    const e = tablet.pages[0]!.pending?.[0];
    assert.ok(e, "the edit is on its way to the tablet");
    assert.notEqual(e.live, true, "the edit ended");
    assert.ok(Array.from(e.text).length <= MAX_PAGE_CHARS, "no more than the limit");
    assert.ok(e.text.startsWith(EDIT_FENCE));
    assert.equal(tablet.asks[0]?.done, false, "a cut answer is not part of the conversation");
  });
});

// -- Ask goes to the agent that listens ---------------------------------------------------------

describe("Ask goes to the agent that listens", () => {
  it("while wait_for_action waits, an Ask is its result: type ask, the page, the images; Claude does not run", async () => {
    tablet.setPage(PAGE, "mcp ask");
    const id = tablet.page!.id;
    const client = await mcp();
    const waiting = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await until(() => tablet.agentListening);
    await sleep(50);
    const before = runs().length;
    const res = await post("/kobo/ask", askBody(id, { fieldInk: [{ id: 4, name: "notes", png: PNG }] }));
    assert.equal(await res.text(), "agent\n");
    const r = (await waiting) as CallToolResult;
    const t = text(r);
    assert.match(t, /The user asked from page 1 \(/);
    assert.match(t, /edit_page\(page=1, patch\) appending your reply/);
    assert.match(t, /"type": "ask"/);
    assert.match(t, /"n": 1/);
    assert.ok(t.includes(PAGE), "the page's program comes with it");
    assert.equal(r.content.filter((c) => c.type === "image").length, 2, "the field's ink, then the page");
    assert.equal(runs().length, before, "the bridge's Claude did not run");
    const ev = events.events().find((x) => x["ev"] === "ask");
    assert.equal(ev?.["to"], "agent");
    assert.ok(tablet.record(id)?.askedAt);
    await client.close();
  });

  it("an auto ask with space: the agent's ask text says where the answer goes and how much fits; the log says auto and lines", async () => {
    tablet.setPage(PAGE, "mcp ask");
    const id = tablet.page!.id;
    const client = await mcp();
    const waiting = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await until(() => tablet.agentListening);
    await sleep(50);
    const res = await post("/kobo/ask", askBody(id, { auto: true, change: "ink", space: { lines: 7, px: 240 } }));
    assert.equal(await res.text(), "agent\n");
    const t = text(await waiting);
    assert.match(t, /The user wrote by hand on page 1 \(\S+\) and lifted the pen, so the tablet sent the page by itself \(no button\)/);
    assert.ok(t.includes("Your answer appears directly under the user's handwriting on this page; their writing is in the image."));
    assert.ok(t.includes("About 7 short lines fit below the user's writing (240 px at this page's type size)"), t);
    assert.match(t, /never restate their question/);
    assert.match(t, /"auto": true/);
    const ev = events.events().find((x) => x["ev"] === "ask");
    assert.deepEqual([ev?.["to"], ev?.["auto"], ev?.["lines"]], ["agent", true, 7]);
    await client.close();
  });

  it("an underlined ask that replaces an answer reaches wait_for_action as an ask, with the page to rewrite", async () => {
    tablet.setPage(PAGE, "mcp ask");
    const old = tablet.page!.id;
    const client = await mcp();
    const waiting = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await until(() => tablet.agentListening);
    await sleep(50);
    const body = askBody("kobo-8", { kind: "blank", auto: true, underline: true, replace: old, canvas: true, change: "ink" });
    const res = await post("/kobo/ask", body);
    assert.equal(await res.text(), "agent\n");
    const t = text(await waiting);
    assert.match(t, /"type": "ask"/);
    assert.match(t, /The user underlined what they wrote on page \d+ \(kobo-8\)/);
    assert.ok(t.includes(`This replaces your earlier answer on page 1 (${old})`), t);
    assert.match(t, /edit_page\(page=1, patch\) with the whole answer again: re-declare root with all its parts/);
    assert.match(t, /"underline": true/);
    assert.ok(t.includes(`"replace": "${old}"`), t);
    const ev = events.events().find((x) => x["ev"] === "ask");
    assert.deepEqual([ev?.["to"], ev?.["underline"], ev?.["replace"]], ["agent", true, old]);
    await client.close();
  });

  it("an agent that loops: an Ask between its calls waits for the next call", async () => {
    tablet.setPage(PAGE, "mcp ask");
    const client = await mcp();
    await client.callTool({ name: "wait_for_action", arguments: { timeout_s: 1 } }); // times out: listening for GRACE ms more
    assert.equal(tablet.agentListening, true);
    const asking = post("/kobo/ask", askBody("kobo-5", { kind: "blank" }));
    await sleep(100);
    const r = text(await client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } }));
    assert.match(r, /asked from page \d+ \(kobo-5\), a blank page they wrote on/);
    assert.match(r, /whole reply as the patch/);
    assert.equal(await (await asking).text(), "agent\n");
    await client.close();
  });

  it("no agent call within the pickup time: the bridge's Claude answers after all", { skip: OWN_CLAUDE_GONE }, async () => {
    tablet.setPage(PAGE, "mcp ask");
    const client = await mcp();
    await client.callTool({ name: "wait_for_action", arguments: { timeout_s: 1 } });
    const t0 = performance.now();
    const res = await post("/kobo/ask", askBody("kobo-6", { kind: "blank" }));
    assert.match(await res.text(), /^page \S+\n$/);
    assert.ok(performance.now() - t0 >= PICKUP * 0.9, "it waited for the agent first");
    await until(() => tablet.asks[0]?.done === true);
    assert.equal(events.events().find((x) => x["ev"] === "ask")?.["to"], "background");
    await client.close();
  });

  it("nobody listening: the bridge's Claude answers at once", { skip: OWN_CLAUDE_GONE }, async () => {
    const t0 = performance.now();
    const res = await post("/kobo/ask", askBody("kobo-7", { kind: "blank" }));
    assert.match(await res.text(), /^page /);
    assert.ok(performance.now() - t0 < PICKUP, "no wait");
    assert.equal(tablet.agentListening, false);
    await until(() => tablet.asks[0]?.done === true);
  });

  it("a press on an answer page goes to the listening agent; a press on its own page as before", async () => {
    // An answer page of the bridge's Claude first (from an earlier version: it no longer answers asks).
    const live = tablet.openPage(ASK_BY, undefined, { answers: "kobo-1" });
    live.append(PAGE);
    live.end();
    const answer = live.page.id;
    const client = await mcp();
    const waiting = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await until(() => tablet.agentListening);
    await sleep(50);
    const press = await post("/kobo/action", {
      page: answer,
      type: "continue_conversation",
      humanFriendlyMessage: "Tell me more",
      params: {},
      formState: {},
      ink: [],
      pagePng: PNG,
    });
    assert.equal(press.status, 200);
    const t = text(await waiting);
    assert.match(t, /The user pressed "Tell me more" \(continue_conversation\) on page 1 \(/);
    assert.match(t, /because you are listening/);
    assert.equal(tablet.asks.length, 0, "no turn for the bridge's Claude");
    // The agent's own page: a press is an ordinary action.
    const own = tablet.setPage(PAGE, "mcp ask");
    const w2 = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await sleep(50);
    await post("/kobo/action", { page: own.id, type: "continue_conversation", humanFriendlyMessage: "Yes", formState: {}, ink: [] });
    assert.match(text(await w2), /The user acted on page 2 \(\S+\): continue_conversation "Yes"/);
    assert.ok(tablet.asks.every((a) => a.page !== own.id));
    await client.close();
    assert.equal(ASK_BY, "claude ask");
  });
});

// -- The tablet moves an answer's overflow to a continuation page -----------------------------------

describe("continuation pages", () => {
  const REST = 'root = Card([t])\nt = TextContent("the rest")';

  it("a continuation of an answer page is an answer page, right after it; a split report updates the program", async () => {
    const answer = tablet.openPage(ASK_BY, undefined, { answers: "u-1" });
    answer.append(PAGE);
    answer.end();
    const agent = tablet.setPage(PAGE, "mcp show");
    const res = await post("/kobo/page", {
      page: "kobo-c1",
      kind: "claude",
      change: "continued",
      continues: answer.page.id,
      text: REST,
      number: 2,
      count: 3,
      ink: false,
    });
    assert.equal(res.status, 200);
    const cont = tablet.record("kobo-c1")!;
    assert.deepEqual(
      [cont.continues, cont.by, cont.answers, cont.text, cont.textKnown, cont.kind],
      [answer.page.id, ASK_BY, "u-1", REST, true, "claude"],
    );
    assert.deepEqual(tablet.pages.map((p) => p.id), [answer.page.id, "kobo-c1", agent.id], "right after the page it continues");
    assert.equal(tablet.isAnswerPage("kobo-c1"), true, "presses there go to the bridge's Claude");
    const split = 'root = Card([h])\nh = CardHeader("Olá")';
    await post("/kobo/page", { page: answer.page.id, kind: "claude", change: "split", text: split, ink: true });
    assert.equal(tablet.record(answer.page.id)?.text, split);
    assert.equal(tablet.record(answer.page.id)?.edits, undefined, "a split is not an edit");
    const client = await mcp();
    assert.match(text(await client.callTool({ name: "list_pages", arguments: {} })), /2\. kobo-c1 .*continues page 1 \(/);
    assert.match(text(await client.callTool({ name: "read_page", arguments: { page: "kobo-c1" } })), /It continues page 1 \(\S+\): the tablet moved the rest/);
    await client.close();
  });

  it("a continuation of a blank page Claude answered on is an answer page; one of an agent's page is not", async () => {
    await post("/kobo/page", { page: "kobo-b", kind: "blank", change: "blank", ink: true });
    tablet.queueEdit(tablet.record("kobo-b")!, "root = Card([])", ASK_BY, true);
    await post("/kobo/page", { page: "kobo-b2", kind: "claude", change: "continued", continues: "kobo-b", text: REST, ink: false });
    assert.equal(tablet.isAnswerPage("kobo-b2"), true);
    const agent = tablet.setPage(PAGE, "mcp show");
    await post("/kobo/page", { page: "kobo-a2", kind: "claude", change: "continued", continues: agent.id, text: REST, ink: false });
    assert.equal(tablet.isAnswerPage("kobo-a2"), false);
    assert.equal(tablet.record("kobo-a2")?.by, "mcp show");
  });

  it("parses auto, space, continues and a text without an edit", () => {
    const a = parseAsk({ page: "p", png: PNG, auto: true, space: { lines: 500, px: 240.7, width: -3 } });
    assert.ok(a.ok);
    assert.deepEqual(a.ok && [a.value.auto, a.value.space], [true, { lines: 200, px: 240 }]);
    assert.equal(a.ok && a.value.canvas, undefined);
    const cv = parseAsk({ page: "p", png: PNG, canvas: true });
    assert.equal(cv.ok && cv.value.canvas, true);
    const cn = parseAsk({ page: "p", png: PNG, canvas: "yes" });
    assert.equal(cn.ok && cn.value.canvas, undefined);
    const b = parseAsk({ page: "p", png: PNG, auto: "yes", space: { lines: "7", px: 10 } });
    assert.ok(b.ok);
    assert.deepEqual(b.ok && [b.value.auto, b.value.space], [undefined, undefined]);
    const c = parsePageReport({ page: "p", change: "split", text: "root = Card([])" });
    assert.deepEqual(c.ok && [c.value.text, c.value.edit, c.value.continues], ["root = Card([])", undefined, undefined]);
    const d = parsePageReport({ page: "p", continues: "p", text: "x" });
    assert.equal(d.ok && d.value.continues, undefined, "a page does not continue itself");
    assert.equal(parsePageReport({ page: "p", continues: "q", text: "x".repeat(200_001) }).ok, false);
  });
});

// -- The canvas (phase P6): marks, moves, views, places -------------------------------------

const CAN = "marks,move,view,place";

describe("canvas tools", () => {
  it("annotate sends openui-marks lines to a canvas tablet and returns the marks it drew", async () => {
    const kobo = new FakeKobo("", CAN);
    const client = await mcp();
    assert.match(text(await client.callTool({ name: "show", arguments: { openui: PAGE } })), /^Shown: page 1/);
    const r = (await client.callTool({
      name: "annotate",
      arguments: { page: 1, marks: [{ kind: "underline", target: "w1" }, { kind: "note", target: "w2-w3", text: "  The \n cat " }] },
    })) as CallToolResult;
    assert.equal(r.isError, undefined, text(r));
    assert.match(text(r), /^Marked on page 1 .*m1 underline at 1,2 3x4; m2 note/);
    const g = kobo.got.find((x) => x.op === "marks")!;
    assert.equal(g.card, tablet.pages[0]!.id, "X-OpenUI-Card names the card");
    assert.equal(g.kind, "agent");
    assert.equal(g.text, '{"kind":"underline","target":"w1"}\n{"kind":"note","target":"w2-w3","text":"The cat"}\n');
    assert.deepEqual(tablet.pages[0]!.marks?.map((m) => m.id), ["m1", "m2"], "the card's marks, from the report");
    const rm = text(await client.callTool({ name: "remove_mark", arguments: { page: 1, ids: ["m1"] } }));
    assert.match(rm, /^Removed on page 1/);
    assert.equal(kobo.got.filter((x) => x.op === "marks").at(-1)!.text, '{"remove":["m1"]}\n');
    await client.callTool({ name: "remove_mark", arguments: { page: 1, all: true } });
    assert.equal(kobo.got.filter((x) => x.op === "marks").at(-1)!.text, '{"clear":true}\n');
    await client.close();
    await kobo.stop();
  });

  it("canvas ops are refused for a paper tablet and never sent to it", async () => {
    const kobo = new FakeKobo();
    const client = await mcp();
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    const r = (await client.callTool({ name: "annotate", arguments: { page: 1, marks: [{ kind: "tick", target: "card" }] } })) as CallToolResult;
    assert.equal(r.isError, true);
    assert.match(text(r), /does not take this: it works on the OpenUI canvas/);
    const v = (await client.callTool({ name: "view_canvas", arguments: {} })) as CallToolResult;
    assert.equal(v.isError, true);
    assert.ok(kobo.got.every((x) => !x.op), "no op went to the paper tablet");
    const shown = text(await client.callTool({ name: "show", arguments: { openui: PAGE, place: { x: 10, y: 20 } } }));
    assert.match(shown, /not on the canvas, so place and layout were ignored/);
    await client.close();
    await kobo.stop();
  });

  it("an op queued for a tablet that turns out to be paper is dropped at its listen", async () => {
    tablet.queueOp("marks", "p1", '{"kind":"tick","target":"card"}\n', "test", false);
    const g = await listenOnce("");
    assert.equal(g.id, "none", "the paper tablet gets nothing");
    assert.ok(events.events().some((x) => x["ev"] === "op-dropped"));
  });

  it("an op pushed out of a long queue returns at once with why, not after a time-out", async () => {
    const run = tablet.runOp("marks", "p1", '{"kind":"tick","target":"card"}\n', "test");
    for (let i = 0; i <= MAX_HISTORY; i++) tablet.setPage(`root = Card([])\n# ${i}`, "test");
    const r = await run;
    assert.equal(r.ok, true);
    assert.match(String(r.ok && r.outcome?.error), /newer deliveries took its place/);
  });

  it("annotate checks the marks before anything is sent", async () => {
    const client = await mcp();
    tablet.setPage(PAGE, "mcp show");
    const long = (await client.callTool({
      name: "annotate",
      arguments: { page: 1, marks: [{ kind: "note", target: "w1", text: "x".repeat(81) }] },
    })) as CallToolResult;
    assert.equal(long.isError, true);
    assert.match(text(long), /81 characters; at most 80/);
    const onInk = (await client.callTool({ name: "annotate", arguments: { page: 1, marks: [{ kind: "circle", target: "w1", text: "no" }] } })) as CallToolResult;
    assert.match(text(onInk), /only a note has text/);
    const bad = (await client.callTool({ name: "annotate", arguments: { page: 1, marks: [{ kind: "circle", target: "foo" }] } })) as CallToolResult;
    assert.match(text(bad), /not a word id/);
    assert.deepEqual(markLines([{ kind: "caret", target: ["w1", "l2"], side: "after" }]), {
      ok: true,
      lines: ['{"kind":"caret","target":["w1","l2"],"side":"after"}'],
    });
    await client.close();
  });

  it("move_card and view_canvas round trip", async () => {
    const kobo = new FakeKobo("", CAN);
    const client = await mcp();
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    const m = text(await client.callTool({ name: "move_card", arguments: { page: 1, beside: 2, side: "below" } }));
    assert.match(m, /^Moved page 1 .*at 10,20 300x100/);
    const g = kobo.got.find((x) => x.op === "move")!;
    assert.deepEqual(JSON.parse(g.text), { beside: tablet.pages[1]!.id, side: "below" });
    const v = (await client.callTool({ name: "view_canvas", arguments: { region: { x: 0, y: 0, w: 800, h: 600 } } })) as CallToolResult;
    assert.equal(v.isError, undefined, text(v));
    assert.equal(v.content.filter((c) => c.type === "image").length, 2, "clean and set-of-mark images");
    assert.match(text(v), /page 1 \S+ \(blank\).* at 10,20 300x100; words w1/);
    assert.deepEqual(JSON.parse(kobo.got.find((x) => x.op === "view")!.text), { region: { x: 0, y: 0, w: 800, h: 600 } });
    await client.close();
    await kobo.stop();
  });

  it("show with place and layout: the canvas tablet gets them in the page's head", async () => {
    const kobo = new FakeKobo("", CAN);
    const client = await mcp();
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    const r = text(await client.callTool({ name: "show", arguments: { openui: PAGE, place: { beside: 1, side: "left" }, layout: { width: 420, rotate: 3 } } }));
    assert.doesNotMatch(r, /ignored/);
    const g = kobo.got[1]!;
    assert.deepEqual(JSON.parse(g.place ?? "{}"), { beside: tablet.pages[0]!.id, side: "left" });
    assert.deepEqual(JSON.parse(g.layout ?? "{}"), { width: 420, rotate: 3 });
    assert.equal(kobo.got[0]!.place, null, "no place: no header");
    const bad = (await client.callTool({ name: "show", arguments: { openui: PAGE, place: { beside: 9 } } })) as CallToolResult;
    assert.equal(bad.isError, true);
    await client.close();
    await kobo.stop();
  });

  it("show with a wide layout: px past the default up to CARD_MAX_W, or \"full\"; other widths are refused", async () => {
    const kobo = new FakeKobo("", CAN);
    const client = await mcp();
    for (const width of [1168, CARD_MAX_W, CARD_FULL]) {
      const r = (await client.callTool({ name: "show", arguments: { openui: PAGE, layout: { width } } })) as CallToolResult;
      assert.equal(r.isError, undefined, text(r));
      await until(() => kobo.got.length > 0 && JSON.parse(kobo.got[kobo.got.length - 1]!.layout ?? "{}").width === width);
    }
    const sent = kobo.got.length;
    for (const width of [100, CARD_MAX_W + 1, 500.5, "wide", "FULL", null, { px: 900 }]) {
      const refused = await client.callTool({ name: "show", arguments: { openui: PAGE, layout: { width } } }).then(
        (r) => (r as CallToolResult).isError === true,
        () => true,
      );
      assert.ok(refused, `width ${JSON.stringify(width)} is refused`);
    }
    assert.equal(kobo.got.length, sent, "a refused width sends no page");
    await client.close();
    await kobo.stop();
  });

  it("the bridge's Claude: an openui-marks block becomes a marks op on the asked card, the rest its answer", { skip: OWN_CLAUDE_GONE }, async () => {
    const file = join(dir, "marks.oui");
    const answer = 'root = Card([t])\nt = TextContent("The cat")\n';
    writeFileSync(file, `\`\`\`openui-marks\n{"kind":"underline","target":"w1"}\n{"kind":"note","target":"w1","text":"The"}\n\`\`\`\n${answer}`);
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_CHUNK"] = "7";
    tablet.setPage("", "test");
    const id = tablet.page!.id;
    const kobo = new FakeKobo(id, CAN);
    await until(() => tablet.can.has("marks"));
    const inkmap = [{ id: "w1", line: "l1", box: { x: 10, y: 10, w: 80, h: 40 } }, { id: "w2", line: "l1", box: { x: 100, y: 10, w: 60, h: 40 } }];
    const res = await post("/kobo/ask", askBody(id, { canvas: true, inkmap, somPng: PNG }));
    assert.equal(res.status, 200);
    await until(() => tablet.asks[0]?.done === true);
    await until(() => kobo.got.length >= 2);
    const op = kobo.got.find((x) => x.op === "marks")!;
    assert.equal(op.card, id, "on the asked card");
    assert.equal(op.kind, "answer");
    assert.equal(op.text, '{"kind":"underline","target":"w1"}\n{"kind":"note","target":"w1","text":"The"}\n');
    const page = kobo.got.find((x) => !x.op && !x.edit)!;
    assert.equal(page.text, answer, "the answer page has no marks block in it");
    assert.ok(tablet.asks[0]!.answerText!.startsWith("```openui-marks\n"), "the conversation keeps the marks");
    const note = lastNote();
    assert.match(note, /l1: w1 w2/, "the ids Claude may mark");
    assert.match(note, /openui-marks/);
    await kobo.stop();
  });

  it("an answer that is only marks is a whole answer, and a paper tablet's answer drops the block", { skip: OWN_CLAUDE_GONE }, async () => {
    const file = join(dir, "only-marks.oui");
    writeFileSync(file, '```openui-marks\n{"kind":"tick","target":"card"}\n```\n');
    env["FAKE_CLAUDE_TEXT"] = file;
    tablet.setPage("", "test");
    const id = tablet.page!.id;
    const kobo = new FakeKobo(id, CAN);
    await until(() => tablet.can.has("marks"));
    const res = await post("/kobo/ask", askBody(id, { canvas: true, inkmap: [{ id: "w1" }] }));
    assert.equal(await res.text(), `edit ${id}\n`, "the reply names the asked card");
    await until(() => tablet.asks[0]?.done === true);
    await until(() => kobo.got.some((x) => x.op === "marks"));
    assert.equal(tablet.pages.length, 1, "no answer page");
    await kobo.stop();
  });

  it("the openui-marks fence splits the same at every cut of the stream", () => {
    const whole = 'Intro\n```openui-marks\n{"kind":"tick","target":"w1"}\n{"remove":["m1"]}\n```\nroot = Card([t])\n```openui-marks\n{"clear":true}\n```';
    const run = (chunks: string[]) => {
      const out = { text: "", lines: [] as string[], blocks: 0 };
      const sp = new MarksSplitter({ text: (t) => (out.text += t), open: () => out.blocks++, line: (l) => out.lines.push(l), close: () => {} });
      for (const c of chunks) sp.write(c);
      sp.end();
      return out;
    };
    const ref = run([whole]);
    assert.deepEqual(ref, { text: "Intro\nroot = Card([t])\n", lines: ['{"kind":"tick","target":"w1"}', '{"remove":["m1"]}', '{"clear":true}'], blocks: 2 });
    for (let i = 1; i < whole.length; i++) assert.deepEqual(run([whole.slice(0, i), whole.slice(i)]), ref, `cut at ${i}`);
    assert.deepEqual(run([...whole]), ref, "one character at a time");
    assert.deepEqual(run(["```openui-markdown\nx\n"]).text, "```openui-markdown\nx\n", "a fence that only starts the same is text");
  });

  // -- Requests the user confirms: request_clear, remove_cards (user, 14 Dec) --

  const REQ_CAN = `${CAN},clear,remove`;

  it("request_clear asks the tablet and returns what the user chose: cleared, kept, no answer", async () => {
    const kobo = new FakeKobo("", REQ_CAN);
    const client = await mcp();
    await until(() => tablet.can.has("clear"));
    const cleared = (await client.callTool({ name: "request_clear", arguments: {} })) as CallToolResult;
    assert.equal(cleared.isError, undefined, text(cleared));
    assert.match(text(cleared), /^The user tapped Clear: the canvas is archived/);
    const g = kobo.got.find((x) => x.op === "clear")!;
    assert.deepEqual(JSON.parse(g.text), { wait: REQUEST_WAIT_S }, "the banner's wait goes in the body");
    assert.equal(g.card, null, "a request is about no card");
    assert.equal(g.kind, "agent");
    kobo.tap = "no";
    assert.match(text(await client.callTool({ name: "request_clear", arguments: {} })), /^The user tapped Keep: nothing changed/);
    kobo.tap = "timeout";
    assert.match(text(await client.callTool({ name: "request_clear", arguments: {} })), new RegExp(`did not answer within ${REQUEST_WAIT_S} s`));
    assert.ok(events.events().some((x) => x["ev"] === "op-report" && x["choice"] === "timeout"), "logged");
    await client.close();
    await kobo.stop();
  });

  it("a request the tablet never answers returns after the banner's wait, as no report", async () => {
    tablet.can = new Set(["clear", "remove"]);
    const kobo = new FakeKobo("", REQ_CAN);
    kobo.tap = undefined;
    const t0 = performance.now();
    const r = await tablet.runOp("clear", undefined, requestBody({ op: "clear" }, 0.3), "test", undefined, 0.3);
    const ms = performance.now() - t0;
    assert.equal(r.ok && r.outcome, undefined, "no outcome");
    assert.ok(ms >= 1000 + 300 - 50, `waited the ack slack and the banner's wait (${Math.round(ms)} ms)`);
    await kobo.stop();
  });

  it("remove_cards: page numbers become ids, unknown ones are refused at once, the tablet's refusals come back", async () => {
    const kobo = new FakeKobo("", REQ_CAN);
    const client = await mcp();
    await until(() => tablet.can.has("remove"));
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    tablet.pageReport(parsePageReportOk({ page: "kobo-7", kind: "blank", change: "ink", ink: true, removed: [] }), "test");
    const a = tablet.pages[0]!.id;
    const r = (await client.callTool({ name: "remove_cards", arguments: { pages: [1, a, "kobo-7", 99] } })) as CallToolResult;
    assert.equal(r.isError, undefined, text(r));
    const g = kobo.got.find((x) => x.op === "remove")!;
    assert.deepEqual(JSON.parse(g.text), { cards: [a, "kobo-7"], wait: REQUEST_WAIT_S }, "ids, each once; the unknown one not sent");
    assert.match(text(r), new RegExp(`^The user tapped Delete: 1 card deleted \\(${a}\\)\\.`));
    assert.match(text(r), /Refused .*99 \(no such page[^)]*\); kobo-7 \(the user's writing\)/);
    kobo.tap = "no";
    assert.match(text(await client.callTool({ name: "remove_cards", arguments: { pages: [2] } })), /^The user tapped Keep/);
    const none = (await client.callTool({ name: "remove_cards", arguments: { pages: ["kobo-7"] } })) as CallToolResult;
    assert.equal(none.isError, true, "all refused is an error");
    assert.match(text(none), /^Nothing was asked: none of these cards may be deleted\. Refused/);
    const sent = kobo.got.filter((x) => x.op === "remove").length;
    const unknown = (await client.callTool({ name: "remove_cards", arguments: { pages: [42] } })) as CallToolResult;
    assert.equal(unknown.isError, true);
    assert.equal(kobo.got.filter((x) => x.op === "remove").length, sent, "nothing went to the tablet");
    await client.close();
    await kobo.stop();
  });

  it("an older canvas tablet (no clear, remove in can) refuses the requests at once and never gets one", async () => {
    const kobo = new FakeKobo("", CAN);
    const client = await mcp();
    await until(() => tablet.can.has("marks"));
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    for (const [name, args] of [["request_clear", {}], ["remove_cards", { pages: [1] }]] as const) {
      const t0 = performance.now();
      const r = (await client.callTool({ name, arguments: args })) as CallToolResult;
      assert.equal(r.isError, true, name);
      assert.match(text(r), /takes "(clear|remove)" requests; the user's plugin is older/);
      assert.ok(performance.now() - t0 < 300, "at once");
    }
    assert.equal(tablet.requestOp({ op: "clear" }, ASK_BY), undefined, "the bridge's Claude's request is dropped too");
    assert.ok(events.events().some((x) => x["ev"] === "op-dropped" && x["op"] === "clear"));
    tablet.queueOp("remove", undefined, requestBody({ op: "remove", cards: ["x"] }), "test", false);
    await sleep(100);
    assert.ok(kobo.got.every((x) => x.op !== "clear" && x.op !== "remove"), "no request went to the older tablet");
    await client.close();
    await kobo.stop();
  });

  // -- pan_view: an agent moves the user's view (demo, 14 Dec) --

  const PAN_CAN = `${CAN},pan`;

  it("pan_view: a card, a point or a move goes to the tablet, and the view it shows now comes back", async () => {
    const kobo = new FakeKobo("", PAN_CAN);
    const client = await mcp();
    await until(() => tablet.can.has("pan"));
    await client.callTool({ name: "show", arguments: { openui: PAGE } });
    const r = (await client.callTool({ name: "pan_view", arguments: { page: 1 } })) as CallToolResult;
    assert.equal(r.isError, undefined, text(r));
    assert.equal(text(r), "The view shows 100,200 1264x1504 now (canvas px).");
    await client.callTool({ name: "pan_view", arguments: { x: 10.4, y: -20.6, glide: false } });
    await client.callTool({ name: "pan_view", arguments: { dx: 300 } });
    const pans = kobo.got.filter((x) => x.op === "pan");
    assert.deepEqual(
      pans.map((g) => JSON.parse(g.text)),
      [
        { card: tablet.pages[0]!.id, glide: true },
        { x: 10, y: -21, glide: false },
        { dx: 300, dy: 0, glide: true },
      ],
    );
    assert.equal(pans[0]!.card, null, "the view is about no card (X-OpenUI-Card)");
    assert.equal(pans[0]!.kind, "agent");
    assert.ok(events.events().some((x) => x["ev"] === "op-report" && x["view"] === "100,200 1264x1504"), "logged");
    await client.close();
    await kobo.stop();
  });

  it("pan_view: refused or stopped on the tablet, bad arguments, and an older canvas tablet", async () => {
    const kobo = new FakeKobo("", PAN_CAN);
    kobo.onOp = async (g) => {
      if (g.op !== "pan") return kobo.reportOp(g);
      const b = JSON.parse(g.text) as { dx?: number };
      if (b.dx === 1) await post("/kobo/op", { op: g.id, error: "the user's finger is on the screen" });
      else await post("/kobo/op", { op: g.id, view: { x: 5, y: 6, w: 1264, h: 1504 }, error: "the user touched the screen" });
    };
    const client = await mcp();
    await until(() => tablet.can.has("pan"));
    const refused = (await client.callTool({ name: "pan_view", arguments: { dx: 1, dy: 0 } })) as CallToolResult;
    assert.equal(refused.isError, true);
    assert.equal(text(refused), "View not moved: the tablet refused it: the user's finger is on the screen.");
    const stopped = (await client.callTool({ name: "pan_view", arguments: { dx: 2, dy: 0 } })) as CallToolResult;
    assert.equal(stopped.isError, undefined, "it moved, part of the way");
    assert.equal(text(stopped), "The view stopped on the way (the user touched the screen): it shows 5,6 1264x1504 now (canvas px).");
    const sent = kobo.got.length;
    for (const args of [{}, { x: 5 }, { glide: false }]) {
      const bad = (await client.callTool({ name: "pan_view", arguments: args })) as CallToolResult;
      assert.equal(bad.isError, true, JSON.stringify(args));
      assert.equal(text(bad), "Give page, both x and y, or dx and dy.");
    }
    const none = (await client.callTool({ name: "pan_view", arguments: { page: 42 } })) as CallToolResult;
    assert.equal(none.isError, true);
    assert.match(text(none), /^No page 42/);
    assert.equal(kobo.got.length, sent, "nothing went to the tablet");
    await client.close();
    await kobo.stop();
    const old = new FakeKobo("", CAN);
    const c2 = await mcp();
    await until(() => tablet.can.has("marks") && !tablet.can.has("pan"));
    const t0 = performance.now();
    const r = (await c2.callTool({ name: "pan_view", arguments: { dx: 10, dy: 0 } })) as CallToolResult;
    assert.equal(r.isError, true);
    assert.match(text(r), /^View not moved: .*a plugin that takes "pan"; the user's plugin is older/);
    assert.ok(performance.now() - t0 < 300, "at once");
    await c2.close();
    await old.stop();
  });

  it("the bridge's Claude: request lines in its openui-marks block become their own ops; the user's choice is in its next ask", { skip: OWN_CLAUDE_GONE }, async () => {
    const file = join(dir, "requests.oui");
    const answer = 'root = Card([t])\nt = TextContent("Done")\n';
    writeFileSync(file, `\`\`\`openui-marks\n{"kind":"tick","target":"w1"}\n{"clear":"canvas"}\n{"remove_cards":["ab-3","ab-5","ab-3"]}\n\`\`\`\n${answer}`);
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_CHUNK"] = "5";
    tablet.setPage("", "test");
    const id = tablet.page!.id;
    const kobo = new FakeKobo(id, REQ_CAN);
    kobo.tap = "no";
    await until(() => tablet.can.has("remove"));
    const res = await post("/kobo/ask", askBody(id, { canvas: true, inkmap: [{ id: "w1", line: "l1", box: { x: 1, y: 1, w: 9, h: 9 } }] }));
    assert.equal(res.status, 200);
    await until(() => tablet.asks[0]?.done === true);
    await until(() => kobo.got.filter((x) => x.op === "clear" || x.op === "remove").length === 2);
    const marksOp = kobo.got.find((x) => x.op === "marks")!;
    assert.equal(marksOp.text, '{"kind":"tick","target":"w1"}\n', "the marks op has only the mark");
    const clear = kobo.got.find((x) => x.op === "clear")!;
    const remove = kobo.got.find((x) => x.op === "remove")!;
    assert.equal(clear.kind, "answer");
    assert.deepEqual(JSON.parse(remove.text), { cards: ["ab-3", "ab-5"], wait: REQUEST_WAIT_S });
    assert.ok(kobo.got.indexOf(marksOp) < kobo.got.indexOf(clear) && kobo.got.indexOf(clear) < kobo.got.indexOf(remove), "in order");
    await until(() => kobo.got.some((x) => !x.op && !x.edit));
    assert.equal(kobo.got.find((x) => !x.op && !x.edit)!.text, answer, "the answer page has no block in it");
    const first = lastNote();
    assert.match(first, /\{"clear":"canvas"\} asks to clear the whole canvas/, "Claude is told it may ask to clear");
    assert.match(first, /\{"remove_cards":\["<card id>"\]\}/);
    assert.match(first, /only their tap on Clear or Delete does it/);
    assert.match(first, /Never offer an action you cannot do yourself/);
    // The user tapped Keep on both; Claude hears it with the next ask.
    await until(() => events.events().filter((x) => x["ev"] === "op-report").length === 2);
    const plain = join(dir, "plain.oui");
    writeFileSync(plain, answer);
    env["FAKE_CLAUDE_TEXT"] = plain;
    await post("/kobo/ask", askBody(id, { canvas: true }));
    await until(() => tablet.asks[1]?.done === true);
    const next = lastNote();
    assert.match(next, /you asked to clear the canvas\. The user tapped Keep: nothing changed\./);
    assert.match(next, /you asked to delete cards ab-3, ab-5\. The user tapped Keep/);
    await post("/kobo/ask", askBody(id, { canvas: true }));
    await until(() => tablet.asks[2]?.done === true);
    const third = lastNote();
    assert.doesNotMatch(third, /you asked to clear/, "told once");
    await kobo.stop();
  });

  it("a canvas without the requests: Claude is told only the user clears and deletes, and never to offer it", { skip: OWN_CLAUDE_GONE }, async () => {
    tablet.setPage("", "test");
    const id = tablet.page!.id;
    const kobo = new FakeKobo(id, CAN);
    await until(() => tablet.can.has("marks"));
    await post("/kobo/ask", askBody(id, { canvas: true }));
    await until(() => tablet.asks[0]?.done === true);
    const note = lastNote();
    assert.doesNotMatch(note, /remove_cards/);
    assert.match(note, /Only the user can clear the canvas \(Clear in its header\) or delete a card/);
    assert.match(note, /Never offer an action you cannot do yourself/);
    await kobo.stop();
  });

  it("request lines split the same at every cut of the stream", () => {
    const whole = '```openui-marks\n{"kind":"tick","target":"w1"}\n{"clear":"canvas"}\n{"remove_cards":["ab-3"]}\n```\nroot = Card([t])\n';
    const run = (chunks: string[]) => {
      const out = { text: "", lines: [] as string[] };
      const sp = new MarksSplitter({ text: (t) => (out.text += t), open: () => {}, line: (l) => out.lines.push(l), close: () => {} });
      for (const c of chunks) sp.write(c);
      sp.end();
      return out;
    };
    const ref = run([whole]);
    assert.deepEqual(ref, { text: "root = Card([t])\n", lines: ['{"kind":"tick","target":"w1"}', '{"clear":"canvas"}', '{"remove_cards":["ab-3"]}'] });
    for (let i = 1; i < whole.length; i++) assert.deepEqual(run([whole.slice(0, i), whole.slice(i)]), ref, `cut at ${i}`);
    assert.deepEqual(run([...whole]), ref, "one character at a time");
    assert.deepEqual(ref.lines.map(canvasRequest), [undefined, { op: "clear" }, { op: "remove", cards: ["ab-3"] }]);
    assert.equal(canvasRequest('{"clear":true}'), undefined, "clearing Claude's marks is a mark line");
    assert.equal(canvasRequest("not json"), undefined);
    assert.deepEqual(canvasRequest('{"remove_cards":[1,"",null,"a","a"]}'), { op: "remove", cards: ["a"] });
  });

  it("parses what the canvas tablet sends", () => {
    const o = parseOpReport({ op: "o9", choice: "removed", removed: ["a", 3, ""], refused: [{ id: "k", why: "the user's writing" }, { why: "x" }], error: "" });
    assert.deepEqual(o.ok && o.value, { op: "o9", choice: "removed", removed: ["a"], refused: [{ id: "k", why: "the user's writing" }] });
    assert.deepEqual(parseOpReport({ op: "o9", choice: "bogus" }).ok && parseOpReport({ op: "o9", choice: "bogus" }), { ok: true, value: { op: "o9" } });
    assert.equal(parseOpReport({ choice: "kept" }).ok, false, "an op report needs its op");
    assert.deepEqual(parseOpReport({ op: "o3", view: { x: 1.6, y: -2, w: 1264, h: 1504 } }), { ok: true, value: { op: "o3", shown: { x: 2, y: -2, w: 1264, h: 1504 } } });
    assert.deepEqual(parseOpReport({ op: "o3", view: { x: 1 } }), { ok: true, value: { op: "o3" } }, "a bad view is left out");
    assert.deepEqual([...listenCan("/kobo/listen?have=a&can=marks,view,pan,bogus")], ["marks", "view", "pan"]);
    assert.equal(listenCan("/kobo/listen?have=a").size, 0);
    const v = parseView({ op: "o1", png: PNG, cards: [{ id: "c1", box: { x: 0, y: 0, w: 1, h: 1 } }, { id: "c2" }, "junk"] });
    assert.ok(v.ok && v.value.cards.length === 1, "cards without a box are left out");
    assert.equal(parseView({ png: PNG }).ok, false, "a view needs its op");
    assert.equal(parseView({ op: "o1", png: "data:image/png;base64,xx" }).ok, false);
    const r = parsePageReport({ page: "p", kind: "blank", change: "marked", ink: true, removed: [], op: "o2", marks: [{ id: "m1", kind: "tick" }, { kind: "x" }], errors: ["bad line", ""] });
    assert.ok(r.ok);
    assert.deepEqual(r.ok && [r.value.op, r.value.marks?.length, r.value.errors], ["o2", 1, ["bad line"]]);
  });
});
