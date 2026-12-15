// Claude Code channel sessions inside the bridge (src/channel.ts): the
// routing order of a tablet ask (a listening agent, else the channel session
// active last, else the queue; never the bridge's own Claude), the queue that
// a session gets when it opens, the GET /channel stream and its events, the
// "most recently active" rule, and an edit_page that answers a pushed ask.
// The stdio side (the capability, the stdout lines, a takeover) is in
// stdio.test.ts. Run: npm test.

import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, rmSync } from "node:fs";
import type { Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, beforeEach, describe, it } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { createApp } from "../src/app.ts";
import { ASK_BY } from "../src/ask.ts";
import { Channels, SESSION_HEADER, type ChannelEvent } from "../src/channel.ts";
import { claudeCodeSource } from "../src/claude-code.ts";
import { channelSetting } from "../src/config.ts";
import { memoryEventLog } from "../src/events.ts";
import { channelSession, loadsChannel } from "../src/stdio.ts";
import { Tablet } from "../src/tablet.ts";
import { config, FAKE, mcpClient, PNG, proxyTo, readRuns, serve, tabletOptions, text, until } from "./harness.ts";

const PAGE = 'root = Card([head, b])\nhead = CardHeader("Lunch", "Pick one")\nb = Buttons([Button("Yes", Action([@ToAssistant("Yes")]))])';
const PICKUP = 300;

let dir: string;
let logFile: string;
let server: Server;
let base: string;
let tablet: Tablet;
let events: ReturnType<typeof memoryEventLog>;
const env: NodeJS.ProcessEnv = { ...process.env };
const streams: AbortController[] = [];

function newTablet(): Tablet {
  events = memoryEventLog();
  return new Tablet(tabletOptions(events, { agentGraceMs: PICKUP, agentPickupMs: PICKUP }));
}

before(async () => {
  chmodSync(FAKE, 0o755);
  dir = mkdtempSync(join(tmpdir(), "bridge-channel-test-"));
  logFile = join(dir, "runs.jsonl");
  env["FAKE_CLAUDE_LOG"] = logFile;
  env["FAKE_CLAUDE_MODE"] = "ok";
  tablet = newTablet();
  // A reply source that would answer: the tests show that it never does.
  const source = claudeCodeSource({ bin: FAKE, model: "claude-test", effort: "low", system: ["S"], cwd: join(dir, "cwd"), env });
  server = createApp(config(), source, proxyTo(() => tablet), { systemPrompt: "S", einkNote: "E" });
  base = await serve(server);
});

after(() => {
  for (const s of streams) s.abort();
  tablet.close();
  server.closeAllConnections();
  server.close();
  rmSync(dir, { recursive: true, force: true });
});

beforeEach(() => {
  for (const s of streams.splice(0)) s.abort();
  tablet.close();
  tablet = newTablet();
});

function askBody(page: string, extra: Record<string, unknown> = {}): string {
  return JSON.stringify({ page, kind: "blank", change: "ink", number: 1, count: 1, ink: true, removed: [], formState: {}, png: PNG, auto: true, ...extra });
}

async function ask(page: string, extra: Record<string, unknown> = {}): Promise<string> {
  const res = await fetch(`${base}/kobo/ask`, { method: "POST", body: askBody(page, extra) });
  assert.equal(res.status, 200);
  return res.text();
}

/** A session's channel stream: the events it got so far. */
async function channel(session: string): Promise<{ got: ChannelEvent[] }> {
  const ctl = new AbortController();
  streams.push(ctl);
  const res = await fetch(`${base}/channel?session=${session}`, { signal: ctl.signal });
  assert.equal(res.status, 200);
  assert.match(res.headers.get("content-type") ?? "", /text\/event-stream/);
  const out = { got: [] as ChannelEvent[] };
  void (async () => {
    const reader = res.body!.getReader();
    const decoder = new TextDecoder();
    let buf = "";
    try {
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        let i = buf.indexOf("\n\n");
        while (i >= 0) {
          const block = buf.slice(0, i);
          buf = buf.slice(i + 2);
          const data = block.split("\n").filter((l) => l.startsWith("data: ")).map((l) => l.slice(6)).join("\n");
          if (data !== "") out.got.push(JSON.parse(data) as ChannelEvent);
          i = buf.indexOf("\n\n");
        }
      }
    } catch {
      // aborted
    }
  })();
  await until(() => tablet.channels.size > 0);
  return out;
}

/** One raw MCP request from a front of `session` (it carries X-OpenUI-Session). */
async function mcpFrom(session: string): Promise<void> {
  const res = await fetch(`${base}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream", [SESSION_HEADER]: session },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }),
  });
  await res.text();
}

const runs = () => readRuns<{ argv: string[] }>(logFile);

/** The tablet's listens until one brings an edit: its id, X-OpenUI-Kind and X-OpenUI-Edit. */
async function listenForEdit(): Promise<{ id: string | null; kind: string | null; edit: string | null }> {
  let have = "";
  for (;;) {
    const res = await fetch(`${base}/kobo/listen?have=${encodeURIComponent(have)}`);
    const got = { id: res.headers.get("x-openui-page"), kind: res.headers.get("x-openui-kind"), edit: res.headers.get("x-openui-edit") };
    await res.text();
    if (got.edit !== null) return got;
    if (got.id !== null && got.id !== "none") have = got.id;
  }
}

describe("routing a tablet ask", () => {
  it("nobody listens and no session is open: queued, the tablet hears queued; the bridge's own Claude never runs", async () => {
    const before = runs().length;
    assert.equal(await ask("kobo-1"), "queued\n");
    await sleep(100);
    assert.equal(runs().length, before, "the bridge's own Claude did not run");
    assert.deepEqual(tablet.channelState.queued, ["kobo-1"]);
    assert.equal(events.events().find((e) => e["ev"] === "ask")?.["to"], "queued");
    assert.ok(tablet.record("kobo-1")?.askedAt, "the asked page is recorded");
  });

  it("a session that opens gets the queued asks, oldest first; a newer ask about the same page replaces the older", async () => {
    await ask("kobo-1");
    await ask("kobo-2", { number: 2, count: 2 });
    await ask("kobo-1", { underline: true });
    const s = await channel("s1");
    await until(() => s.got.length === 2);
    assert.deepEqual(s.got.map((e) => e.meta["page_id"]), ["kobo-2", "kobo-1"]);
    assert.equal(s.got[1]!.meta["kind"], "underline");
    assert.deepEqual(tablet.channelState.queued, []);
    assert.ok(events.events().some((e) => e["ev"] === "ask-push" && e["session"] === "s1"));
  });

  it("with a session open, an ask is pushed at once and the tablet hears agent; the event has the wait_for_action text", async () => {
    const s = await channel("s1");
    assert.equal(await ask("kobo-3"), "agent\n");
    await until(() => s.got.length === 1);
    const ev = s.got[0]!;
    assert.deepEqual(ev.meta, { page: "1", page_id: "kobo-3", kind: "writing" });
    for (const k of Object.keys(ev.meta)) assert.match(k, /^[A-Za-z0-9_]+$/, "meta keys are identifiers");
    assert.match(ev.content, /^The user wrote by hand and lifted the pen on the Kobo tablet, page 1 \(kobo-3\)\. Answer on the tablet, not here: read_page\(page=1\) to see it/);
    assert.match(ev.content, /The user wrote by hand on page 1 \(kobo-3\), a blank page and lifted the pen, so the tablet sent the page by itself/);
    assert.match(ev.content, /Answer on that page: edit_page\(page=1, patch\) with your whole reply as the patch/);
    assert.match(ev.content, /This message has no image: read_page\(page=1\) shows the page as the user sees it/);
    assert.match(ev.content, /"type": "ask"/);
    assert.equal(events.events().find((e) => e["ev"] === "ask")?.["to"], "channel");
    assert.equal(tablet.record("kobo-3")?.readAt, undefined, "a channel event does not count as seeing the page");
  });

  it("a listening agent comes first: wait_for_action gets the ask, the session gets nothing", async () => {
    const s = await channel("s1");
    const client = await mcpClient(base);
    const waiting = client.callTool({ name: "wait_for_action", arguments: { timeout_s: 5 } });
    await until(() => tablet.agentListening);
    await sleep(50);
    assert.equal(await ask("kobo-4"), "agent\n");
    assert.match(text(await waiting), /"type": "ask"/);
    await sleep(100);
    assert.equal(s.got.length, 0);
    await client.close();
  });

  it("an agent that stopped listening: after the pickup time the ask goes to the session", async () => {
    const s = await channel("s1");
    const client = await mcpClient(base);
    await client.callTool({ name: "wait_for_action", arguments: { timeout_s: 1 } }); // listens PICKUP ms more
    const t0 = performance.now();
    assert.equal(await ask("kobo-5"), "agent\n");
    assert.ok(performance.now() - t0 >= PICKUP * 0.9, "it waited for the agent first");
    await until(() => s.got.length === 1);
    await client.close();
  });

  it("wait_for_action takes an ask that waits for a Claude session", async () => {
    assert.equal(await ask("kobo-6"), "queued\n");
    const client = await mcpClient(base);
    const r = text(await client.callTool({ name: "wait_for_action", arguments: { timeout_s: 2 } }));
    assert.match(r, /kobo-6/);
    assert.match(r, /"type": "ask"/);
    assert.deepEqual(tablet.channelState.queued, []);
    await client.close();
  });

  it("the session active last gets the push: an MCP request, or opening its stream", async () => {
    const a = await channel("sa");
    const b = await channel("sb");
    await ask("kobo-7");
    await until(() => b.got.length === 1);
    assert.equal(a.got.length, 0, "b opened last");
    await sleep(5);
    await mcpFrom("sa");
    await ask("kobo-8", { number: 2, count: 2 });
    await until(() => a.got.length === 1);
    assert.equal(a.got[0]!.meta["page_id"], "kobo-8");
    assert.equal(b.got.length, 1);
  });

  it("a session whose stream closed is no longer a target: the next ask is queued", async () => {
    await channel("s1");
    for (const s of streams.splice(0)) s.abort();
    await until(() => tablet.channels.size === 0);
    assert.equal(await ask("kobo-9"), "queued\n");
  });

  it("edit_page on the asked page answers a pushed ask; a rethink is keyed on the page it replaces", async () => {
    const s = await channel("s1");
    const old = tablet.setPage(PAGE, "mcp show");
    await ask("kobo-10", { number: 2, count: 2, underline: true, replace: old.id, canvas: true });
    await until(() => s.got.length === 1);
    assert.equal(s.got[0]!.meta["replace"], old.id);
    assert.match(s.got[0]!.content, new RegExp(`This replaces your earlier answer on page 1 \\(${old.id}\\)`));
    assert.deepEqual(tablet.channelState.unanswered, [old.id]);
    const client = await mcpClient(base);
    await client.callTool({ name: "edit_page", arguments: { page: 1, patch: 'head = CardHeader("New")' } });
    assert.deepEqual(tablet.channelState.unanswered, []);
    const answer = events.events().find((e) => e["ev"] === "answer");
    assert.deepEqual([answer?.["page"], answer?.["to"], answer?.["via"]], ["kobo-10", old.id, "channel"]);
    await client.close();
  });

  it("a press on the agent's own page that no call waits for goes to the session, not to the unread actions", async () => {
    const s = await channel("s1");
    const own = tablet.setPage(PAGE, "mcp show");
    const res = await fetch(`${base}/kobo/action`, {
      method: "POST",
      body: JSON.stringify({ page: own.id, type: "continue_conversation", humanFriendlyMessage: "Yes", params: {}, formState: {}, ink: [] }),
    });
    assert.equal(res.status, 200);
    await until(() => s.got.length === 1);
    assert.equal(s.got[0]!.meta["kind"], "action");
    assert.match(s.got[0]!.content, /The user acted on page 1 \(\S+\): continue_conversation "Yes"/);
    const r = await tablet.waitForAction(50);
    assert.equal(r.kind, "timeout", "it is not also waiting as unread");
  });

  it("a press on an answer page of the bridge's Claude that came as /kobo/action is routed as an ask", async () => {
    const s = await channel("s1");
    const answer = tablet.openPage(ASK_BY, undefined, { answers: "u-1" });
    answer.append(PAGE);
    answer.end();
    const res = await fetch(`${base}/kobo/action`, {
      method: "POST",
      body: JSON.stringify({ page: answer.page.id, type: "continue_conversation", humanFriendlyMessage: "Tell me more", params: {}, formState: {}, ink: [], pagePng: PNG }),
    });
    assert.equal(res.status, 200);
    await until(() => s.got.length === 1);
    assert.equal(s.got[0]!.meta["kind"], "press");
    assert.match(s.got[0]!.content, /The user pressed "Tell me more" \(continue_conversation\) on page 1 \(\S+\), a page the bridge's Claude wrote; it comes to your session over the tablet channel/);
    assert.equal(tablet.asks.length, 0, "no turn for the bridge's Claude");
  });

  it("edit_page that answers a pushed ask is an answer: a press on that page reaches the session as an ask, not stale", async () => {
    const s = await channel("s1");
    assert.equal(await ask("kobo-12"), "agent\n");
    await until(() => s.got.length === 1);
    const client = await mcpClient(base);
    // The tablet: one listen gets the edit, then it reports the merged page (as hosts/koreader does).
    const reply = 'root = Card([h, f])\nh = CardHeader("Ten days left")\nf = FollowUpBlock([a])\na = FollowUpItem("Gift ideas?")';
    const editing = client.callTool({ name: "edit_page", arguments: { page: 1, patch: reply } });
    const got = await listenForEdit();
    assert.equal(got.edit, "kobo-12");
    assert.equal(got.kind, "answer", "the edit answers the user's ask, so the tablet marks the page as an answer page");
    await fetch(`${base}/kobo/page`, {
      method: "POST",
      body: JSON.stringify({ page: "kobo-12", kind: "claude", change: "edit", ink: true, removed: [], edit: got.id, text: reply }),
    });
    assert.doesNotMatch(text(await editing), /error/i);
    assert.equal(tablet.isAnswerPage("kobo-12"), true);
    // A press on it as the tablet sends it for an answer page (POST /kobo/ask with the action) ...
    assert.equal(await ask("kobo-12", { kind: "claude", change: "press", auto: false, action: { type: "continue_conversation", humanFriendlyMessage: "Gift ideas?", params: {} } }), "agent\n");
    await until(() => s.got.length === 2);
    assert.equal(s.got[1]!.meta["kind"], "press");
    // ... and as an older tablet sends it (POST /kobo/action): routed as the ask it is, never dropped as stale.
    await fetch(`${base}/kobo/action`, {
      method: "POST",
      body: JSON.stringify({ page: "kobo-12", type: "continue_conversation", humanFriendlyMessage: "Gift ideas?", params: {}, formState: {}, ink: [], pagePng: PNG }),
    });
    await until(() => s.got.length === 3);
    assert.equal(s.got[2]!.meta["kind"], "press");
    assert.ok(!events.events().some((e) => e["ev"] === "action" && e["stale"] === true), "no press was dropped as stale");
    await client.close();
  });

  it("edit_page that answers no ask stays an agent's edit (presses on agent pages work as before)", async () => {
    const own = tablet.setPage(PAGE, "mcp show");
    const client = await mcpClient(base);
    const editing = client.callTool({ name: "edit_page", arguments: { page: 1, patch: 'head = CardHeader("Dinner")' } });
    const got = await listenForEdit();
    assert.equal(got.edit, own.id);
    assert.equal(got.kind, "agent");
    await fetch(`${base}/kobo/page`, {
      method: "POST",
      body: JSON.stringify({ page: own.id, kind: "claude", change: "edit", ink: false, removed: [], edit: got.id, text: PAGE }),
    });
    await editing;
    assert.equal(tablet.isAnswerPage(own.id), false);
    await client.close();
  });

  it("a new document drops the asks that wait", async () => {
    await ask("kobo-11");
    tablet.newDocument("mcp");
    assert.deepEqual(tablet.channelState.queued, []);
    const s = await channel("s1");
    await sleep(100);
    assert.equal(s.got.length, 0);
  });

  it("GET /channel answers this machine only, GET only, with a session id", async () => {
    assert.equal((await fetch(`${base}/channel?session=x`, { method: "POST" })).status, 405);
    assert.equal((await fetch(`${base}/channel`)).status, 400);
    assert.equal((await fetch(`${base}/channel?session=a%20b`)).status, 400);
    assert.equal((await fetch(`${base}/channel?session=x`, { headers: { Origin: "http://evil.example" } })).status, 403);
  });

  it("state tells the agent about sessions and the asks that wait", async () => {
    await ask("kobo-12");
    const client = await mcpClient(base);
    assert.match(text(await client.callTool({ name: "state", arguments: {} })), /Claude Code channel sessions: 0\. Asks waiting for a Claude session: page 1 \(kobo-12\)/);
    await client.close();
  });
});

describe("channel sessions", () => {
  it("the target is the session active last; a reopened stream replaces the old one", () => {
    const c = new Channels<number>();
    const got: string[] = [];
    const closeA = c.open("a", () => (got.push("a"), true));
    c.open("b", () => (got.push("b"), true));
    assert.equal(c.target()?.id, "b");
    c.touch("a");
    assert.equal(c.target()?.id, "a");
    c.touch("nobody");
    assert.equal(c.target()?.id, "a");
    // Closing a stream that a newer one of the same session replaced leaves the newer one.
    c.open("a", () => true);
    closeA();
    assert.equal(c.size, 2);
    assert.equal(c.target()?.id, "a");
  });

  it("a front is a channel session when the claude command that started it loads a development channel", () => {
    assert.equal(loadsChannel("claude --dangerously-load-development-channels server:openui-tablet"), true);
    assert.equal(loadsChannel("/x/claude --model opus --dangerously-load-development-channels plugin:a@b server:tablet"), true);
    assert.equal(loadsChannel("claude --dangerously-load-development-channels=server:openui-tablet"), true);
    assert.equal(loadsChannel("claude --channels plugin:telegram@claude-plugins-official"), false);
    assert.equal(loadsChannel("claude --dangerously-load-development-channels plugin:fakechat@x"), false);
    assert.equal(loadsChannel("claude"), false);
    assert.equal(channelSession("auto", () => ["npm exec openui-kobo", "claude --dangerously-load-development-channels server:t"]).on, true);
    assert.equal(channelSession("auto", () => ["claude"]).on, false);
    assert.equal(channelSession("on", () => []).on, true);
    assert.equal(channelSession("off", () => ["claude --dangerously-load-development-channels server:t"]).on, false);
    assert.equal(channelSetting(undefined), "auto");
    assert.equal(channelSetting("1"), "on");
    assert.equal(channelSetting("off"), "off");
    assert.throws(() => channelSetting("maybe"), /BRIDGE_CHANNEL must be one of/);
  });
});
