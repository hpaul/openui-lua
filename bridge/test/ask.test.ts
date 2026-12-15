// SKIPPED (OWN_CLAUDE_GONE): the bridge's own Claude no longer answers asks;
// delete this file with ask.ts. Routing is tested in channel.test.ts.
//
// POST /kobo/ask end to end inside the bridge: the claude-code source with the
// fake `claude` (test/fake-claude.ts), the live answer page on /kobo/listen,
// the page history, the conversation and the event log; presses on answer
// pages (the next turn) and on agents' pages (wait_for_action); a new
// document from the tablet and from an agent. Run: npm test.

import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import type { Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, afterEach, before, beforeEach, describe, it } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { createApp } from "../src/app.ts";
import { ASK_BY } from "../src/ask.ts";
import { claudeCodeSource } from "../src/claude-code.ts";
import { memoryEventLog } from "../src/events.ts";
import { CARD_MAX_W, cardWidth, LAYOUT_FENCE, WIDE_CONTENT } from "../src/marks.ts";
import { pagesResult, WIDE_CARDS } from "../src/mcp.ts";
import { Tablet } from "../src/tablet.ts";
import { alive, ANSWER, config, FAKE, inputOf, mcpClient, OWN_CLAUDE_GONE, PNG, proxyTo, readRuns, serve, tabletOptions, until } from "./harness.ts";

let dir: string;
let logFile: string;
let server: Server;
let base: string;
let tablet: Tablet;
let events: ReturnType<typeof memoryEventLog>;
const env: NodeJS.ProcessEnv = { ...process.env };

function newTablet(): Tablet {
  events = memoryEventLog();
  return new Tablet(tabletOptions(events, { cps: 3000, chunk: 6 }));
}

before(async () => {
  chmodSync(FAKE, 0o755);
  dir = mkdtempSync(join(tmpdir(), "bridge-ask-test-"));
  logFile = join(dir, "runs.jsonl");
  env["FAKE_CLAUDE_LOG"] = logFile;
  tablet = newTablet();
  const source = claudeCodeSource({ bin: FAKE, model: "claude-test", effort: "low", system: ["S"], cwd: join(dir, "cwd"), env });
  server = createApp(config({ pageCps: 3000, pageChunk: 6 }), source, proxyTo(() => tablet), { systemPrompt: "S", einkNote: "E" });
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
  env["FAKE_CLAUDE_DELAY_MS"] = "30";
});

function askBody(page: string, extra: Record<string, unknown> = {}): string {
  return JSON.stringify({ page, kind: "blank", change: "ask", number: 1, count: 1, ink: true, removed: [], formState: {}, png: PNG, ...extra });
}

function ask(page: string, extra: Record<string, unknown> = {}) {
  return fetch(`${base}/kobo/ask`, { method: "POST", body: askBody(page, extra) });
}

/** One /kobo/listen, read to the end, with the arrival time of each piece. */
async function listen(have = "") {
  const t0 = performance.now();
  const res = await fetch(`${base}/kobo/listen?have=${encodeURIComponent(have)}`);
  const page = res.headers.get("x-openui-page") ?? "";
  const reader = res.body!.getReader();
  const decoder = new TextDecoder();
  const pieces: Array<{ text: string; at: number }> = [];
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    pieces.push({ text: decoder.decode(value, { stream: true }), at: performance.now() - t0 });
  }
  return {
    page,
    kind: res.headers.get("x-openui-kind"),
    reset: res.headers.get("x-openui-reset"),
    layout: res.headers.get("x-openui-layout"),
    edit: res.headers.get("x-openui-edit"),
    pieces,
    text: pieces.map((p) => p.text).join(""),
  };
}

/** The answer page of an ask, once Claude's answer is whole. */
async function answered(res: Promise<Response>, n: number): Promise<string> {
  const r = await res;
  assert.equal(r.status, 200);
  const id = (await r.text()).trim().split(" ")[1]!;
  await until(() => tablet.asks[n]?.done === true);
  return id;
}

function press(page: string, message: string, extra: Record<string, unknown> = {}) {
  return ask(page, {
    kind: "claude",
    change: "press",
    formState: { dish: "fish" },
    action: { type: "continue_conversation", humanFriendlyMessage: message, params: { pick: 2 } },
    ...extra,
  });
}

function argOf(argv: string[], flag: string): string | undefined {
  const i = argv.indexOf(flag);
  return i >= 0 ? argv[i + 1] : undefined;
}

const mcp = () => mcpClient(base);
const runs = () => readRuns<{ argv: string[]; input: string; pid: number }>(logFile);

/** What the tablet sends when it asks by itself: the user wrote and lifted the pen, with the room left below. */
const AUTO = { auto: true, change: "ink", space: { lines: 7, px: 240, width: 560 } };

describe("POST /kobo/ask", { skip: OWN_CLAUDE_GONE }, () => {
  it("answers with the page id once Claude writes; the page streams live to the tablet", async () => {
    env["FAKE_CLAUDE_DELAY_MS"] = "150";
    const res = await ask("u-1");
    assert.equal(res.status, 200);
    const body = await res.text();
    const id = /^page (\S+)\n$/.exec(body)?.[1];
    assert.ok(id, body);
    assert.equal(tablet.page?.id, id);
    assert.equal(tablet.page?.live, true, "Claude is still writing");
    const got = await listen();
    assert.equal(got.page, id);
    assert.equal(got.text, ANSWER);
    assert.ok(got.pieces.length >= 2, "more than one piece");
    assert.ok(got.pieces[got.pieces.length - 1]!.at - got.pieces[0]!.at >= 150, "pieces come as Claude writes them");
    await until(() => tablet.asks[0]?.done === true);
  });

  it("records the asked page and the answer in the history, and logs without image data", async () => {
    const res = await ask("u-1", { formState: { notes: "(handwriting)" } });
    const id = (await res.text()).trim().split(" ")[1]!;
    await until(() => tablet.asks[0]?.done === true);
    const asked = tablet.record("u-1");
    assert.equal(asked?.png, PNG);
    assert.ok(asked?.askedAt);
    const answer = tablet.record(id);
    assert.equal(answer?.text, ANSWER);
    assert.equal(answer?.answers, "u-1");
    assert.equal(answer?.by, ASK_BY);
    assert.equal(tablet.asks[0]?.answerText, ANSWER);
    assert.match(inputOf(runs().at(-1)!).at(-1)?.text ?? "", /sent you page 1 of 1 .*blank page[\s\S]*Form state: \{"notes":"\(handwriting\)"\}/);
    const evs = events.events().map((e) => e["ev"]);
    assert.deepEqual(evs.filter((e) => e === "ask" || e === "page" || e === "answer"), ["ask", "page", "answer"]);
    assert.ok(!events.lines.some((l) => l.includes(PNG)), "no base64 in the event log");
    const listing = pagesResult(tablet).content[0];
    assert.match(listing?.type === "text" ? listing.text : "", /asked on page 1 \(u-1\)/);
  });

  it("the next ask carries the conversation: the session is resumed", async () => {
    await (await ask("u-1")).text();
    await until(() => tablet.asks[0]?.done === true);
    const sid = runs().at(-1)!.argv[runs().at(-1)!.argv.indexOf("--session-id") + 1];
    await (await ask("u-2")).text();
    await until(() => tablet.asks[1]?.done === true);
    const argv = runs().at(-1)!.argv;
    assert.equal(argv[argv.indexOf("--resume") + 1], sid);
    assert.equal(tablet.conversation().length, 4);
  });

  it("one ask at a time: 409 while Claude answers", async () => {
    env["FAKE_CLAUDE_DELAY_MS"] = "200";
    const first = ask("u-1");
    await sleep(50);
    const second = await ask("u-2");
    assert.equal(second.status, 409);
    assert.match(await second.text(), /already answering/);
    assert.equal((await first).status, 200);
    await until(() => tablet.asks[0]?.done === true);
    // Free again once the answer is whole.
    await until(() => !tablet.page?.live);
    const third = await ask("u-3");
    assert.equal(third.status, 200);
    await third.text();
    await until(() => tablet.asks[1]?.done === true);
  });

  it("400 without the page image, 502 when Claude Code fails before writing", async () => {
    const bad = await fetch(`${base}/kobo/ask`, { method: "POST", body: askBody("u-1", { png: undefined }) });
    assert.equal(bad.status, 400);
    env["FAKE_CLAUDE_MODE"] = "exit1";
    const failed = await ask("u-1");
    assert.equal(failed.status, 502);
    assert.match(await failed.text(), /Invalid API key/);
    assert.equal(tablet.conversation().length, 0, "a failed ask is not part of the conversation");
    assert.ok(events.events().some((e) => e["ev"] === "ask-error"));
  });

  it("an error after Claude wrote keeps the text the marks splitter still held", async () => {
    // The answer ends in "``", which could still have been the start of a marks fence: the splitter holds it.
    const file = join(dir, "held.txt");
    writeFileSync(file, 'root = Card([t])\nt = TextContent("Bom dia")\n``');
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_MODE"] = "error-result";
    try {
      const res = await ask("u-1");
      const id = (await res.text()).trim().split(" ")[1]!;
      await until(() => events.events().some((e) => e["ev"] === "ask-error"));
      await until(() => tablet.record(id)?.text.endsWith("``") === true);
      assert.equal(tablet.record(id)?.text, 'root = Card([t])\nt = TextContent("Bom dia")\n``');
    } finally {
      delete env["FAKE_CLAUDE_TEXT"];
    }
  });

  it("a newer page (an agent's show) stops Claude's answer and ends the live page", async () => {
    env["FAKE_CLAUDE_MODE"] = "hang";
    const res = await ask("u-1");
    const id = (await res.text()).trim().split(" ")[1]!;
    const listening = listen();
    await sleep(100);
    tablet.setPage('root = Card([TextContent("from an agent")])', "mcp show");
    const got = await listening;
    assert.equal(got.page, id);
    assert.equal(got.text, ANSWER.split("\n")[0] + "\n", "what Claude wrote so far, then the end");
    await until(() => events.events().some((e) => e["ev"] === "ask-error"));
    const err = events.events().find((e) => e["ev"] === "ask-error");
    assert.match(String(err?.["message"]), /newer page/);
    assert.equal(tablet.asks[0]?.done, false);
  });

  it("an answer page goes out with X-OpenUI-Kind: answer, an agent's page with agent", async () => {
    const id = await answered(ask("u-1"), 0);
    const got = await listen();
    assert.equal(got.page, id);
    assert.equal(got.kind, "answer");
    assert.equal(tablet.isAnswerPage(id), true);
    tablet.setPage('root = Card([TextContent("from an agent")])', "mcp show");
    const agent = await listen(id);
    assert.equal(agent.kind, "agent");
    assert.equal(tablet.isAnswerPage(agent.page), false);
  });

  it("the tablet dropping the request before Claude writes cancels the turn", async () => {
    env["FAKE_CLAUDE_MODE"] = "slow-first";
    const ac = new AbortController();
    const p = fetch(`${base}/kobo/ask`, { method: "POST", body: askBody("u-1"), signal: ac.signal }).catch(() => "aborted");
    await until(() => runs().length > 0 && tablet.asks.length === 1);
    const before = runs().length;
    ac.abort();
    assert.equal(await p, "aborted");
    await until(() => events.events().some((e) => e["ev"] === "ask-error"));
    assert.equal(runs().length, before);
    // The bridge is free for the next ask.
    env["FAKE_CLAUDE_MODE"] = "ok";
    const next = await ask("u-2");
    assert.equal(next.status, 200);
    await next.text();
    await until(() => tablet.asks[1]?.done === true);
  });

  it("an auto ask: the user writes more before the first text, the tablet drops the request, the claude child is killed", async () => {
    env["FAKE_CLAUDE_MODE"] = "slow-first";
    const before = runs().length;
    const ac = new AbortController();
    const p = fetch(`${base}/kobo/ask`, { method: "POST", body: askBody("u-1", AUTO), signal: ac.signal }).catch(() => "aborted");
    await until(() => runs().length > before && tablet.asks.length === 1);
    const pid = runs().at(-1)!.pid;
    const running = alive(pid);
    ac.abort();
    assert.ok(running, "the claude child ran while Claude thought");
    assert.equal(await p, "aborted");
    await until(() => events.events().some((e) => e["ev"] === "ask-error"));
    assert.match(String(events.events().find((e) => e["ev"] === "ask-error")?.["message"]), /^cancelled: the tablet dropped the request/);
    await until(() => !alive(pid), 4000);
    assert.equal(tablet.page, undefined, "no answer page");
    assert.equal(tablet.conversation().length, 0);
  });

  it("an auto ask with space: the ask line logs auto and lines; the user turn says where the answer goes and how much fits", async () => {
    await answered(ask("u-1", AUTO), 0);
    const ev = events.events().find((e) => e["ev"] === "ask");
    assert.equal(ev?.["auto"], true);
    assert.equal(ev?.["lines"], 7);
    assert.equal(ev?.["to"], "background");
    const note = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.match(note, /The user wrote by hand on page 1 of 1 of their tablet document and lifted the pen, so the tablet sent the page by itself \(no button\)/);
    assert.match(note, /Your answer appears directly under the user's handwriting on this page; their writing is in the image\./);
    assert.ok(note.includes("About 7 short lines fit below the user's writing (240 px at this page's type size)"), note);
    assert.match(note, /Refer to the user's words briefly when it helps; never restate their question\./);
    // Without auto and space: neutral wording, no room line, and no auto or lines in the log.
    await answered(ask("u-2"), 1);
    const plain = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.match(plain, /^The user sent you page 1 of 1 of their tablet document/);
    assert.ok(!plain.includes("short lines fit"));
    assert.ok(plain.includes("Your answer appears directly under the user's handwriting"));
    const ev2 = events.events().filter((e) => e["ev"] === "ask").at(-1);
    assert.deepEqual([ev2?.["auto"], ev2?.["lines"]], [undefined, undefined]);
  });
});

describe("an ask from the canvas", { skip: OWN_CLAUDE_GONE }, () => {
  it("asks for a new page placed beside the writing, with the region's width; the log says canvas", async () => {
    await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const ev = events.events().find((e) => e["ev"] === "ask");
    assert.equal(ev?.["canvas"], true);
    const note = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.match(note, /This page is a card on the user's canvas; their writing is in the image\./);
    assert.match(note, /Answer with a whole new page \(plain OpenUI Lang, no openui-edit fence\): the tablet places it as a new card beside their writing\./);
    assert.ok(note.includes("It is placed about 560 px wide, and about 7 short lines fit"), note);
    assert.ok(
      note.includes(
        "It may continue past the edge of the screen, because the user pans to read it; still keep it compact when you can.",
      ),
      note,
    );
    assert.ok(!note.includes("Your answer appears directly under the user's handwriting"), note);
  });

  it("an underlined ask that replaces an answer: Claude rewrites that answer page as an edit, in place", async () => {
    const a = await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const res = await ask("u-1", { ...AUTO, canvas: true, underline: true, replace: a });
    assert.equal(res.status, 200);
    assert.equal(await res.text(), `edit ${a}\n`, "the answer is an edit of the answer page, not a new page");
    await until(() => tablet.asks[1]?.done === true);
    const note = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.match(note, /The user underlined what they wrote on page 1 of 1 of their tablet document to ask you \(no button\)/);
    assert.ok(note.includes(`This replaces your earlier answer on page ${a}`), note);
    assert.match(note, /write the whole answer again as one openui-edit block of page \S+: re-declare root with all its parts/);
    assert.ok(!note.includes("Answer with a whole new page"), note);
    const edit = tablet.record(a)?.pending?.at(-1);
    assert.ok(edit, "an edit of the answer page is on its way");
    assert.equal(edit.page, a);
    assert.equal(edit.text, ANSWER, "Claude's plain page is the whole patch");
    assert.equal(tablet.asks[1]?.answer, a);
    const ev = events.events().filter((e) => e["ev"] === "ask").at(-1);
    assert.deepEqual([ev?.["underline"], ev?.["replace"]], [true, a]);
    assert.equal(events.events().filter((e) => e["ev"] === "answer").at(-1)?.["to"], "u-1");
  });

  it("an underlined ask without an answer to replace (or naming no known page) asks for a new page as before", async () => {
    const res = await ask("u-1", { ...AUTO, canvas: true, underline: true, replace: "no-such-page" });
    assert.match(await res.text(), /^page \S+\n$/);
    await until(() => tablet.asks[0]?.done === true);
    const note = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.match(note, /The user underlined what they wrote/);
    assert.ok(!note.includes("replaces your earlier answer"), note);
    assert.match(note, /Answer with a whole new page/);
  });

  it("a press on a canvas card asks for a new page too; a paper ask never mentions the canvas", async () => {
    const a = await answered(ask("u-1", { canvas: true }), 0);
    await answered(press(a, "More", { number: 2, count: 2, canvas: true }), 1);
    const note = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.match(note, /This page is a card on the user's canvas: answer with a whole new page/);
    await answered(ask("u-3"), 2);
    const plain = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.ok(!plain.includes("canvas"), plain);
    assert.equal(events.events().filter((e) => e["ev"] === "ask").at(-1)?.["canvas"], undefined);
  });
});

describe("the bridge's Claude asks for a wide card (openui-layout block)", { skip: OWN_CLAUDE_GONE }, () => {
  /** Claude's answer is `text`, streamed `chunk` characters at a time. */
  function answerWith(name: string, text: string, chunk = 40) {
    const file = join(dir, name);
    writeFileSync(file, text);
    env["FAKE_CLAUDE_TEXT"] = file;
    env["FAKE_CLAUDE_CHUNK"] = String(chunk);
    env["FAKE_CLAUDE_DELAY_MS"] = "2";
  }
  const block = (body: string) => `${LAYOUT_FENCE}\n${body}\n\`\`\`\n`;
  afterEach(() => {
    delete env["FAKE_CLAUDE_TEXT"];
    delete env["FAKE_CLAUDE_CHUNK"];
  });

  it('a block {"width":"full"}: the answer page goes out with X-OpenUI-Layout {"width":"full"}, the block stripped', async () => {
    answerWith("full.oui", block('{"width": "full"}') + ANSWER);
    const id = await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const got = await listen();
    assert.equal(got.page, id);
    assert.equal(got.layout, '{"width":"full"}');
    assert.equal(got.text, ANSWER, "the block is not part of the page");
    assert.deepEqual(tablet.page?.layout, { width: "full" });
    assert.ok(tablet.asks[0]!.answerText!.startsWith(`${LAYOUT_FENCE}\n{"width":"full"}\n\`\`\`\n`), "the conversation keeps it");
  });

  it("a block with a width in px: that width; the block may be on one line", async () => {
    answerWith("px.oui", block('{"width":1100}') + ANSWER);
    await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const got = await listen();
    assert.equal(got.layout, '{"width":1100}');
    assert.equal(got.text, ANSWER);
    tablet.close();
    tablet = newTablet();
    answerWith("one-line.oui", `${LAYOUT_FENCE} {"width": 1100}\`\`\`\n${ANSWER}`);
    await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const one = await listen();
    assert.equal(one.layout, '{"width":1100}');
    assert.equal(one.text, ANSWER);
  });

  it("an invalid block gives no width (the same rule as show's layout.width), and is stripped too", async () => {
    for (const body of ['{"width":100}', `{"width":${CARD_MAX_W + 1}}`, '{"width":500.5}', '{"width":"wide"}', '{"width":"FULL"}', '{"width":null}', "{}", "[1100]", "not json"]) {
      tablet.close();
      tablet = newTablet();
      answerWith("bad.oui", block(body) + ANSWER);
      await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
      const got = await listen();
      assert.equal(got.layout, null, body);
      assert.equal(got.text, ANSWER, body);
      assert.equal(tablet.page?.layout, undefined, body);
    }
    // One rule: the validator the block uses refuses what show refuses.
    for (const w of [100, CARD_MAX_W + 1, 500.5, "wide", "FULL", null, { px: 900 }]) assert.equal(cardWidth(w), undefined, JSON.stringify(w));
    for (const w of [320, 1168, CARD_MAX_W, "full"] as const) assert.equal(cardWidth(w), w);
  });

  it("no block: no width, and the page starts at once (no wait for a block)", async () => {
    answerWith("plain.oui", ANSWER);
    await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const got = await listen();
    assert.equal(got.layout, null);
    assert.equal(got.text, ANSWER);
    // The first piece decides: "r" cannot start a block, so the page opens with it.
    tablet.close();
    tablet = newTablet();
    env["FAKE_CLAUDE_MODE"] = "hang"; // the first piece, then nothing
    answerWith("hang.oui", ANSWER, 1);
    const res = await ask("u-1", { ...AUTO, canvas: true });
    assert.match(await res.text(), /^page \S+\n$/);
    assert.equal(tablet.page?.text, "r");
    tablet.setPage('root = Card([TextContent("from an agent")])', "mcp show"); // stops the hanging turn
    await until(() => events.events().some((e) => e["ev"] === "ask-error"));
  });

  it("streamed in pieces of any size: the same width and text", async () => {
    const whole = `\n${block('{"width":"full"}')}${ANSWER}`;
    for (const chunk of [1, 2, 3, 5, 17]) {
      tablet.close();
      tablet = newTablet();
      answerWith("pieces.oui", whole, chunk);
      await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
      const got = await listen();
      assert.equal(got.layout, '{"width":"full"}', `chunk ${chunk}`);
      assert.equal(got.text, ANSWER, `chunk ${chunk}`);
    }
  });

  it("an edit of the asked card: the block is stripped, and the card keeps its size (only a new page or a rethink takes it)", async () => {
    answerWith("edit.oui", `${block('{"width":"full"}')}\`\`\`openui-edit\nroot = Card([t])\n\`\`\`\n`);
    tablet.setPage("root = Card([t])\nt = TextContent(\"x\")\n", "test");
    const asked = tablet.page!.id;
    const res = await ask(asked, { ...AUTO, canvas: true, kind: "claude" });
    assert.equal(await res.text(), `edit ${asked}\n`, "an edit of the asked card");
    await until(() => tablet.asks[0]?.done === true);
    const edit = tablet.record(asked)?.pending?.at(-1);
    assert.equal(edit?.text, "```openui-edit\nroot = Card([t])\n```\n", "the block is not part of the edit");
    assert.equal(edit?.layout, undefined, "the asked card keeps its size");
  });

  it("a rethink (replace) with a block: the edit of the answer card carries the width", async () => {
    const a = await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    answerWith("rethink.oui", block('{"width":"full"}') + ANSWER, 4);
    const res = await ask("u-1", { ...AUTO, canvas: true, underline: true, replace: a });
    assert.equal(await res.text(), `edit ${a}\n`);
    await until(() => tablet.asks[1]?.done === true);
    const edit = tablet.record(a)?.pending?.at(-1);
    assert.equal(edit?.text, ANSWER, "the whole answer again, without the block");
    assert.deepEqual(edit?.layout, { width: "full" });
    const first = await listen();
    assert.equal(first.page, a);
    const got = await listen(a);
    assert.equal(got.edit, a, "the edit of the answer card");
    assert.equal(got.layout, '{"width":"full"}');
    assert.equal(got.text, ANSWER);
  });

  it("a paper ask ignores the block (stripped, no width)", async () => {
    answerWith("paper.oui", block('{"width":"full"}') + ANSWER);
    await answered(ask("u-1", AUTO), 0);
    const got = await listen();
    assert.equal(got.layout, null);
    assert.equal(got.text, ANSWER);
  });

  it("tells the canvas Claude when to start with the block, with the same rule as WIDE_CARDS; paper asks are not told", async () => {
    assert.ok(WIDE_CARDS.includes(WIDE_CONTENT), "one rule for agents and the bridge's Claude");
    await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    const note = inputOf(runs().at(-1)!).at(-1)?.text ?? "";
    assert.ok(note.includes(`Start with \`\`\`openui-layout {"width": "full"}\`\`\` only for wide content: ${WIDE_CONTENT}`), note);
    await answered(press(tablet.asks[0]!.answer!, "More", { number: 2, count: 2, canvas: true }), 1);
    assert.ok((inputOf(runs().at(-1)!).at(-1)?.text ?? "").includes("openui-layout"), "a press on a canvas card too");
    await answered(ask("u-3", AUTO), 2);
    assert.ok(!(inputOf(runs().at(-1)!).at(-1)?.text ?? "").includes("openui-layout"), "not on paper");
  });

  it("a rethink on the canvas is told about the block too", async () => {
    const a = await answered(ask("u-1", { ...AUTO, canvas: true }), 0);
    await answered(ask("u-1", { ...AUTO, canvas: true, underline: true, replace: a }), 1);
    assert.ok((inputOf(runs().at(-1)!).at(-1)?.text ?? "").includes("openui-layout"));
  });
});

describe("a page answers whoever wrote it", { skip: OWN_CLAUDE_GONE }, () => {
  it("a press on an answer page is the next turn: the session is resumed, the answer streams as a new page", async () => {
    const a = await answered(ask("u-1"), 0);
    const sid = argOf(runs().at(-1)!.argv, "--session-id");
    const before = runs().length;
    const b = await answered(press(a, "Fish, please", { number: 2, count: 2 }), 1);
    assert.notEqual(b, a);
    assert.equal(runs().length, before + 1, "one Claude Code run for the press");
    const run = runs().at(-1)!;
    assert.equal(argOf(run.argv, "--resume"), sid, "the conversation's session is resumed");
    const content = inputOf(run);
    assert.deepEqual(content.map((c) => c.type), ["image", "text"], "only the new turn: the page image, then the press");
    assert.match(content[1]!.text ?? "", /answered on your page \(page 2 of 2[^)]*\) with the pen: continue_conversation "Fish, please"/);
    assert.match(content[1]!.text ?? "", /Params: \{"pick":2\}[\s\S]*Form state: \{"dish":"fish"\}/);
    const rec = tablet.record(b);
    assert.equal(rec?.answers, a);
    assert.equal(rec?.press, "Fish, please");
    assert.equal(tablet.record(a)?.formState !== undefined, true, "the press's form state is kept on the page");
    assert.equal(tablet.conversation().length, 4);
    // Pages come in order: the tablet that has the first answer gets the second.
    const first = await listen();
    assert.equal(first.page, a);
    const got = await listen(a);
    assert.equal(got.page, b);
    assert.equal(got.kind, "answer");
    const ev = events.events().filter((e) => e["ev"] === "ask").at(-1);
    assert.equal(ev?.["action"], "continue_conversation");
    assert.equal(ev?.["message"], "Fish, please");
    const listing = pagesResult(tablet).content[0];
    assert.match(listing?.type === "text" ? listing.text : "", /when the user pressed "Fish, please" on page \d+ \(/);
  });

  it("a press on an answer page that comes as POST /kobo/action goes to Claude, not to wait_for_action", async () => {
    const a = await answered(ask("u-1"), 0);
    const sid = argOf(runs().at(-1)!.argv, "--session-id");
    const res = await fetch(`${base}/kobo/action`, {
      method: "POST",
      body: JSON.stringify({ page: a, type: "continue_conversation", humanFriendlyMessage: "More", params: {}, formState: {}, ink: [], pagePng: PNG }),
    });
    assert.equal(res.status, 200);
    await until(() => tablet.asks[1]?.done === true);
    assert.equal(argOf(runs().at(-1)!.argv, "--resume"), sid);
    assert.equal(tablet.record(tablet.asks[1]!.answer!)?.press, "More");
    assert.ok(!events.events().some((e) => e["ev"] === "action"), "no action for the agents");
    const wait = await tablet.waitForAction(50);
    assert.equal(wait.kind, "timeout", "wait_for_action does not get it");
  });

  it("a press on an agent's page still reaches wait_for_action, and Claude does not run", async () => {
    const page = tablet.setPage('root = Card([Buttons([Button("Yes", Action([@ToAssistant("Yes")]))])])', "mcp ask");
    const before = runs().length;
    const waiting = tablet.waitForAction(3000);
    const res = await fetch(`${base}/kobo/action`, {
      method: "POST",
      body: JSON.stringify({ page: page.id, type: "continue_conversation", humanFriendlyMessage: "Yes", formState: {}, ink: [] }),
    });
    assert.equal(res.status, 200);
    const got = await waiting;
    assert.equal(got.kind, "action");
    assert.equal(got.kind === "action" ? got.action.humanFriendlyMessage : "", "Yes");
    await sleep(100);
    assert.equal(runs().length, before, "no Claude Code run");
    assert.equal(tablet.asks.length, 0);
  });

  it("a press without a page image is still a turn; a bad action is refused", async () => {
    const a = await answered(ask("u-1"), 0);
    const b = await answered(press(a, "Go", { png: undefined }), 1);
    assert.ok(b);
    assert.match(inputOf(runs().at(-1)!).at(-1)?.text ?? "", /No image of the page came with it/);
    const bad = await ask(a, { action: { humanFriendlyMessage: "x" } });
    assert.equal(bad.status, 400);
    assert.match(await bad.text(), /action\.type/);
  });
});

describe("new document", { skip: OWN_CLAUDE_GONE }, () => {
  it("from the tablet: the bridge drops its history, the asks and the session; the next Ask is a new conversation", async () => {
    await answered(ask("u-1"), 0);
    const a2 = await answered(press(tablet.asks[0]!.answer!, "Again"), 1);
    assert.ok(a2);
    const res = await fetch(`${base}/kobo/new-document`, { method: "POST", body: JSON.stringify({ archived: 3, archives: 2, doc: "1797084245" }) });
    assert.equal(res.status, 200);
    assert.equal(tablet.pages.length, 0);
    assert.equal(tablet.asks.length, 0);
    assert.equal(tablet.page, undefined);
    assert.equal(tablet.conversation().length, 0);
    const ev = events.events().filter((e) => e["ev"] === "new-document");
    assert.equal(ev.length, 1);
    assert.equal(ev[0]?.["by"], "tablet");
    assert.equal(ev[0]?.["archived"], 3);
    assert.equal(ev[0]?.["pages"], 3);
    assert.equal(ev[0]?.["reset"], undefined, "the tablet already did it: no token for it");
    // A retried POST for the same new document does nothing.
    await fetch(`${base}/kobo/new-document`, { method: "POST", body: JSON.stringify({ archived: 3, doc: "1797084245" }) });
    assert.equal(events.events().filter((e) => e["ev"] === "new-document").length, 1);
    // An idle listen waits for Claude, as on a fresh install.
    const idle = await listen("");
    assert.equal(idle.page, "none");
    // The next Ask starts a new session with no earlier turns.
    await answered(ask("u-9"), 0);
    const run = runs().at(-1)!;
    assert.ok(argOf(run.argv, "--session-id") !== undefined && !run.argv.includes("--resume"));
    assert.ok(!inputOf(run).some((c) => c.text?.includes("The conversation so far")));
  });

  it("while Claude writes: the answer stops and its page is dropped", async () => {
    env["FAKE_CLAUDE_MODE"] = "hang";
    const res = await ask("u-1");
    const id = (await res.text()).trim().split(" ")[1]!;
    const listening = listen();
    await sleep(100);
    await fetch(`${base}/kobo/new-document`, { method: "POST", body: JSON.stringify({ archived: 1, doc: "e2" }) });
    const got = await listening;
    assert.equal(got.page, id);
    assert.equal(got.text, ANSWER.split("\n")[0] + "\n", "the listen ends with what was written");
    await until(() => events.events().some((e) => e["ev"] === "ask-error"));
    assert.match(String(events.events().find((e) => e["ev"] === "ask-error")?.["message"]), /new document/);
    assert.equal(tablet.pages.length, 0);
    // Free for the next ask.
    env["FAKE_CLAUDE_MODE"] = "ok";
    await answered(ask("u-2"), 0);
  });

  it("from an agent (new_document): the bridge resets, forgets the session, and the tablet hears it on listen", async () => {
    await answered(ask("u-1"), 0);
    const held = listen(tablet.page!.id); // the tablet has the page: this listen is held
    await sleep(50);
    const client = await mcp();
    const r = (await client.callTool({ name: "new_document", arguments: {} })) as CallToolResult;
    const text = r.content.map((c) => (c.type === "text" ? c.text : "")).join("");
    assert.match(text, /New document started\. The bridge dropped 2 pages and 1 ask\. The tablet is connected/);
    const got = await held;
    assert.equal(got.page, "none", "the held listen ended at once");
    const again = await listen("");
    assert.ok(again.reset, "every listen answer now carries the reset token");
    const ev = events.events().find((e) => e["ev"] === "new-document");
    assert.equal(ev?.["by"], "mcp");
    assert.equal(ev?.["reset"], again.reset);
    // The tablet reports its archive for that token: a log line, no second reset.
    await fetch(`${base}/kobo/new-document`, { method: "POST", body: JSON.stringify({ archived: 2, archives: 4, reset: again.reset }) });
    assert.equal(events.events().filter((e) => e["ev"] === "new-document").length, 1);
    assert.equal(events.events().find((e) => e["ev"] === "document-archived")?.["archived"], 2);
    // The next Ask starts a new conversation.
    await answered(ask("u-2"), 0);
    assert.ok(!runs().at(-1)!.argv.includes("--resume"));
    await client.close();
  });
});
