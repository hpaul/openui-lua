// The tablet as an MCP server (Streamable HTTP, stateless): an agent draws
// OpenUI pages on the Kobo and gets the user's pen answers back.
//
//   tools      show, ask, wait_for_action, edit_page, state, list_pages,
//              read_page, new_document
//   resources  openui://system-prompt   OpenUI Lang and the chat component library
//              openui://eink-note       the note about the e-ink tablet
//   prompt     openui-tablet            both, with how to use the tools
//
// The agent's OpenUI text is untrusted model output for the renderer: it is
// capped at MAX_PAGE_CHARS here, and the Lua core never raises on it.

import type { IncomingMessage, ServerResponse } from "node:http";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import type { RequestHandlerExtra } from "@modelcontextprotocol/sdk/shared/protocol.js";
import type { CallToolResult, ServerNotification, ServerRequest } from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";
import { placeLines, type EditResult, type PageRecord, type ReceivedAction, type ShowResult, type Tablet, type WaitResult } from "./tablet.ts";

/** Longest page an agent may send, in characters (a one-screen answer is 0.5 to 4 thousand). */
export const MAX_PAGE_CHARS = 20_000;
/** Default and longest wait for the user's answer, in seconds. */
export const DEFAULT_WAIT_S = 300;
export const MAX_WAIT_S = 3600;
/** Progress notifications while waiting, for clients that reset their timeout on progress. */
export const PROGRESS_EVERY_MS = 10_000;
/** Largest MCP request body. */
export const MAX_MCP_BODY_BYTES = 1024 * 1024;

export interface McpTexts {
  systemPrompt: string;
  einkNote: string;
}

/** What the tools need beyond the tablet (app.ts). Without it, new_document resets the tablet only. */
export interface McpHooks {
  /** Starts a new document (app.ts): stops Claude's answer, drops the history and asks, forgets the sessions. */
  newDocument(): { pages: number; asks: number };
}

const LANGUAGE_POINTER =
  "Write the page in OpenUI Lang for OpenUI's official chat component library (openuiChatLibrary): " +
  "one statement per line, `root = Card([...])` first, positional arguments, every name referenced. " +
  "Components include CardHeader, TextContent, Callout, Steps/StepsItem, Table/Col, charts, " +
  "Form/FormControl with Input, TextArea, Select/SelectItem, RadioGroup/RadioItem, CheckBoxGroup/CheckBoxItem, Slider, " +
  "Buttons/Button with Action([@ToAssistant(\"...\")]), FollowUpBlock/FollowUpItem, Tabs, Accordion. " +
  "Read the resource openui://system-prompt for the full language and component reference before your first page " +
  "(or use the openui-tablet prompt). The tablet is a 7-inch e-ink screen drawn by hand: one short Card that fits one screen. " +
  "Example:\n" +
  'root = Card([head, form])\nhead = CardHeader("Lunch", "Pick one")\n' +
  'form = Form("lunch", Buttons([Button("Send", Action([@ToAssistant("My choice")]), "primary")]), [FormControl("Dish", dish), FormControl("Notes", notes)])\n' +
  'dish = RadioGroup("dish", [RadioItem("Soup", "", "soup"), RadioItem("Fish", "", "fish")])\n' +
  'notes = TextArea("notes", "Write here", 2)';

/** How answers should read, for agents (the bridge's own Claude has the same in eink-note.txt, "Answer style"). */
const STYLE =
  "Answer style: build the answer from components the user can act on with the pen, not from paragraphs: to compare " +
  "things, a Table, or a BarChart (or another chart) for numbers; for a choice or a decision, a RadioGroup or " +
  "CheckBoxGroup in a short Form with one Send button; for a few items a ListBlock, for steps to follow Steps, for " +
  "keywords a TagBlock; to ask the user something back, a short Form with one or two fields they write in by hand. " +
  "Text only as short labels, or one short sentence. Answer the question first: the first component is the answer " +
  "itself, not an introduction. Plain, easy English (the user is not a native speaker). No filler, no subtitle that " +
  "repeats the title, no closing remarks. At most 3 list items or table rows, unless the user asks for more. At most " +
  "2 follow-ups. Refer to the user's words briefly when it helps, but never restate their question.";

/** Where an answer goes, for agents (the bridge's own Claude has the same in edit-note.txt). */
const ON_THE_PAGE =
  "Answer on the page by default: when the user asks from a page (they wrote on it and lifted the pen, or pressed a " +
  "button), reply with edit_page on that page, appending your reply after what is there (re-declare root, or the " +
  "container you add to, with your new parts at the end; keep every existing name). The tablet draws the parts an " +
  "edit adds below the user's lowest handwriting, so the reply appears under their writing. On a blank page the patch " +
  "is the whole reply (root and its statements). Write root first, then each new part in reading order, top to " +
  "bottom: the tablet draws each part as soon as its statement is complete. Keep the reply within the room the ask " +
  "says is left under the writing; what does not fit moves to a new page. Use show for a new page only when the page " +
  "is full (no room under the writing) or a new page is clearly better.";

const INSTRUCTIONS =
  "This server draws OpenUI pages on the user's Kobo e-ink tablet and returns what the user does with the pen. " +
  "The tablet keeps a document, like a paper notebook: each page you show (show or ask) is added at the end and " +
  "the tablet turns to it; earlier pages stay, and the user turns back and forth with the page buttons. On any page " +
  "the user may draw freely (the ink stays), rub ink out, and strike out components to remove them (hidden in place). " +
  "The user may also add blank pages of their own to draw on. Button presses (answers) count only on your latest page. " +
  "There is no Ask button: when the user writes on a page and lifts the pen, the tablet asks by itself and sends the " +
  "page to the bridge's own Claude, whose answer appears under their writing (or on a new page); a page answers " +
  "whoever wrote it, so presses on those answers go to that Claude, not to you. " +
  "While you listen (an ask or wait_for_action call under way, or one that ended less than 20 s ago), the user's " +
  "writing, and a press on one of those answer pages, come to you instead, as an action of type \"ask\" (with " +
  "auto: true when the tablet asked by itself) with the page's image. " +
  ON_THE_PAGE +
  " " +
  STYLE +
  " Use ask to add a page and wait for the answer, show to only add it, wait_for_action to keep waiting, edit_page to " +
  "change a page in place (OpenUI edit mode: only the changed statements), state to check " +
  "the tablet, list_pages to see the document, read_page to see one page as the user sees it (an image, with the form " +
  "state and what was removed), and new_document only when the user wants a clean slate: it archives the tablet's " +
  "document and starts an empty one. Pages are OpenUI Lang for OpenUI's chat component library; read openui://system-prompt " +
  "before the first page. Fields written by hand have the value \"(handwriting)\"; their ink comes back as PNG images " +
  "to read, and each answer carries an image of the whole page as drawn.";

function textResult(text: string, isError = false): CallToolResult {
  return isError ? { content: [{ type: "text", text }], isError: true } : { content: [{ type: "text", text }] };
}

/** Checks the agent's page text. Returns a message when it cannot be shown. */
export function checkPage(openui: string): string | undefined {
  if (openui.trim() === "") return "The page is empty. Send OpenUI Lang text that starts with `root = Card([...])`.";
  const chars = Array.from(openui).length;
  if (chars > MAX_PAGE_CHARS) {
    return `The page has ${chars} characters; the limit is ${MAX_PAGE_CHARS}. Keep it to one short Card.`;
  }
  return undefined;
}

/** Checks an edit's patch. Returns a message when it cannot be sent. */
export function checkPatch(patch: string): string | undefined {
  if (patch.trim() === "") return "The patch is empty. Send the statements that change, for example `title = CardHeader(\"New title\")`.";
  const chars = Array.from(patch).length;
  if (chars > MAX_PAGE_CHARS) return `The patch has ${chars} characters; the limit is ${MAX_PAGE_CHARS}.`;
  return undefined;
}

function showFailure(r: ShowResult): CallToolResult | undefined {
  if (r.ok) return undefined;
  return textResult(`${r.message} (page ${r.page.id})`, r.reason !== "cancelled");
}

/** Longest title list_pages shows for a page. */
export const MAX_TITLE_CHARS = 60;

/** A short title for a page: the first string in its OpenUI text (often the CardHeader's title). */
export function pageTitle(p: PageRecord): string {
  if (p.kind === "blank") return "(blank page from the user)";
  if (!p.textKnown) return "(shown before this bridge started)";
  const m = /"((?:[^"\\]|\\.)*)"/.exec(p.text);
  const raw = m ? m[1]!.replace(/\\(.)/g, "$1") : (p.text.split("\n")[0] ?? "");
  const flat = raw.replace(/\s+/g, " ").trim();
  return flat.length > MAX_TITLE_CHARS ? `${flat.slice(0, MAX_TITLE_CHARS)}...` : flat;
}

function removedList(p: PageRecord): string {
  return p.removed.map((r) => (r.name ? `${r.name} (${r.type ?? "?"})` : `${r.type ?? "component"} at ${r.path ?? "?"}`)).join(", ");
}

/** "page 3 (ab-3)", with the page's place in the history. */
function pageRef(tablet: Tablet | undefined, id: string): string {
  const n = tablet ? tablet.pages.findIndex((p) => p.id === id) + 1 : 0;
  return n > 0 ? `page ${n} (${id})` : `page ${id}`;
}

/**
 * The action as the agent reads it: a summary line, the JSON, then one PNG per handwritten field, then the
 * whole page as drawn. With `tablet`, also which other pages the user changed since the agent last saw them.
 */
export function actionResult(a: ReceivedAction, prefix = "", tablet?: Tablet): CallToolResult {
  const where = a.formName ? ` in form "${a.formName}"` : "";
  const lines = [
    a.type === "ask" ? `${prefix}${askLine(a, tablet)}` : `${prefix}The user acted on ${pageRef(tablet, a.page)}: ${a.type} "${a.humanFriendlyMessage}"${where}.`,
  ];
  lines.push(`formState: ${JSON.stringify(a.formState)}`);
  if (a.ink.length > 0) {
    const names = a.ink.map((i) => (i.name ? `"${i.name}"` : `node ${i.id ?? "?"}`)).join(", ");
    lines.push(
      `${a.ink.length} handwriting image${a.ink.length === 1 ? "" : "s"} follow, in this order: ${names}. ` +
        'Those fields have the value "(handwriting)" in formState; read the text from the images.',
    );
  }
  const rec = tablet?.record(a.page);
  if (rec && rec.removed.length > 0) lines.push(`The user removed from this page: ${removedList(rec)}.`);
  if (a.pagePng !== undefined) {
    lines.push("The last image is the whole page as the user sees it (their free ink included, removed parts hidden).");
    if (rec) rec.readAt = new Date();
  }
  if (tablet) {
    const others = tablet.changedSinceRead(a.page);
    if (others.length > 0) {
      lines.push(
        `The user also changed ${others.map((p) => `${pageRef(tablet, p.id)}${p.kind === "blank" ? ", a blank page" : ""}`).join("; ")}` +
          " on the tablet: read_page shows each.",
      );
    }
  }
  const data = {
    page: a.page,
    action: { type: a.type, humanFriendlyMessage: a.humanFriendlyMessage, params: a.params, formName: a.formName },
    auto: a.ask?.auto,
    space: a.ask?.space,
    formState: a.formState,
    ink: a.ink.map((i) => ({ name: i.name, id: i.id })),
    receivedAt: a.receivedAt.toISOString(),
  };
  return {
    content: [
      { type: "text", text: `${lines.join("\n")}\n\n${JSON.stringify(data, null, 2)}` },
      ...a.ink.map((i) => ({ type: "image" as const, data: i.png, mimeType: "image/png" })),
      ...(a.pagePng !== undefined ? [{ type: "image" as const, data: a.pagePng, mimeType: "image/png" }] : []),
    ],
  };
}

/** What an "ask" action says: where the user asked, and how to answer. */
function askLine(a: ReceivedAction, tablet: Tablet | undefined): string {
  const ref = pageRef(tablet, a.page);
  const n = tablet ? tablet.pages.findIndex((p) => p.id === a.page) + 1 : 0;
  const target = n > 0 ? `page=${n}` : `page="${a.page}"`;
  const blank = a.ask?.kind === "blank" && (tablet?.record(a.page)?.text ?? "") === "";
  const what = a.ask?.press
    ? `The user pressed "${a.ask.press.humanFriendlyMessage}" (${a.ask.press.type}) on ${ref}, a page the bridge's Claude wrote; ` +
      "it comes to you because you are listening."
    : a.ask?.auto
      ? `The user wrote by hand on ${ref}${blank ? ", a blank page" : ""} and lifted the pen, so the tablet sent the page by ` +
        "itself (no button): they want you to answer what they wrote or chose there."
      : `The user asked from ${ref}${blank ? ", a blank page they wrote on" : ""}: they want you to answer what they wrote or chose there.`;
  const how = blank
    ? `Answer on that page: edit_page(${target}, patch) with your whole reply as the patch (root and its statements); ` +
      "the tablet draws it under their writing. Use show for a new page only when the page is full."
    : `Answer on that page: edit_page(${target}, patch) appending your reply after its content (re-declare root with your ` +
      "new parts at the end); the tablet draws it under their writing. Use show for a new page only when the page is full " +
      "or a new page is clearly better.";
  const lines = [what, ...(a.ask?.press ? [] : placeLines(a.ask?.space)), how];
  const rec = tablet?.record(a.page);
  if (rec && rec.textKnown && rec.text !== "") lines.push(`The page's current OpenUI program:\n${rec.text}`);
  return lines.join("\n");
}

/** list_pages: one line per page of the document, oldest first, then the same as JSON. */
export function pagesResult(tablet: Tablet): CallToolResult {
  if (tablet.pages.length === 0) return textResult("The document has no pages yet. Call show or ask to add the first.");
  const latest = tablet.page?.id;
  const lines = [`The document has ${tablet.pages.length} page${tablet.pages.length === 1 ? "" : "s"} (oldest first):`];
  const data = tablet.pages.map((p, i) => {
    const notes = [
      p.kind === "blank" ? "blank page from the user" : p.answers !== undefined ? `written by the bridge's Claude ${answerWhy(tablet, p)}` : "from you",
      p.continues !== undefined ? `continues ${pageRef(tablet, p.continues)}` : undefined,
      p.askedAt !== undefined ? "the user asked from it" : undefined,
      p.id === latest ? "your latest page: answers come from here" : undefined,
      p.hasInk ? "user ink" : undefined,
      p.removed.length > 0 ? `${p.removed.length} removed` : undefined,
      p.edits ? `edited ${p.edits}x` : undefined,
      p.pending && p.pending.length > 0 ? `${p.pending.length} edit${p.pending.length === 1 ? "" : "s"} on the way` : undefined,
      p.png !== undefined ? "image" : undefined,
      p.change !== undefined ? `last change: ${p.change}` : undefined,
    ].filter((x) => x !== undefined);
    lines.push(`${i + 1}. ${p.id}  "${pageTitle(p)}"  (${notes.join(", ")})`);
    return {
      number: i + 1,
      id: p.id,
      kind: p.kind,
      title: pageTitle(p),
      hasInk: p.hasInk,
      removed: p.removed.length,
      hasImage: p.png !== undefined,
      lastChange: p.change,
      changedAt: p.changedAt?.toISOString(),
      answers: p.answers,
      continues: p.continues,
      askedAt: p.askedAt?.toISOString(),
    };
  });
  lines.push("", "read_page(page) shows one: its number here or its id.");
  return textResult(`${lines.join("\n")}\n\n${JSON.stringify(data, null, 2)}`);
}

/** read_page: the page's text, form state and removed parts, then its latest image. */
export function pageResult(tablet: Tablet, ref: number | string | undefined): CallToolResult {
  if (tablet.pages.length === 0) return textResult("The document has no pages yet.", true);
  const p = ref === undefined ? tablet.pages[tablet.pages.length - 1] : tablet.record(ref);
  if (!p) {
    return textResult(`No page ${JSON.stringify(ref)}: give a number from 1 to ${tablet.pages.length} or a page id (list_pages).`, true);
  }
  const n = tablet.pages.indexOf(p) + 1;
  const lines = [
    `Page ${n} of ${tablet.pages.length} (${p.id}): ${
      p.kind === "blank"
        ? "a blank page the user added"
        : p.answers !== undefined
          ? `a page the bridge's Claude wrote ${answerWhy(tablet, p)}`
          : "a page you showed"
    }` +
      `${p.id === tablet.page?.id ? ", your latest page" : ""}, created ${p.createdAt.toISOString()}.`,
  ];
  if (p.continues !== undefined) {
    lines.push(`It continues ${pageRef(tablet, p.continues)}: the tablet moved the rest of that page's answer here.`);
  }
  if (p.koboNumber !== undefined && p.koboCount !== undefined) {
    lines.push(`On the tablet it was page ${p.koboNumber} of ${p.koboCount} when it last reported.`);
  }
  lines.push(p.change !== undefined ? `Last change on the tablet: ${p.change} at ${p.changedAt?.toISOString()}.` : "No change reported from the tablet.");
  lines.push(`User ink on it: ${p.hasInk ? "yes" : "no (or not reported)"}.`);
  if (p.askedAt !== undefined) lines.push(`The user last asked from this page at ${p.askedAt.toISOString()}.`);
  lines.push(p.removed.length > 0 ? `Removed by the user (hidden in place): ${removedList(p)}.` : "Nothing removed.");
  lines.push(`formState: ${p.formState === undefined ? "none reported" : JSON.stringify(p.formState)}`);
  if (p.edits) lines.push(`Edited ${p.edits} time${p.edits === 1 ? "" : "s"}, last at ${p.editedAt?.toISOString()}.`);
  if (p.editError !== undefined) lines.push(`The tablet did not apply the last edit: ${p.editError}.`);
  if (p.kind === "claude" || p.text !== "") {
    lines.push("", p.textKnown ? `OpenUI text:\n${p.text}` : "The bridge does not have this page's text (it was shown before the bridge started).");
  }
  for (const e of p.pending ?? []) {
    lines.push("", `An edit (${e.id}, by ${e.by}) is on its way to the tablet; the text above is from before it. Its patch:\n${e.text}`);
  }
  const content: CallToolResult["content"] = [];
  if (p.png !== undefined) {
    lines.push("", `The image is the page as drawn on the tablet at ${p.pngAt?.toISOString()}.`);
    p.readAt = new Date();
  } else {
    lines.push("", "No image of this page yet: the tablet sends one when the user changes the page or answers on it.");
  }
  content.push({ type: "text", text: lines.join("\n") });
  if (p.png !== undefined) content.push({ type: "image", data: p.png, mimeType: "image/png" });
  return { content };
}

/** What edit_page says about its result. */
function editResult(tablet: Tablet, rec: PageRecord, r: EditResult): CallToolResult {
  const ref = pageRef(tablet, rec.id);
  if (!r.ok) return textResult(`${r.message} (edit ${r.edit.id} of ${ref})`, r.reason !== "cancelled");
  if (!r.outcome) {
    return textResult(`The tablet has the edit of ${ref} (${r.edit.id}) but has not reported the merged page yet; read_page shows it once it does.`);
  }
  if (r.outcome.error !== undefined) return textResult(`The tablet did not apply the edit of ${ref}: ${r.outcome.error}.`, true);
  return textResult(
    `Edited ${ref}: the tablet merged the patch and redrew the page (${r.outcome.text?.length ?? 0} characters now). ` +
      "read_page shows the page and its text.",
  );
}

/** Why the bridge's Claude wrote an answer page: an ask, or a press on its earlier answer. */
function answerWhy(tablet: Tablet, p: PageRecord): string {
  const on = pageRef(tablet, p.answers ?? "?");
  return p.press !== undefined ? `when the user pressed "${p.press}" on ${on}` : `when the user asked on ${on}`;
}

function waitResult(r: WaitResult, seconds: number, prefix = "", tablet?: Tablet): CallToolResult {
  switch (r.kind) {
    case "action":
      return actionResult(r.action, prefix, tablet);
    case "timeout":
      return textResult(
        `${prefix}No action within ${seconds} s. The page is still shown; call wait_for_action to keep waiting.`,
      );
    case "replaced":
      return textResult(`${prefix}A newer page (${r.by.id}, from ${r.by.by}) was added after this one before the user acted; answers now come from that page.`);
    case "cancelled":
      return textResult(`${prefix}Cancelled.`);
    case "no-page":
      return textResult("Nothing is shown on the tablet yet. Call show or ask first.", true);
    default:
      return textResult(`${prefix}Unexpected result.`, true);
    case "new-document":
      return textResult(`${prefix}A new document was started before the user acted; the page is archived on the tablet. Call show or ask for a new page.`);
  }
}

type Extra = RequestHandlerExtra<ServerRequest, ServerNotification>;

/** Sends progress while `work` runs, when the client asked for it with a progress token. */
async function withProgress<T>(extra: Extra, totalS: number, message: string, work: Promise<T>): Promise<T> {
  const token = extra._meta?.progressToken;
  if (token === undefined) return work;
  const t0 = performance.now();
  const timer = setInterval(() => {
    const progress = Math.round((performance.now() - t0) / 1000);
    extra
      .sendNotification({ method: "notifications/progress", params: { progressToken: token, progress, total: totalS, message } })
      .catch(() => {});
  }, PROGRESS_EVERY_MS);
  try {
    return await work;
  } finally {
    clearInterval(timer);
  }
}

function ago(date: Date | undefined): string {
  return date ? `${date.toISOString()} (${Math.round((Date.now() - date.getTime()) / 1000)} s ago)` : "never";
}

/** A new MCP server bound to the tablet. Stateless: one per HTTP request. */
export function createMcpServer(tablet: Tablet, texts: McpTexts, hooks?: McpHooks): McpServer {
  const server = new McpServer({ name: "openui-tablet", version: "0.1.0" }, { instructions: INSTRUCTIONS });
  const openui = z.string().describe("The page, in OpenUI Lang (see the tool description). At most 20000 characters.");
  const timeoutS = z
    .number()
    .int()
    .min(1)
    .max(MAX_WAIT_S)
    .optional()
    .describe(`Seconds to wait for the user (default ${DEFAULT_WAIT_S}, at most ${MAX_WAIT_S}).`);

  server.registerTool(
    "show",
    {
      title: "Show a page on the tablet",
      description:
        "Adds a page at the end of the document on the user's e-ink tablet (a Kobo) and turns to it; earlier pages stay " +
        "and the user can turn back to them. Returns once the tablet has received all of it. The page streams in by hand " +
        "at about 300 characters a second. Fails after about 10 s when no tablet is connected (the page is kept and drawn " +
        "when it connects). To also get the user's answer, use ask. To change a page that is there, use edit_page. " +
        STYLE +
        "\n\n" +
        LANGUAGE_POINTER,
      inputSchema: { openui },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ openui: text }, extra) => {
      const bad = checkPage(text);
      if (bad) return textResult(bad, true);
      const r = await tablet.show(text, "mcp show", extra.signal);
      if (!r.ok) return showFailure(r)!;
      return textResult(
        `Shown: page ${tablet.pages.length} of the document (${r.page.id}), ${text.length} characters, streamed in ${(r.streamMs / 1000).toFixed(1)} s.`,
      );
    },
  );

  server.registerTool(
    "ask",
    {
      title: "Show a page and wait for the user's answer",
      description:
        "Adds a page to the user's e-ink tablet (as show does), then waits for the user's next OpenUI action on it: a " +
        "button press, a follow-up tap, a form sent with the pen. Returns the action (type, humanFriendlyMessage, params), " +
        'the form state, each field the user wrote by hand as a PNG image (its value reads "(handwriting)"), and last an ' +
        "image of the whole page as the user sees it (their free drawing included, removed components hidden). It also " +
        "says which other pages the user changed meanwhile (read them with read_page). On timeout it says so; then call " +
        "wait_for_action to keep waiting. Give the page a Button or FollowUpItem with @ToAssistant so the user can answer. " +
        "While it waits you listen: there is no Ask button; when the user writes on any page and lifts the pen, the " +
        "tablet asks by itself, and that comes to you as an action of type \"ask\" with auto: true (answer it on that " +
        "page with edit_page). " +
        STYLE +
        "\n\n" +
        LANGUAGE_POINTER,
      inputSchema: { openui, timeout_s: timeoutS },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ openui: text, timeout_s }, extra) => {
      const bad = checkPage(text);
      if (bad) return textResult(bad, true);
      const seconds = timeout_s ?? DEFAULT_WAIT_S;
      return tablet.agentCall(async () => {
        const shown = await withProgress(extra, seconds, "drawing the page", tablet.show(text, "mcp ask", extra.signal));
        if (!shown.ok) return showFailure(shown)!;
        const r = await withProgress(
          extra,
          seconds,
          "waiting for the user's pen",
          tablet.waitForAction(seconds * 1000, extra.signal),
        );
        return waitResult(r, seconds, `Shown: page ${tablet.pages.length} (${shown.page.id}). `, tablet);
      });
    },
  );

  server.registerTool(
    "wait_for_action",
    {
      title: "Wait for the user's next action",
      description:
        "Waits for the user's next OpenUI action on your latest page (an action that came while nobody waited is " +
        "returned at once). Same result as ask: the action, the form state, handwriting PNGs and the whole-page image; " +
        "or a timeout note. While it waits (and for 20 s after), you listen: there is no Ask button; when the user " +
        "writes on any page and lifts the pen, the tablet asks by itself, and that comes to you as an action of type " +
        "\"ask\" with auto: true, as does a press on a page the bridge's Claude wrote, with that page's number, its form " +
        "state, its image, its handwriting and the room left under the writing; answer it on that page with edit_page " +
        "(or show, for a new page). Works before your first page too. " +
        ON_THE_PAGE,
      inputSchema: { timeout_s: timeoutS },
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    async ({ timeout_s }, extra) => {
      const seconds = timeout_s ?? DEFAULT_WAIT_S;
      return tablet.agentCall(async () => {
        const r = await withProgress(
          extra,
          seconds,
          "waiting for the user's pen",
          tablet.waitForAction(seconds * 1000, extra.signal),
        );
        return waitResult(r, seconds, "", tablet);
      });
    },
  );

  server.registerTool(
    "edit_page",
    {
      title: "Edit a page of the tablet's document in place",
      description:
        "Changes one page of the document on the user's tablet in place, with an OpenUI edit-mode patch (OpenUI spec " +
        "section 7): write only the statements that change or are new. A statement whose name exists replaces it where " +
        "it is, a new name is added, `name = null` deletes a statement, and statements root no longer reaches are " +
        "dropped. The tablet merges the patch with the same core that draws the page, redraws the page and refreshes " +
        "only the parts that changed. The user's free ink stays where it is; handwriting stays in fields the edit keeps " +
        "(a deleted field leaves it on the page as free ink); struck-out parts stay hidden unless the edit changes or " +
        "deletes them; form values stay, by field name. Parts the edit adds are drawn below the user's lowest handwriting. " +
        "A blank page the user wrote on can be edited too: the patch is then the whole program. " +
        "Returns once the tablet has merged it; with no tablet connected the edit is kept and applied when it connects, " +
        "in order with new pages. At most 20000 characters. " +
        ON_THE_PAGE +
        " " +
        STYLE,
      inputSchema: {
        page: z
          .union([z.number().int().min(1), z.string().min(1).max(64)])
          .optional()
          .describe("The page's number in list_pages (1 is the oldest) or its id. Default: the last page."),
        patch: z.string().describe("The OpenUI Lang patch: only the changed or new statements. At most 20000 characters."),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ page, patch }, extra) => {
      const bad = checkPatch(patch);
      if (bad) return textResult(bad, true);
      if (tablet.pages.length === 0) return textResult("The document has no pages yet. Call show or ask first.", true);
      const rec = page === undefined ? tablet.pages[tablet.pages.length - 1] : tablet.record(page);
      if (!rec) {
        return textResult(`No page ${JSON.stringify(page)}: give a number from 1 to ${tablet.pages.length} or a page id (list_pages).`, true);
      }
      const r = await tablet.editPage(rec, patch, "mcp edit", extra.signal);
      return editResult(tablet, rec, r);
    },
  );

  server.registerTool(
    "state",
    {
      title: "Tablet state",
      description:
        "Your latest page (its OpenUI text), how many pages the document has, whether a tablet is connected, when it was " +
        "last seen, and the form state of the latest action. list_pages and read_page show the whole document.",
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    async () => {
      const p = tablet.page;
      const lines = [
        `Tablet: ${tablet.connected ? "connected" : "not connected"}${tablet.listening > 0 ? ", listening" : ""}` +
          (tablet.from ? ` (${tablet.from})` : "") +
          `. Last seen: ${tablet.listening > 0 ? "now (it holds a listen request open)" : ago(tablet.lastSeen)}.`,
        p ? `Latest page: ${p.id}, shown ${ago(p.shownAt)} by ${p.by}, ${p.text.length} characters.` : "Latest page: none.",
        `Document: ${tablet.pages.length} page${tablet.pages.length === 1 ? "" : "s"}` +
          `${tablet.pages.some((x) => x.kind === "blank") ? ` (${tablet.pages.filter((x) => x.kind === "blank").length} blank from the user)` : ""}.`,
        `Latest formState: ${tablet.formState === undefined ? "none" : JSON.stringify(tablet.formState)}`,
      ];
      if (p) lines.push("", p.text);
      return textResult(lines.join("\n"));
    },
  );

  server.registerTool(
    "list_pages",
    {
      title: "List the pages of the tablet's document",
      description:
        "The pages of the document on the user's tablet, oldest first: number, id, a title (the first text on the page), " +
        "whether it is a blank page the user added, whether it has the user's ink, how many components the user removed, " +
        "and whether an image of it is available. Read one with read_page.",
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    async () => pagesResult(tablet),
  );

  server.registerTool(
    "read_page",
    {
      title: "Read one page as the user sees it",
      description:
        "One page of the tablet's document: its OpenUI text, the latest form state, the components the user removed " +
        "(struck out, hidden in place), whether it carries the user's ink, and the latest image of the whole page as " +
        "drawn on the tablet (OpenUI and the user's ink). The image comes from the tablet when the user changes the page " +
        "or answers on it. Without `page`, the last page of the document.",
      inputSchema: {
        page: z
          .union([z.number().int().min(1), z.string().min(1).max(64)])
          .optional()
          .describe("The page's number in list_pages (1 is the oldest) or its id. Default: the last page."),
      },
      annotations: { readOnlyHint: true, openWorldHint: false },
    },
    async ({ page }) => pageResult(tablet, page),
  );

  server.registerTool(
    "new_document",
    {
      title: "Start a new document on the tablet",
      description:
        "Starts a new, empty document on the user's tablet: a clean slate. Nothing is deleted: the tablet moves the " +
        "current document's files to its archive (openui-doc/archive/<UTC time>/) and then waits for your next page, " +
        "as on a fresh install. The bridge drops its page history, the conversation of the bridge's own Claude (its " +
        "answers to the user's asks), any answer still being written, and the Claude Code session, so the next ask " +
        "starts a new conversation. A wait_for_action under way ends. If the tablet is offline, it archives on its next " +
        "connect. Use it only when the user asks for a fresh start.",
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async () => {
      const dropped = hooks ? hooks.newDocument() : tablet.newDocument("mcp");
      return textResult(
        `New document started. The bridge dropped ${dropped.pages} page${dropped.pages === 1 ? "" : "s"} and ` +
          `${dropped.asks} ask${dropped.asks === 1 ? "" : "s"}. ` +
          (tablet.listening > 0
            ? "The tablet is connected: it archives its document now."
            : "The tablet is not connected: it archives its document on its next connect.") +
          " Call show or ask for the first page.",
      );
    },
  );

  server.registerResource(
    "openui-lang",
    "openui://system-prompt",
    {
      title: "OpenUI Lang and the chat component library",
      description: "OpenUI's chat system prompt, unchanged: the language, every component's signature, rules and examples.",
      mimeType: "text/plain",
    },
    async (uri) => ({ contents: [{ uri: uri.href, mimeType: "text/plain", text: texts.systemPrompt }] }),
  );
  server.registerResource(
    "eink-note",
    "openui://eink-note",
    {
      title: "The e-ink tablet",
      description: "How pages look on the tablet and how the user answers (by hand).",
      mimeType: "text/plain",
    },
    async (uri) => ({ contents: [{ uri: uri.href, mimeType: "text/plain", text: texts.einkNote }] }),
  );
  server.registerPrompt(
    "openui-tablet",
    {
      title: "Talk through the tablet",
      description: "The OpenUI Lang reference and the tablet note, to write pages for show and ask.",
    },
    async () => ({
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text:
              `${texts.systemPrompt}\n\n${texts.einkNote}\n\n## Tools\n\n` +
              "Send each page with the ask tool (or show, to only draw); each one is added to the tablet's document. The " +
              "user's pen answer comes back as the action, the form state, handwriting images and an image of the whole " +
              "page. list_pages and read_page show the document, with what the user drew, removed or added. edit_page " +
              "changes a page in place. " +
              ON_THE_PAGE +
              " " +
              STYLE,
          },
        },
      ],
    }),
  );
  return server;
}

// -- HTTP ---------------------------------------------------------------------

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "[::1]"]);

/** True for a connection from this machine. */
export function isLoopback(address: string | undefined): boolean {
  return address === "127.0.0.1" || address === "::1" || address === "::ffff:127.0.0.1";
}

function hostname(hostHeader: string): string {
  return hostHeader.replace(/:\d+$/, "").toLowerCase();
}

/**
 * /mcp answers only this machine: the peer address must be loopback, the Host
 * header a local name (so a web page cannot reach it by DNS rebinding), and
 * an Origin header, when there is one, local too. The LAN routes for the
 * tablet are not affected.
 */
export function localOnly(req: IncomingMessage): string | undefined {
  if (!isLoopback(req.socket.remoteAddress)) return "The MCP endpoint answers only this machine.";
  const host = req.headers.host;
  if (!host || !LOCAL_HOSTS.has(hostname(host))) return "The MCP endpoint answers only Host localhost or 127.0.0.1.";
  const origin = req.headers.origin;
  if (origin !== undefined) {
    let ok = false;
    try {
      ok = LOCAL_HOSTS.has(new URL(origin).hostname.toLowerCase()) || LOCAL_HOSTS.has(`[${new URL(origin).hostname}]`);
    } catch {
      ok = false;
    }
    if (!ok) return "The MCP endpoint refuses cross-origin requests.";
  }
  return undefined;
}

function jsonRpcError(res: ServerResponse, status: number, message: string): void {
  const body = JSON.stringify({ jsonrpc: "2.0", error: { code: -32000, message }, id: null });
  res.writeHead(status, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) });
  res.end(body);
}

/** Handles one request to /mcp (stateless: a new server and transport per POST). */
export async function handleMcp(req: IncomingMessage, res: ServerResponse, tablet: Tablet, texts: McpTexts, hooks?: McpHooks) {
  const refused = localOnly(req);
  if (refused) return jsonRpcError(res, 403, refused);
  if (req.method !== "POST") {
    res.setHeader("Allow", "POST");
    return jsonRpcError(res, 405, "Method not allowed: this MCP server is stateless, use POST.");
  }
  const server = createMcpServer(tablet, texts, hooks);
  // No sessionIdGenerator: stateless mode, no session ids.
  const transport = new StreamableHTTPServerTransport({ maxRequestBodySize: MAX_MCP_BODY_BYTES });
  res.on("close", () => {
    void transport.close();
    void server.close();
  });
  await server.connect(transport);
  await transport.handleRequest(req, res);
}
