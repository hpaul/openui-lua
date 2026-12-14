// The tablet routes and the MCP server, against a fake tablet over real HTTP
// on a free port. Run: npm test (node --test).

import assert from "node:assert/strict";
import { request, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { after, before, beforeEach, describe, it } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { createApp } from "../src/app.ts";
import { DEFAULTS, type Config } from "../src/config.ts";
import { memoryEventLog } from "../src/events.ts";
import { listenHave, MAX_REMOVED, parseAction, parseGesture, parsePageReport } from "../src/kobo.ts";
import { MAX_PAGE_CHARS } from "../src/mcp.ts";
import { fakeSource } from "../src/reply.ts";
import { MAX_HISTORY, Tablet } from "../src/tablet.ts";

const CPS = 3000;
const CHUNK = 6;
const PAGE = 'root = Card([head, b])\nhead = CardHeader("Café é bom", "Pick one")\nb = Buttons([Button("Yes", Action([@ToAssistant("Yes")]))])\n';
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg==";

function config(): Config {
  return {
    host: "127.0.0.1",
    port: 0,
    fake: true,
    source: "fake",
    claudeBin: undefined,
    model: "test",
    maxTokens: 100,
    effort: "low",
    apiKey: undefined,
    fakeFile: new URL("../../../tests/fixtures/pages/cafe/1-try.oui", import.meta.url).pathname,
    fakeCps: 100000,
    fakeChunk: 50,
    maxBodyBytes: DEFAULTS.maxBodyBytes,
    pageCps: CPS,
    pageChunk: CHUNK,
    eventsFile: "/dev/null",
  };
}

let server: Server;
let base: string;
let tablet: Tablet;
let events: ReturnType<typeof memoryEventLog>;

function newTablet(): Tablet {
  events = memoryEventLog();
  return new Tablet({
    log: events,
    cps: CPS,
    chunk: CHUNK,
    holdMs: 300,
    connectWaitMs: 400,
    ackSlackMs: 1000,
    disconnectGraceMs: 300,
  });
}

// The app reads `tablet` through this proxy, so each test can have a fresh one.
const tabletProxy = new Proxy({} as Tablet, {
  get(_t, key) {
    const v = Reflect.get(tablet, key, tablet);
    return typeof v === "function" ? v.bind(tablet) : v;
  },
});

before(async () => {
  tablet = newTablet();
  const cfg = config();
  server = createApp(cfg, fakeSource(cfg), tabletProxy, { systemPrompt: "SYSTEM PROMPT", einkNote: "EINK NOTE" });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(() => {
  tablet.close();
  server.closeAllConnections();
  server.close();
});

beforeEach(() => {
  tablet.close();
  tablet = newTablet();
});

// -- A fake tablet ----------------------------------------------------------------

interface Got {
  page: string;
  text: string;
  pieces: number;
}

/** One /kobo/listen request, read to the end. `cutAfter` aborts after that many pieces. */
async function listenOnce(have: string, cutAfter?: number): Promise<Got | "cut"> {
  const ac = new AbortController();
  const res = await fetch(`${base}/kobo/listen?have=${encodeURIComponent(have)}`, { signal: ac.signal });
  assert.equal(res.status, 200);
  const page = res.headers.get("x-openui-page") ?? "";
  const reader = res.body!.getReader();
  const decoder = new TextDecoder();
  let text = "";
  let pieces = 0;
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    text += decoder.decode(value, { stream: true });
    pieces += 1;
    if (cutAfter !== undefined && pieces >= cutAfter) {
      ac.abort();
      return "cut";
    }
  }
  return { page, text, pieces };
}

/** Listens like the Kobo: again at once after each answer, `have` = the last whole page. */
class FakeKobo {
  have = "";
  pages: Got[] = [];
  running = true;
  cutFirst = 0;
  done: Promise<void>;
  constructor(cutFirst = 0) {
    this.cutFirst = cutFirst;
    this.done = this.loop();
  }
  private async loop() {
    while (this.running) {
      try {
        const got = await listenOnce(this.have, this.cutFirst > 0 ? this.cutFirst : undefined);
        if (got === "cut") {
          this.cutFirst = 0;
          continue; // reconnect with the old `have`
        }
        if (got.page !== "none") {
          this.pages.push(got);
          this.have = got.page;
        }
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
  async action(body: Record<string, unknown>) {
    const res = await fetch(`${base}/kobo/action`, { method: "POST", body: JSON.stringify({ page: this.have, ...body }) });
    assert.equal(res.status, 200, await res.clone().text());
  }
}

async function mcp(): Promise<Client> {
  const client = new Client({ name: "test", version: "1" });
  await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp`)));
  return client;
}

function text(r: unknown): string {
  const c = (r as CallToolResult).content;
  return c.filter((x) => x.type === "text").map((x) => (x as { text: string }).text).join("\n");
}

// -- Tests ----------------------------------------------------------------------------

describe("show", () => {
  it("fails soon when no tablet is connected, and keeps the page", async () => {
    const t0 = performance.now();
    const r = await tablet.show(PAGE, "test");
    assert.equal(r.ok, false);
    assert.equal(!r.ok && r.reason, "no-tablet");
    assert.ok(performance.now() - t0 < 1500);
    // A tablet that connects later gets it.
    const got = await listenOnce("");
    assert.notEqual(got, "cut");
    assert.equal((got as Got).text, PAGE);
  });

  it("paces the page in small chunks and returns on the tablet's receipt", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    const t0 = performance.now();
    const r = await tablet.show(PAGE, "test");
    const ms = performance.now() - t0;
    assert.ok(r.ok, JSON.stringify(r));
    assert.equal(kobo.pages.length, 1);
    assert.equal(kobo.pages[0]!.text, PAGE);
    assert.ok(kobo.pages[0]!.pieces > 3, `pieces ${kobo.pages[0]!.pieces}`);
    const minMs = (Array.from(PAGE).length / CPS) * 1000;
    assert.ok(ms >= minMs * 0.8, `took ${ms} ms, pacing needs ${minMs}`);
    await kobo.stop();
    const kinds = events.events().map((e) => e["ev"]);
    assert.deepEqual(kinds.slice(0, 3), ["connect", "page", "delivered"]);
  });

  it("sends the page again after a drop mid-stream", async () => {
    const kobo = new FakeKobo(2);
    await sleep(50);
    const r = await tablet.show(PAGE, "test");
    assert.ok(r.ok, JSON.stringify(r));
    assert.equal(kobo.pages.length, 1);
    assert.equal(kobo.pages[0]!.text, PAGE);
    await kobo.stop();
  });

  it("a newer page replaces one still streaming", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    const long = PAGE.repeat(20);
    const first = tablet.show(long, "a");
    await sleep(30);
    const second = await tablet.show(PAGE, "b");
    const r1 = await first;
    assert.equal(!r1.ok && r1.reason, "replaced");
    assert.ok(second.ok);
    assert.equal(kobo.pages.at(-1)!.text, PAGE);
    assert.equal(kobo.pages[0]!.text, long, "the old page is finished at once, whole");
    await kobo.stop();
  });

  it("an idle listen is answered empty after the hold", async () => {
    const t0 = performance.now();
    const got = await listenOnce("");
    assert.notEqual(got, "cut");
    assert.equal((got as Got).page, "none");
    assert.equal((got as Got).text, "");
    assert.ok(performance.now() - t0 >= 250);
  });

  it("logs connect and disconnect", async () => {
    const kobo = new FakeKobo();
    await sleep(100);
    assert.equal(tablet.connected, true);
    kobo.running = false;
    await kobo.done.catch(() => {});
    await sleep(800);
    assert.equal(tablet.connected, false);
    const kinds = events.events().map((e) => e["ev"]);
    assert.ok(kinds.includes("connect") && kinds.includes("disconnect"), kinds.join(","));
  });
});

describe("actions", () => {
  it("wait_for_action gets an action that came before it", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    assert.ok((await tablet.show(PAGE, "test")).ok);
    await kobo.action({ type: "continue_conversation", humanFriendlyMessage: "Yes", formState: { a: 1 } });
    const r = await tablet.waitForAction(1000);
    assert.equal(r.kind, "action");
    await kobo.stop();
  });

  it("an action for an old page is logged but not returned", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    assert.ok((await tablet.show(PAGE, "test")).ok);
    await kobo.action({ page: "old-1", type: "continue_conversation", humanFriendlyMessage: "Old" });
    const r = await tablet.waitForAction(200);
    assert.equal(r.kind, "timeout");
    assert.ok(events.lines.some((l) => l.includes('"stale":true')));
    await kobo.stop();
  });

  it("rejects bad bodies", async () => {
    assert.equal(parseAction({ type: "x" }).ok, false);
    assert.equal(parseAction({ page: "p", type: "x", ink: [{ png: "data:image/png;base64,AAAA" }] }).ok, false);
    assert.equal(parseAction({ page: "p", type: "x", ink: [{ png: PNG, id: 3, name: "notes" }] }).ok, true);
    assert.equal(parseGesture({ action: "press" }).ok, false);
    assert.deepEqual(parseGesture({ gesture: "tap", action: "", target: 7 }), {
      ok: true,
      value: { gesture: "tap", action: "nothing", target: "7" },
    });
    assert.equal(listenHave("/kobo/listen?have=ab-3"), "ab-3");
    assert.equal(listenHave("/kobo/listen"), undefined);
    const res = await fetch(`${base}/kobo/action`, { method: "POST", body: "{nope" });
    assert.equal(res.status, 400);
  });

  it("gestures go to the log, short and without image data", async () => {
    const res = await fetch(`${base}/kobo/event`, {
      method: "POST",
      body: JSON.stringify({ gesture: "circle", action: "choose", target: "12" }),
    });
    assert.equal(res.status, 200);
    const g = events.events().find((e) => e["ev"] === "gesture");
    assert.deepEqual([g?.["gesture"], g?.["action"], g?.["target"]], ["circle", "choose", "12"]);
  });

  it("a gesture on an older page of the document is not stale; one on an unknown page is", async () => {
    tablet.setPage(PAGE, "test");
    const first = tablet.page!.id;
    tablet.setPage(PAGE, "test");
    for (const page of [first, "nobody-1"]) {
      const res = await fetch(`${base}/kobo/event`, { method: "POST", body: JSON.stringify({ page, gesture: "circle", action: "keep" }) });
      assert.equal(res.status, 200);
    }
    const gestures = events.events().filter((e) => e["ev"] === "gesture");
    assert.deepEqual(gestures.map((g) => g["stale"]), [undefined, true]);
  });
});

describe("MCP", () => {
  it("lists the tools, the resources and the prompt", async () => {
    const client = await mcp();
    const tools = (await client.listTools()).tools.map((t) => t.name).sort();
    assert.deepEqual(tools, [
      "annotate",
      "ask",
      "edit_page",
      "list_pages",
      "move_card",
      "new_document",
      "read_page",
      "remove_mark",
      "show",
      "state",
      "view_canvas",
      "wait_for_action",
    ]);
    const show = (await client.listTools()).tools.find((t) => t.name === "show")!;
    assert.match(show.description ?? "", /openui:\/\/system-prompt/);
    const res = await client.readResource({ uri: "openui://system-prompt" });
    assert.equal((res.contents[0] as { text: string }).text, "SYSTEM PROMPT");
    const prompt = await client.getPrompt({ name: "openui-tablet" });
    assert.match(JSON.stringify(prompt.messages), /SYSTEM PROMPT/);
    await client.close();
  });

  it("ask returns the action, the form state and the ink as images", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    const client = await mcp();
    const pending = client.callTool({ name: "ask", arguments: { openui: PAGE, timeout_s: 5 } });
    while (kobo.pages.length === 0) await sleep(10);
    await sleep(50);
    await kobo.action({
      type: "continue_conversation",
      humanFriendlyMessage: "Yes",
      params: { context: "x" },
      formName: "f",
      formState: { notes: "(handwriting)", n: 2 },
      ink: [{ id: 9, name: "notes", png: PNG }],
    });
    const r = (await pending) as CallToolResult;
    assert.equal(r.isError, undefined);
    assert.match(text(r), /continue_conversation "Yes" in form "f"/);
    assert.match(text(r), /"notes": "\(handwriting\)"/);
    const images = r.content.filter((c) => c.type === "image");
    assert.equal(images.length, 1);
    assert.deepEqual(images[0], { type: "image", data: PNG, mimeType: "image/png" });
    const line = events.lines.find((l) => l.includes('"ev":"action"'))!;
    assert.match(line, /"ink":"1 ink image"/);
    assert.ok(!line.includes(PNG), "no base64 in the log");
    await client.close();
    await kobo.stop();
  });

  it("wait_for_action times out", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    const client = await mcp();
    assert.equal(text(await client.callTool({ name: "show", arguments: { openui: PAGE } })).startsWith("Shown"), true);
    const r = await client.callTool({ name: "wait_for_action", arguments: { timeout_s: 1 } });
    assert.match(text(r), /No action within 1 s/);
    await client.close();
    await kobo.stop();
  });

  it("show without a tablet is an error", async () => {
    const client = await mcp();
    const r = (await client.callTool({ name: "ask", arguments: { openui: PAGE, timeout_s: 5 } })) as CallToolResult;
    assert.equal(r.isError, true);
    assert.match(text(r), /No tablet took the page/);
    await client.close();
  });

  it("refuses a page over the limit, and an empty one", async () => {
    const client = await mcp();
    let r = (await client.callTool({ name: "show", arguments: { openui: "x".repeat(MAX_PAGE_CHARS + 1) } })) as CallToolResult;
    assert.equal(r.isError, true);
    assert.match(text(r), /limit is 20000/);
    r = (await client.callTool({ name: "show", arguments: { openui: "  " } })) as CallToolResult;
    assert.equal(r.isError, true);
    assert.equal(tablet.page, undefined);
    await client.close();
  });

  it("state reports the page, the connection and the form state", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    assert.ok((await tablet.show(PAGE, "test")).ok);
    await kobo.action({ type: "continue_conversation", humanFriendlyMessage: "Yes", formState: { n: 3 } });
    const client = await mcp();
    const s = text(await client.callTool({ name: "state", arguments: {} }));
    assert.match(s, /Tablet: connected/);
    assert.match(s, /Latest formState: \{"n":3\}/);
    assert.ok(s.includes(PAGE));
    await client.close();
    await kobo.stop();
  });

  it("new_document ends a wait_for_action, and an offline tablet hears it on its next connect", async () => {
    tablet.setPage(PAGE, "mcp ask");
    const client = await mcp();
    const waiting = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await sleep(50);
    const r = text(await client.callTool({ name: "new_document", arguments: {} }));
    assert.match(r, /dropped 1 page and 0 asks\. The tablet is not connected: it archives its document on its next connect/);
    assert.match(text(await waiting), /A new document was started before the user acted/);
    assert.equal(tablet.pages.length, 0);
    assert.equal(text(await client.callTool({ name: "list_pages", arguments: {} })), "The document has no pages yet. Call show or ask to add the first.");
    // The tablet connects later: its first listen carries the token, and a page shown after it comes with it.
    const res = await fetch(`${base}/kobo/listen?have=old-1`);
    const token = res.headers.get("x-openui-reset");
    assert.ok(token);
    assert.equal(res.headers.get("x-openui-page"), "none");
    await res.body?.cancel();
    tablet.setPage(PAGE, "mcp show");
    const page = await fetch(`${base}/kobo/listen?have=old-1`);
    assert.equal(page.headers.get("x-openui-reset"), token);
    assert.equal(page.headers.get("x-openui-kind"), "agent");
    await page.text();
    // A second new_document gives a new token.
    await client.callTool({ name: "new_document", arguments: {} });
    const again = await fetch(`${base}/kobo/listen?have=`);
    assert.notEqual(again.headers.get("x-openui-reset"), token);
    await again.body?.cancel();
    const tools = (await client.listTools()).tools;
    assert.match(tools.find((t) => t.name === "new_document")?.description ?? "", /archive/);
    await client.close();
  });

  it("answers only local Host and Origin headers", async () => {
    // fetch() sets Host itself, so use node:http.
    const post = (headers: Record<string, string>) =>
      new Promise<number>((resolve, reject) => {
        const body = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" });
        const req = request(`${base}/mcp`, {
          method: "POST",
          headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream", ...headers },
        }, (res) => {
          res.resume();
          resolve(res.statusCode ?? 0);
        });
        req.on("error", reject);
        req.end(body);
      });
    assert.equal(await post({ Host: "evil.example:8787" }), 403);
    assert.equal(await post({ Origin: "http://evil.example" }), 403);
    assert.equal(await post({ Origin: "http://localhost:5173" }), 200);
    assert.equal(await post({ Host: "localhost:8787" }), 200);
  });
});

describe("document", () => {
  const PAGE2 = 'root = Card([h])\nh = CardHeader("Second \\"page\\"", "x")\n';

  async function report(body: Record<string, unknown>): Promise<number> {
    const res = await fetch(`${base}/kobo/page`, { method: "POST", body: JSON.stringify(body) });
    await res.text();
    return res.status;
  }

  it("show appends pages: the history keeps both, the tablet gets both", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    const client = await mcp();
    const r1 = text(await client.callTool({ name: "show", arguments: { openui: PAGE } }));
    const r2 = text(await client.callTool({ name: "show", arguments: { openui: PAGE2 } }));
    assert.match(r1, /^Shown: page 1 of the document/);
    assert.match(r2, /^Shown: page 2 of the document/);
    assert.equal(kobo.pages.length, 2);
    assert.equal(tablet.pages.length, 2);
    assert.equal(tablet.pages[0]!.text, PAGE);
    assert.equal(tablet.page?.id, tablet.pages[1]!.id, "the latest page is the one actions are for");
    const list = text(await client.callTool({ name: "list_pages", arguments: {} }));
    assert.match(list, /The document has 2 pages/);
    assert.match(list, /1\. \S+ {2}"Café é bom"/);
    assert.match(list, /2\. \S+ {2}"Second "page""  \(from you, your latest page/);
    const state = text(await client.callTool({ name: "state", arguments: {} }));
    assert.match(state, /Document: 2 pages\./);
    await client.close();
    await kobo.stop();
  });

  it("a page report adds the user's blank page; read_page returns its image", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    assert.ok((await tablet.show(PAGE, "test")).ok);
    assert.equal(
      await report({ page: "kobo-2", kind: "blank", change: "blank", number: 2, count: 2, ink: false, png: PNG }),
      200,
    );
    assert.equal(await report({ page: "kobo-2", kind: "blank", change: "keep", number: 2, count: 2, ink: true, png: PNG }), 200);
    assert.equal(tablet.pages.length, 2);
    const blank = tablet.pages[1]!;
    assert.deepEqual([blank.kind, blank.hasInk, blank.change, blank.koboNumber], ["blank", true, "keep", 2]);
    const client = await mcp();
    const list = text(await client.callTool({ name: "list_pages", arguments: {} }));
    assert.match(list, /2\. kobo-2 {2}"\(blank page from the user\)"  \(blank page from the user, user ink, image, last change: keep\)/);
    const r = (await client.callTool({ name: "read_page", arguments: { page: 2 } })) as CallToolResult;
    assert.equal(r.isError, undefined);
    assert.match(text(r), /Page 2 of 2 \(kobo-2\): a blank page the user added/);
    assert.match(text(r), /User ink on it: yes/);
    assert.deepEqual(r.content.at(-1), { type: "image", data: PNG, mimeType: "image/png" });
    const byId = (await client.callTool({ name: "read_page", arguments: { page: "kobo-2" } })) as CallToolResult;
    assert.equal(byId.content.length, 2);
    const last = (await client.callTool({ name: "read_page", arguments: {} })) as CallToolResult;
    assert.match(text(last), /\(kobo-2\)/, "without page: the last page");
    const first = (await client.callTool({ name: "read_page", arguments: { page: 1 } })) as CallToolResult;
    assert.match(text(first), /No image of this page yet/);
    assert.ok(text(first).includes(PAGE), "a page from the agent shows its OpenUI text");
    assert.equal(first.content.filter((c) => c.type === "image").length, 0);
    const bad = (await client.callTool({ name: "read_page", arguments: { page: 9 } })) as CallToolResult;
    assert.equal(bad.isError, true);
    assert.match(text(bad), /from 1 to 2/);
    const lines = events.lines.filter((l) => l.includes('"ev":"page-report"'));
    assert.equal(lines.length, 2);
    assert.match(lines[1]!, /"change":"keep".*"at":"2\/2".*"ink":true.*"png":"0 KB"/);
    assert.ok(!lines.some((l) => l.includes(PNG)), "no base64 in the log");
    await client.close();
    await kobo.stop();
  });

  it("an answer carries the whole page; removed parts and other changed pages are named", async () => {
    const kobo = new FakeKobo();
    await sleep(50);
    const client = await mcp();
    const pending = client.callTool({ name: "ask", arguments: { openui: PAGE, timeout_s: 5 } });
    while (kobo.pages.length === 0) await sleep(10);
    await sleep(50);
    const id = kobo.have;
    assert.equal(
      await report({ page: id, kind: "claude", change: "remove", ink: false, removed: [{ path: "1", name: "head", type: "CardHeader" }] }),
      200,
    );
    assert.equal(await report({ page: "kobo-9", kind: "blank", change: "keep", ink: true, png: PNG }), 200);
    await kobo.action({
      type: "continue_conversation",
      humanFriendlyMessage: "Yes",
      formState: { n: 1 },
      ink: [{ id: 9, name: "notes", png: PNG }],
      pagePng: PNG,
    });
    const r = (await pending) as CallToolResult;
    assert.equal(r.isError, undefined);
    const t = text(r);
    assert.match(t, /The user acted on page 1 \(/);
    assert.match(t, /removed from this page: head \(CardHeader\)/);
    assert.match(t, /whole page as the user sees it/);
    assert.match(t, /also changed page 2 \(kobo-9\), a blank page/);
    const images = r.content.filter((c) => c.type === "image");
    assert.equal(images.length, 2, "the field's ink, then the page");
    assert.equal(tablet.pages[0]!.png, PNG, "the page image is kept for read_page");
    assert.deepEqual(tablet.pages[0]!.formState, { n: 1 });
    const line = events.lines.find((l) => l.includes('"ev":"action"'))!;
    assert.match(line, /"page_png":"0 KB"/);
    // Once read, the blank page is no longer news.
    await client.callTool({ name: "read_page", arguments: { page: 2 } });
    assert.equal(tablet.changedSinceRead(tablet.pages[0]!.id).length, 0);
    await client.close();
    await kobo.stop();
  });

  it("rejects bad page reports and action images", async () => {
    assert.equal(parsePageReport({ kind: "blank" }).ok, false);
    assert.equal(parsePageReport({ page: "p", png: "data:image/png;base64,AAAA" }).ok, false);
    assert.equal(parsePageReport({ page: "p", removed: "x" }).ok, false);
    assert.equal(parsePageReport({ page: "p", removed: Array.from({ length: MAX_REMOVED + 1 }, () => ({})) }).ok, false);
    const odd = parsePageReport({ page: "p", kind: "poem", number: -1, count: 2.5, ink: "yes", removed: [7, { name: 3 }] });
    assert.ok(odd.ok);
    assert.deepEqual(odd.ok && odd.value, { page: "p", kind: "claude", change: "", ink: false, removed: [{ name: "3" }] });
    assert.equal(parseAction({ page: "p", type: "x", pagePng: "not base64!" }).ok, false);
    assert.equal(parseAction({ page: "p", type: "x", pagePng: PNG }).ok, true);
    assert.equal(await report({ kind: "blank" }), 400);
    const res = await fetch(`${base}/kobo/page`, { method: "POST", body: "{nope" });
    assert.equal(res.status, 400);
  });

  it("keeps at most MAX_HISTORY pages", () => {
    for (let i = 0; i < MAX_HISTORY + 5; i++) tablet.setPage(`root = Card([])\n# ${i}`, "test");
    assert.equal(tablet.pages.length, MAX_HISTORY);
    assert.match(tablet.pages[0]!.text, /# 5$/);
  });
});

describe("chat mode still works", () => {
  it("POST /turn streams the fake reply", async () => {
    const res = await fetch(`${base}/turn`, {
      method: "POST",
      body: JSON.stringify({ turns: [{ role: "user", text: "hi" }] }),
    });
    assert.equal(res.status, 200);
    assert.match(await res.text(), /^root = Card/);
  });
});
