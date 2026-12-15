// The tablet as an MCP server (Streamable HTTP, stateless): an agent draws
// OpenUI pages on the Kobo and gets the user's pen answers back.
//
//   tools      show, ask, wait_for_action, edit_page, state, list_pages,
//              read_page, new_document; on the canvas (phase P6) also
//              view_canvas, move_card, pan_view, annotate, remove_mark, and the
//              place and layout arguments of show and ask
//   resources  openui://system-prompt   OpenUI Lang and the chat component library
//              openui://eink-note       the note about the e-ink tablet
//              openui://kobo-install    the install guide (skills/kobo-install/SKILL.md)
//   prompts    openui-tablet            the first two, with how to use the tools
//              kobo-install             the install guide, for clients without a shell
//
// The agent's OpenUI text is untrusted model output for the renderer: it is
// capped at MAX_PAGE_CHARS here, and the Lua core never raises on it.

import type { IncomingMessage, ServerResponse } from "node:http";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import type { RequestHandlerExtra } from "@modelcontextprotocol/sdk/shared/protocol.js";
import type { CallToolResult, ServerNotification, ServerRequest } from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";
import { SESSION_HEADER, SESSION_ID, type ChannelEvent } from "./channel.ts";
import { DEFAULTS, PACKAGE, readSkill } from "./config.ts";
import type { Rect } from "./kobo.ts";
import {
  CARD_FIT_MAX_W,
  CARD_FULL,
  CARD_MAX_W,
  CARD_MIN_W,
  cardWidthSchema,
  MARK_KINDS,
  markLines,
  MAX_COORD,
  MAX_MARKS,
  MAX_REMOVE_CARDS,
  NOTE_MAX_CHARS,
  removeLine,
  REQUEST_WAIT_S,
  requestBody,
  requestOutcome,
  ROTATE_MAX,
  type CanvasRequest,
  type CardLayout,
  type CardPlace,
  type MarkReport,
  type Refusal,
  WIDE_CONTENT,
} from "./marks.ts";
import {
  placeLines,
  replaceLines,
  TABLET_DEFAULTS,
  type EditResult,
  type OpResult,
  type PageRecord,
  type ReceivedAction,
  type ShowResult,
  type Tablet,
  type WaitResult,
} from "./tablet.ts";

/** Longest page an agent may send, in characters (a one-screen answer is 0.5 to 4 thousand). */
export const MAX_PAGE_CHARS = 20_000;
/** Seconds an agent still listens after its last ask or wait_for_action (TABLET_DEFAULTS.agentGraceMs). */
const GRACE_S = TABLET_DEFAULTS.agentGraceMs / 1000;
/** Default and longest wait for the user's answer, in seconds. */
export const DEFAULT_WAIT_S = 300;
export const MAX_WAIT_S = 3600;
/** Progress notifications while waiting, for clients that reset their timeout on progress. */
export const PROGRESS_EVERY_MS = 10_000;
/** Largest MCP request body. */
export const MAX_MCP_BODY_BYTES = 1024 * 1024;

/** The install skill (skills/kobo-install/SKILL.md), served as a resource and a prompt. */
export const INSTALL_SKILL = "kobo-install";
export const INSTALL_URI = "openui://kobo-install";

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

/**
 * How answers should read, for agents (the bridge's own Claude has the same in eink-note.txt, "Answer style", with
 * examples). Names only components the e-ink adapter draws (test/style.test.ts checks).
 */
export const STYLE =
  "Answer style: build the answer from components that fit the shape of the content, not from paragraphs, and mix " +
  "them: when the content allows, one card has 3 to 5 different kinds, each carrying part of the answer (no filler, " +
  "never forced). Steps for steps or things in order; a Table to compare; a BarChart, HorizontalBarChart, LineChart " +
  "or PieChart for numbers; a Callout for the key fact, a tip, a status or a warning; a TagBlock for keywords; a " +
  "ListBlock for a few items; a CodeBlock for code; for something the user should do, choose or tell you, a short " +
  "Form with one primary Send button and one or two fields (a CheckBoxGroup for a checklist, a RadioGroup or Select " +
  "for one choice, a Slider for an amount, an Input or TextArea they write in by hand, a DatePicker); an Accordion, " +
  "last in the card, for detail they may not need, Tabs for views of the same thing; a FollowUpBlock at the end for " +
  "what to ask next. A ListItem can be tapped only with both an action label and an action (its 4th and 5th " +
  "arguments). The screen has no colour: say a Callout's meaning in words (its variant shows only as a tick, a \"!\" " +
  "or a cross), and use at most 3 chart series. The tablet cannot load pictures, so no images. Examples are in " +
  "openui://eink-note. " +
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

/** When an agent asks for a wider card (show/ask layout.width), for agents: in CANVAS and the width's description. */
export const WIDE_CARDS =
  `Stay content-sized by default (no layout.width: up to ${CARD_FIT_MAX_W} px wide). Ask for a wider card only for ` +
  `wide content: ${WIDE_CONTENT}; use layout.width "${CARD_FULL}" for those.`;

/** The canvas (phase P6), for agents: cards, places, marks (plan §6.4, §15). */
const CANVAS =
  "When the tablet runs the OpenUI canvas, each page is a card at a place on an endless canvas, and the user's " +
  "handwriting is a card too. Answer an ask as before: edit_page on the asked card, drawn beside or under the " +
  "writing. To start a new topic next to a related card, call show or ask with place (beside a card, a canvas point, " +
  "or a region) and, for a side note, layout.width (about 400). " +
  WIDE_CARDS +
  " view_canvas shows the canvas (a clean image and one with card " +
  "and word ids); call it before you place or mark anything you have not seen this turn. move_card only when the " +
  "user asks, or to tidy right after you placed a card; pan_view moves the user's view the same way (only when they ask, " +
  "or to show them a card you just placed outside their view). annotate marks the user's writing by word id, as a teacher " +
  "marks a page (underline, circle, tick, an arrow to a short note, and more); remove_mark takes your marks away. " +
  "Marks go on or around the user's writing, your words never do (a note goes in free space beside it), and you never " +
  "remove the user's ink. When the user asks to clear the canvas or to remove your answers, request_clear and " +
  "remove_cards ask them on the tablet (the same Clear/Keep or Delete/Keep banner as the tablet's own buttons); only " +
  "their tap does it, and you may remove only your own answer cards, never their writing or a card they wrote on. " +
  "Never offer the user an action you have no tool for.";

const INSTRUCTIONS =
  "This server draws OpenUI pages on the user's Kobo e-ink tablet and returns what the user does with the pen. " +
  "The tablet keeps a document, like a paper notebook: each page you show (show or ask) is added at the end and " +
  "the tablet turns to it; earlier pages stay, and the user turns back and forth with the page buttons. On any page " +
  "the user may draw freely (the ink stays), rub ink out, and strike out components to remove them (hidden in place). " +
  "The user may also add blank pages of their own to draw on. Button presses (answers) count only on your latest page. " +
  "There is no Ask button: when the user writes on a page and lifts the pen, the tablet asks by itself, and you " +
  "answer. " +
  `While you listen (an ask or wait_for_action call under way, or one that ended less than ${GRACE_S} s ago), the ask ` +
  "comes to you as an action of type \"ask\" (with auto: true when the tablet asked by itself; the user's setting may " +
  "make it ask only once they underline their writing, then also underline: true, and replace: <page id> when your " +
  "answer replaces an earlier answer card: edit that page with the whole answer, full root) with the page's image. " +
  "When you do not listen, in a Claude Code session started with this server as a channel, the ask comes as a " +
  "<channel> message from this server (attributes page, page_id, kind, and replace for a rethink) with the same " +
  "text but no image: " +
  "call read_page for the page, then answer it on the tablet with edit_page as the message says (never only in the " +
  "chat). A press on a page the bridge's Claude wrote earlier, and a press on your page that no call waits for, come " +
  "the same way. With neither, the ask waits on the bridge (the tablet says it waits for a Claude session) and " +
  "your next wait_for_action, or the next channel session, gets it. " +
  ON_THE_PAGE +
  " " +
  STYLE +
  " Use ask to add a page and wait for the answer, show to only add it, wait_for_action to keep waiting, edit_page to " +
  "change a page in place (OpenUI edit mode: only the changed statements), state to check " +
  "the tablet, list_pages to see the document, read_page to see one page as the user sees it (an image, with the form " +
  "state and what was removed), and new_document only when the user wants a clean slate: it archives the tablet's " +
  "document and starts an empty one. Pages are OpenUI Lang for OpenUI's chat component library; read openui://system-prompt " +
  "before the first page. Fields written by hand have the value \"(handwriting)\"; their ink comes back as PNG images " +
  "to read, and each answer carries an image of the whole page as drawn. " +
  CANVAS;

/** A PNG (base64) as a tool result's image block. */
function pngBlock(data: string) {
  return { type: "image" as const, data, mimeType: "image/png" };
}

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

/** How an action reaches the agent: as the result of its tool call (with the images), or as a channel event (text only). */
type Via = "call" | "channel";

/**
 * The action as the agent reads it: a summary line, the JSON, then one PNG per handwritten field, then the
 * whole page as drawn. With `tablet`, also which other pages the user changed since the agent last saw them.
 */
export function actionResult(a: ReceivedAction, prefix = "", tablet?: Tablet): CallToolResult {
  return {
    content: [
      { type: "text", text: actionText(a, prefix, tablet, "call") },
      ...a.ink.map((i) => pngBlock(i.png)),
      ...(a.pagePng !== undefined ? [pngBlock(a.pagePng)] : []),
    ],
  };
}

/**
 * The text of an action for the agent (actionResult's, or a channel event's): one source for both. A channel event
 * carries no image, so it says to read the page with read_page instead, and the page does not count as seen.
 */
function actionText(a: ReceivedAction, prefix: string, tablet: Tablet | undefined, via: Via): string {
  const where = a.formName ? ` in form "${a.formName}"` : "";
  const lines = [
    a.type === "ask" ? `${prefix}${askLine(a, tablet, via)}` : `${prefix}The user acted on ${pageRef(tablet, a.page)}: ${a.type} "${a.humanFriendlyMessage}"${where}.`,
  ];
  lines.push(`formState: ${JSON.stringify(a.formState)}`);
  if (a.ink.length > 0) {
    const names = a.ink.map((i) => (i.name ? `"${i.name}"` : `node ${i.id ?? "?"}`)).join(", ");
    lines.push(
      via === "call"
        ? `${a.ink.length} handwriting image${a.ink.length === 1 ? "" : "s"} follow, in this order: ${names}. ` +
            'Those fields have the value "(handwriting)" in formState; read the text from the images.'
        : `The user wrote by hand in ${names}: those fields have the value "(handwriting)" in formState; read the ` +
            "text on the page image (read_page).",
    );
  }
  const rec = tablet?.record(a.page);
  if (rec && rec.removed.length > 0) lines.push(`The user removed from this page: ${removedList(rec)}.`);
  if (via === "channel") {
    lines.push(`This message has no image: read_page(${pageArg(tablet, a.page)}) shows the page as the user sees it (their ink included).`);
  } else if (a.pagePng !== undefined) {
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
    underline: a.ask?.underline,
    replace: a.ask?.replace,
    space: a.ask?.space,
    formState: a.formState,
    ink: a.ink.map((i) => ({ name: i.name, id: i.id })),
    receivedAt: a.receivedAt.toISOString(),
  };
  return `${lines.join("\n")}\n\n${JSON.stringify(data, null, 2)}`;
}

/** A page as a tool argument: page=<number in list_pages>, or page="<id>" when the document does not have it. */
function pageArg(tablet: Tablet | undefined, id: string): string {
  const n = tablet ? tablet.pages.findIndex((p) => p.id === id) + 1 : 0;
  return n > 0 ? `page=${n}` : `page="${id}"`;
}

/** What kind of ask an action is, for a channel event's `kind`. */
function askKind(a: ReceivedAction): "underline" | "writing" | "press" | "action" {
  if (a.type !== "ask") return "action";
  if (a.ask?.press) return "press";
  return a.ask?.underline ? "underline" : "writing";
}

/** Says what each kind is, as the first line of a channel event. */
const KIND_LINE = {
  underline: "underlined their writing to ask you",
  writing: "wrote by hand and lifted the pen",
  press: "pressed a button or a follow-up",
  action: "acted on your page",
} as const;

/**
 * A tablet ask (or a press on the agent's page) as a channel event for the user's Claude Code session (channel.ts):
 * a first line that says what happened and that the answer goes on the tablet, then the text wait_for_action gives
 * (actionText). meta: page (its number in list_pages), page_id, kind, and replace for a rethink.
 */
export function channelEvent(a: ReceivedAction, tablet: Tablet): ChannelEvent {
  const kind = askKind(a);
  const n = tablet.pages.findIndex((p) => p.id === a.page) + 1;
  const head =
    `The user ${KIND_LINE[kind]} on the Kobo tablet, ${pageRef(tablet, a.page)}. Answer on the tablet, not here: ` +
    `read_page(${pageArg(tablet, a.page)}) to see it, then edit_page as below.`;
  const meta: Record<string, string> = { ...(n > 0 ? { page: String(n) } : {}), page_id: a.page, kind };
  if (a.ask?.replace !== undefined && !a.ask.press) meta["replace"] = a.ask.replace;
  return { content: `${head}\n${actionText(a, "", tablet, "channel")}`, meta };
}

/** The state tool's line about channel sessions and the asks that wait. */
function channelStateLine(tablet: Tablet): string {
  const c = tablet.channelState;
  const refs = (ids: string[]) => ids.map((id) => pageRef(tablet, id)).join(", ");
  return (
    `Claude Code channel sessions: ${c.sessions}.` +
    (c.queued.length > 0 ? ` Asks waiting for a Claude session: ${refs(c.queued)} (wait_for_action takes them).` : "") +
    (c.unanswered.length > 0 ? ` Asks given to a session or an agent and not answered with edit_page yet: ${refs(c.unanswered)}.` : "")
  );
}

/** What an "ask" action says: where the user asked, and how to answer. */
function askLine(a: ReceivedAction, tablet: Tablet | undefined, via: Via): string {
  const ref = pageRef(tablet, a.page);
  const n = tablet ? tablet.pages.findIndex((p) => p.id === a.page) + 1 : 0;
  const target = n > 0 ? `page=${n}` : `page="${a.page}"`;
  const blank = a.ask?.kind === "blank" && (tablet?.record(a.page)?.text ?? "") === "";
  const what = a.ask?.press
    ? `The user pressed "${a.ask.press.humanFriendlyMessage}" (${a.ask.press.type}) on ${ref}, a page the bridge's Claude wrote; ` +
      (via === "call" ? "it comes to you because you are listening." : "it comes to your session over the tablet channel.")
    : a.ask?.underline
      ? `The user underlined what they wrote on ${ref}${blank ? ", a blank page" : ""} to ask you (no button): they want ` +
        "you to answer what they wrote or chose there."
      : a.ask?.auto
        ? `The user wrote by hand on ${ref}${blank ? ", a blank page" : ""} and lifted the pen, so the tablet sent the page by ` +
          "itself (no button): they want you to answer what they wrote or chose there."
        : `The user asked from ${ref}${blank ? ", a blank page they wrote on" : ""}: they want you to answer what they wrote or chose there.`;
  const replace = a.ask?.press ? undefined : a.ask?.replace;
  if (replace !== undefined) {
    // Rethink in place (tablet.ts replaceLines): the earlier answer page is rewritten whole, not this one appended to.
    const rn = tablet ? tablet.pages.findIndex((p) => p.id === replace) + 1 : 0;
    const rtarget = rn > 0 ? `page=${rn}` : `page="${replace}"`;
    return [what, ...replaceLines(rn > 0 ? `${rn} (${replace})` : replace, `answer with edit_page(${rtarget}, patch) with the whole answer again`)].join("\n");
  }
  const how = blank
    ? `Answer on that page: edit_page(${target}, patch) with your whole reply as the patch (root and its statements); ` +
      "the tablet draws it under their writing. Use show for a new page only when the page is full."
    : `Answer on that page: edit_page(${target}, patch) appending your reply after its content (re-declare root with your ` +
      "new parts at the end); the tablet draws it under their writing. Use show for a new page only when the page is full " +
      "or a new page is clearly better.";
  const lines = [what, ...(a.ask?.press ? [] : placeLines(a.ask?.space)), how];
  const words = a.ask?.inkmap;
  if (a.ask?.canvas && words && words.length > 0 && tablet?.can.has("marks")) {
    lines.push(
      `On the canvas, the words of the user's writing on that card have ids ${words.map((w) => w.id).join(" ")}` +
        " (view_canvas shows them on an image). You may also mark their writing with annotate, as a teacher marks a page.",
    );
  }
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
  if (p.png !== undefined) content.push(pngBlock(p.png));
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

// -- The canvas (phase P6) -------------------------------------------------------------

/** A page reference of the tools: its number in list_pages or its id. */
const pageRef_ = z.union([z.number().int().min(1), z.string().min(1).max(64)]);
const coord = z.number().finite().min(-MAX_COORD).max(MAX_COORD);
const rectSchema = z.object({ x: coord, y: coord, w: z.number().finite().min(1).max(MAX_COORD), h: z.number().finite().min(1).max(MAX_COORD) });
const sideSchema = z.enum(["right", "below", "left", "above"]);

/** show/ask: where the new card goes on a canvas. */
const placeSchema = z
  .object({
    beside: pageRef_.optional().describe("Put the card beside this card (its number in list_pages or its id)."),
    side: sideSchema.optional().describe('Which side of `beside` (default "right").'),
    x: coord.optional().describe("Or: its top left near this canvas point (moved to the nearest free place)."),
    y: coord.optional(),
    region: rectSchema.optional().describe("Or: inside this canvas rect (canvas px, as view_canvas gives boxes)."),
  })
  .optional()
  .describe("On a canvas: where the new card goes. Default: a free place in the user's view. Ignored on paper.");
const layoutSchema = z
  .object({
    width: cardWidthSchema
      .optional()
      .describe(
        `The card's layout width: px (${CARD_MIN_W} to ${CARD_MAX_W}; about 400 for a side note), or "${CARD_FULL}" ` +
          `for the screen width less margins (the tablet cuts a wider width to that). ${WIDE_CARDS}`,
      ),
    rotate: z
      .number()
      .finite()
      .min(-ROTATE_MAX)
      .max(ROTATE_MAX)
      .optional()
      .describe(`A slight tilt in degrees (at most ${ROTATE_MAX} either way), kept with the card; not drawn yet.`),
  })
  .optional()
  .describe("On a canvas: the new card's size hints. Ignored on paper.");

type PlaceArg = z.infer<typeof placeSchema>;
type LayoutArg = z.infer<typeof layoutSchema>;

/** The place and layout of show/ask as the tablet gets them, or a message when `beside` names no page. */
export function wherePage(tablet: Tablet, place: PlaceArg, layout: LayoutArg): { place?: CardPlace; layout?: CardLayout } | string {
  const out: { place?: CardPlace; layout?: CardLayout } = {};
  if (place) {
    const p: CardPlace = {};
    if (place.beside !== undefined) {
      const rec = tablet.record(place.beside);
      if (!rec) return `No page ${JSON.stringify(place.beside)} to place beside: give a number from list_pages or a page id.`;
      p.beside = rec.id;
      p.side = place.side ?? "right";
    } else if (place.region) {
      p.region = roundRect(place.region);
    } else if (place.x !== undefined && place.y !== undefined) {
      p.x = Math.round(place.x);
      p.y = Math.round(place.y);
    } else if (place.x !== undefined || place.y !== undefined || place.side !== undefined) {
      return "place needs beside (with side), both x and y, or region.";
    }
    if (Object.keys(p).length > 0) out.place = p;
  }
  if (layout) {
    const l: CardLayout = {};
    if (layout.width !== undefined) l.width = layout.width;
    if (layout.rotate !== undefined) l.rotate = Math.round(layout.rotate * 10) / 10;
    if (Object.keys(l).length > 0) out.layout = l;
  }
  return out;
}

function roundRect(r: Rect): Rect {
  return { x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.w), h: Math.round(r.h) };
}

/** What show/ask add about place and layout: nothing, or that a paper tablet ignores them. */
function whereNote(tablet: Tablet, where: { place?: CardPlace; layout?: CardLayout }): string {
  if (!where.place && !where.layout) return "";
  if (tablet.connected && !tablet.can.has("place")) return " The tablet is not on the canvas, so place and layout were ignored.";
  return "";
}

function box(r: Rect | undefined): string {
  return r ? `${r.x},${r.y} ${r.w}x${r.h}` : "?";
}

function marksList(marks: MarkReport[] | undefined): string {
  if (!marks || marks.length === 0) return "none";
  return marks.map((m) => `${m.id} ${m.kind}${m.target ? ` on ${m.target}` : ""}${m.text ? ` "${m.text}"` : ""}${m.box ? ` at ${box(m.box)}` : ""}`).join("; ");
}

/** The result of a canvas op that failed to reach the tablet, or was refused there; undefined when it went well. */
function opFailure(r: OpResult, what: string): CallToolResult | undefined {
  if (!r.ok) return textResult(`${what}: ${r.message}`, r.reason !== "cancelled");
  if (r.outcome?.error !== undefined) return textResult(`${what}: the tablet refused it: ${r.outcome.error}.`, true);
  return undefined;
}

/** annotate, remove_mark: the card's marks now, and what the tablet could not draw. */
function marksResult(tablet: Tablet, rec: PageRecord, r: OpResult, done: string): CallToolResult {
  const ref = pageRef(tablet, rec.id);
  const bad = opFailure(r, `Not done on ${ref}`);
  if (bad) return bad;
  const o = r.ok ? r.outcome : undefined;
  if (!o) return textResult(`The tablet has the marks for ${ref} but has not reported them yet; view_canvas shows them once it does.`);
  const lines = [`${done} on ${ref}. Claude's marks on it now: ${marksList(o.marks)}.`];
  if (o.errors && o.errors.length > 0) lines.push(`The tablet could not draw: ${o.errors.join("; ")}.`);
  return textResult(lines.join("\n"), o.errors !== undefined && o.errors.length > 0 && (o.marks ?? []).length === 0 && done === "Marked");
}

/** view_canvas: the canvas as drawn, clean and with ids, and the cards in it. */
export function viewResult(tablet: Tablet, r: OpResult): CallToolResult {
  const bad = opFailure(r, "No view of the canvas");
  if (bad) return bad;
  const v = r.ok ? r.outcome?.view : undefined;
  if (!v) return textResult("The tablet took the request but sent no view of the canvas in time; try again.", true);
  const lines = [
    `The canvas as drawn on the tablet: ${v.view ? `canvas rect ${box(v.view)}` : "the user's view"}` +
      `${v.scale !== undefined && v.scale !== 1 ? `, images scaled by 1/${v.scale}` : ""}. Boxes are canvas px.`,
  ];
  if (v.cards.length === 0) lines.push("No cards in it.");
  for (const c of v.cards) {
    const n = tablet.pages.findIndex((p) => p.id === c.id) + 1;
    const rec = tablet.record(c.id);
    const title = rec ? pageTitle(rec) : "";
    const words = c.words && c.words.length > 0 ? `; words ${c.words.map((w) => w.id).join(" ")}` : "";
    lines.push(
      `- ${n > 0 ? `page ${n} ` : ""}${c.id}${c.kind ? ` (${c.kind})` : ""}${title ? ` "${title}"` : ""} at ${box(c.box)}` +
        `${c.from ? `, answers ${c.from}` : ""}${words}${c.marks && c.marks.length > 0 ? `; your marks: ${marksList(c.marks)}` : ""}`,
    );
  }
  const images: CallToolResult["content"] = [];
  if (v.png !== undefined) images.push(pngBlock(v.png));
  if (v.somPng !== undefined) images.push(pngBlock(v.somPng));
  lines.push(
    images.length === 2
      ? "Two images follow: the canvas as the user sees it, then the same with small grey ids beside each card (its page id) and each word of the user's writing (w1, w2, ...): annotate takes those word ids."
      : images.length === 1
        ? "The image is the canvas as the user sees it."
        : "No image came with it.",
  );
  return { content: [{ type: "text", text: lines.join("\n") }, ...images] };
}

/** A new MCP server bound to the tablet. Stateless: one per HTTP request. */
export function createMcpServer(tablet: Tablet, texts: McpTexts, hooks?: McpHooks): McpServer {
  const server = new McpServer({ name: "openui-tablet", version: PACKAGE.version }, { instructions: INSTRUCTIONS });
  const openui = z.string().describe(`The page, in OpenUI Lang (see the tool description). At most ${MAX_PAGE_CHARS} characters.`);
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
        `at about ${DEFAULTS.pageCps} characters a second. Fails after about ${TABLET_DEFAULTS.connectWaitMs / 1000} s when no tablet is connected (the page is kept and drawn ` +
        "when it connects). To also get the user's answer, use ask. To change a page that is there, use edit_page. " +
        STYLE +
        "\n\n" +
        LANGUAGE_POINTER,
      inputSchema: { openui, place: placeSchema, layout: layoutSchema },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ openui: text, place, layout }, extra) => {
      const bad = checkPage(text);
      if (bad) return textResult(bad, true);
      const where = wherePage(tablet, place, layout);
      if (typeof where === "string") return textResult(where, true);
      const r = await tablet.show(text, "mcp show", extra.signal, where);
      if (!r.ok) return showFailure(r)!;
      return textResult(
        `Shown: page ${tablet.pages.length} of the document (${r.page.id}), ${text.length} characters, streamed in ${(r.streamMs / 1000).toFixed(1)} s.` +
          whereNote(tablet, where),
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
        "tablet asks by itself (or once they underline their writing: underline: true), and that comes to you as an " +
        "action of type \"ask\" with auto: true (answer it on that page with edit_page; with replace: <page id>, " +
        "rewrite that earlier answer page whole instead). " +
        STYLE +
        "\n\n" +
        LANGUAGE_POINTER,
      inputSchema: { openui, timeout_s: timeoutS, place: placeSchema, layout: layoutSchema },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ openui: text, timeout_s, place, layout }, extra) => {
      const bad = checkPage(text);
      if (bad) return textResult(bad, true);
      const where = wherePage(tablet, place, layout);
      if (typeof where === "string") return textResult(where, true);
      const seconds = timeout_s ?? DEFAULT_WAIT_S;
      return tablet.agentCall(async () => {
        const shown = await withProgress(extra, seconds, "drawing the page", tablet.show(text, "mcp ask", extra.signal, where));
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
        `or a timeout note. While it waits (and for ${GRACE_S} s after), you listen: there is no Ask button; when the user ` +
        "writes on any page and lifts the pen (or underlines their writing: underline: true), the tablet asks by itself, " +
        "and that comes to you as an action of type \"ask\" with auto: true (with replace: <page id>, rewrite that " +
        "earlier answer page whole with edit_page), as does a press on a page the bridge's Claude wrote, with that page's number, its form " +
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
        `in order with new pages. At most ${MAX_PAGE_CHARS} characters. ` +
        ON_THE_PAGE +
        " " +
        STYLE,
      inputSchema: {
        page: z
          .union([z.number().int().min(1), z.string().min(1).max(64)])
          .optional()
          .describe("The page's number in list_pages (1 is the oldest) or its id. Default: the last page."),
        patch: z.string().describe(`The OpenUI Lang patch: only the changed or new statements. At most ${MAX_PAGE_CHARS} characters.`),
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
        "last seen, the form state of the latest action, and the user's asks that wait for a Claude session or for your " +
        "answer. list_pages and read_page show the whole document.",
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
        channelStateLine(tablet),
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

  // -- The canvas (phase P6) ---------------------------------------------------------

  server.registerTool(
    "view_canvas",
    {
      title: "See the canvas",
      description:
        "On the OpenUI canvas: an image of the canvas as the user sees it now (their view, or the region or card you " +
        "name), then the same image with small grey ids beside each card and each word of the user's writing (set of " +
        "mark), and the list of the cards in it: page id and number, box in canvas px, what it answers, its word ids " +
        "and your marks on it. Use it before you place a card with show/ask place or mark writing with annotate, when " +
        "you have not seen the canvas this turn. Only on the canvas app.",
      inputSchema: {
        region: rectSchema.optional().describe("A canvas rect to show (canvas px). Default: the user's view."),
        page: pageRef_.optional().describe("Or: one card, by its number in list_pages or its id."),
      },
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    async ({ region, page }, extra) => {
      let body: Record<string, unknown> = {};
      if (page !== undefined) {
        const rec = tablet.record(page);
        if (!rec) return textResult(`No page ${JSON.stringify(page)}: give a number from list_pages or a page id.`, true);
        body = { card: rec.id };
      } else if (region) {
        body = { region: roundRect(region) };
      }
      const r = await tablet.runOp("view", undefined, JSON.stringify(body), "mcp view_canvas", extra.signal);
      return viewResult(tablet, r);
    },
  );

  server.registerTool(
    "move_card",
    {
      title: "Move a card on the canvas",
      description:
        "On the OpenUI canvas: moves one card (a page) by dx, dy, to a canvas point x, y, or beside another card. The " +
        "tablet moves it to the nearest free place there, and cards linked to it (its answers) move with it. Returns " +
        "its new box. Refused while the user is moving that card. Use it only when the user asks, or to tidy right after " +
        "you placed a card.",
      inputSchema: {
        page: pageRef_.describe("The card to move: its number in list_pages or its id."),
        dx: coord.optional().describe("Move by this many canvas px right (negative: left)."),
        dy: coord.optional().describe("Move by this many canvas px down (negative: up)."),
        x: coord.optional().describe("Or: put its top left near this canvas point."),
        y: coord.optional(),
        beside: pageRef_.optional().describe("Or: put it beside this card."),
        side: sideSchema.optional().describe('Which side of `beside` (default "right").'),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ page, dx, dy, x, y, beside, side }, extra) => {
      const rec = tablet.record(page);
      if (!rec) return textResult(`No page ${JSON.stringify(page)}: give a number from list_pages or a page id.`, true);
      let body: Record<string, unknown>;
      if (beside !== undefined) {
        const other = tablet.record(beside);
        if (!other) return textResult(`No page ${JSON.stringify(beside)} to move beside.`, true);
        if (other.id === rec.id) return textResult("A card cannot go beside itself.", true);
        body = { beside: other.id, side: side ?? "right" };
      } else if (x !== undefined && y !== undefined) {
        body = { x: Math.round(x), y: Math.round(y) };
      } else if (dx !== undefined || dy !== undefined) {
        body = { dx: Math.round(dx ?? 0), dy: Math.round(dy ?? 0) };
      } else {
        return textResult("Give dx and dy, both x and y, or beside.", true);
      }
      const r = await tablet.runOp("move", rec.id, JSON.stringify(body), "mcp move_card", extra.signal);
      const bad = opFailure(r, `Card ${pageRef(tablet, rec.id)} not moved`);
      if (bad) return bad;
      const now = r.ok ? r.outcome?.card : undefined;
      return textResult(
        now
          ? `Moved ${pageRef(tablet, rec.id)}: it is at ${box(now)} now (canvas px).`
          : `The tablet has the move of ${pageRef(tablet, rec.id)} but has not reported the new place yet.`,
      );
    },
  );

  server.registerTool(
    "pan_view",
    {
      title: "Move the user's view of the canvas",
      description:
        "On the OpenUI canvas: moves the user's view (never a card): centres a card or a canvas point x, y, or moves " +
        "the view by dx, dy canvas px. It glides there in a few quick frames, then the screen refreshes. Returns the " +
        "view it shows now. Refused while the user touches the screen or carries a card. Use it when the user asks, " +
        "or to show them a card you just placed outside their view.",
      inputSchema: {
        page: pageRef_.optional().describe("Centre this card: its number in list_pages or its id."),
        x: coord.optional().describe("Or: centre this canvas point."),
        y: coord.optional(),
        dx: coord.optional().describe("Or: move the view this many canvas px right (negative: left)."),
        dy: coord.optional().describe("Move the view this many canvas px down (negative: up)."),
        glide: z.boolean().optional().describe("False: jump there in one frame. Default true."),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ page, x, y, dx, dy, glide }, extra) => {
      let body: Record<string, unknown>;
      if (page !== undefined) {
        const rec = tablet.record(page);
        if (!rec) return textResult(`No page ${JSON.stringify(page)}: give a number from list_pages or a page id.`, true);
        body = { card: rec.id };
      } else if (x !== undefined && y !== undefined) {
        body = { x: Math.round(x), y: Math.round(y) };
      } else if (dx !== undefined || dy !== undefined) {
        body = { dx: Math.round(dx ?? 0), dy: Math.round(dy ?? 0) };
      } else {
        return textResult("Give page, both x and y, or dx and dy.", true);
      }
      body["glide"] = glide ?? true;
      const r = await tablet.runOp("pan", undefined, JSON.stringify(body), "mcp pan_view", extra.signal);
      const shown = r.ok ? r.outcome?.shown : undefined;
      if (shown && r.ok && r.outcome?.error !== undefined) {
        return textResult(`The view stopped on the way (${r.outcome.error}): it shows ${box(shown)} now (canvas px).`);
      }
      const bad = opFailure(r, "View not moved");
      if (bad) return bad;
      return textResult(
        shown ? `The view shows ${box(shown)} now (canvas px).` : "The tablet has the pan but has not reported the view yet.",
      );
    },
  );

  const markSchema = z.object({
    kind: z.enum(MARK_KINDS).describe(
      "underline, wave (wavy underline), circle, box, strike, brush (hatch over something wrong), caret (insert " +
        "mark), tick, cross, bracket (in the margin), note (an arrow to a short note in free space).",
    ),
    target: z
      .union([z.string().min(1).max(20), z.array(z.string().min(1).max(20)).min(1).max(MAX_MARKS)])
      .describe('A word id ("w3"), a line id ("l2"), a run of words ("w3-w5"), a list of those, or "card" (all the writing).'),
    text: z.string().max(400).optional().describe(`Only for a note: at most ${NOTE_MAX_CHARS} characters.`),
    side: z.enum(["before", "after", "left", "right"]).optional().describe('caret: "before" or "after" the word; bracket: "left" or "right".'),
  });

  server.registerTool(
    "annotate",
    {
      title: "Mark the user's writing",
      description:
        "On the OpenUI canvas: draws marks by hand on the user's handwriting on one card, as a teacher marks a page: " +
        "underline, wave, circle, box, strike, brush, caret, tick, cross, bracket, or a note (an arrow from the words to " +
        `a short note of at most ${NOTE_MAX_CHARS} characters, which the tablet puts in free space beside the writing). ` +
        "Targets are the word and line ids of view_canvas (or of the ask). Marks go on or around the writing and never " +
        "change it; your words never go on it, only in a note. Returns the marks on the card now (id, kind, box) and the " +
        "lines the tablet could not draw. Mark only what helps: a wrong word, the key word, a tick for a right answer.",
      inputSchema: {
        page: pageRef_.describe("The card with the user's writing: its number in list_pages or its id."),
        marks: z.array(markSchema).min(1).max(MAX_MARKS),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ page, marks }, extra) => {
      const rec = tablet.record(page);
      if (!rec) return textResult(`No page ${JSON.stringify(page)}: give a number from list_pages or a page id.`, true);
      const lines = markLines(marks);
      if (!lines.ok) return textResult(lines.error, true);
      const r = await tablet.runOp("marks", rec.id, `${lines.lines.join("\n")}\n`, "mcp annotate", extra.signal);
      return marksResult(tablet, rec, r, "Marked");
    },
  );

  server.registerTool(
    "remove_mark",
    {
      title: "Remove your marks from the user's writing",
      description:
        "On the OpenUI canvas: removes marks you (or the bridge's Claude) drew on one card, by mark id (from annotate, " +
        "view_canvas or read_page), or all of them. Only Claude's marks: the user's ink is never removed.",
      inputSchema: {
        page: pageRef_.describe("The card: its number in list_pages or its id."),
        ids: z.array(z.string().regex(/^m\d+$/)).min(1).max(MAX_MARKS).optional().describe('Mark ids, e.g. ["m2"].'),
        all: z.boolean().optional().describe("True: all of Claude's marks on the card."),
      },
      annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: true },
    },
    async ({ page, ids, all }, extra) => {
      const rec = tablet.record(page);
      if (!rec) return textResult(`No page ${JSON.stringify(page)}: give a number from list_pages or a page id.`, true);
      if (!all && (!ids || ids.length === 0)) return textResult("Give ids, or all: true.", true);
      const r = await tablet.runOp("marks", rec.id, `${removeLine(all ? "all" : ids!)}\n`, "mcp remove_mark", extra.signal);
      return marksResult(tablet, rec, r, "Removed");
    },
  );

  /** request_clear, remove_cards: the request on the tablet, then what the user chose (marks.ts requestOutcome). */
  const runRequest = async (req: CanvasRequest, by: string, extra: Extra, refused: Refusal[] = []): Promise<CallToolResult> => {
    const r = await withProgress(
      extra,
      REQUEST_WAIT_S,
      "waiting for the user's tap on the tablet",
      tablet.runOp(req.op, undefined, requestBody(req), by, extra.signal),
    );
    const what = req.op === "clear" ? "Not asked to clear the canvas" : "Not asked to delete the cards";
    if (!r.ok) return textResult(`${what}: ${r.message}`, r.reason !== "cancelled");
    const outcome = r.outcome && { ...r.outcome, refused: [...refused, ...(r.outcome.refused ?? [])] };
    const said = requestOutcome(req, outcome);
    return textResult(said.text, said.error);
  };

  server.registerTool(
    "request_clear",
    {
      title: "Ask the user to clear the canvas",
      description:
        "On the OpenUI canvas: asks the user to clear the whole canvas. The tablet shows the same hand-drawn banner as " +
        'its own Clear button ("Clear the whole canvas?", "It is archived, not deleted.", Clear / Keep). Only the ' +
        "user's tap on Clear clears it: the tablet archives the canvas (nothing is deleted) and starts an empty one, and " +
        "the bridge drops its page history and asks, as new_document does. Returns what the user chose: cleared, kept, " +
        `or no answer within ${REQUEST_WAIT_S} s (the banner then goes away and nothing changes). Use it only when the ` +
        "user asks to clear the canvas or start over on it.",
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async (extra) => runRequest({ op: "clear" }, "mcp request_clear", extra),
  );

  server.registerTool(
    "remove_cards",
    {
      title: "Ask the user to delete your answer cards",
      description:
        "On the OpenUI canvas: asks the user to delete some of Claude's own answer cards (cards placed as an answer to " +
        "the user's writing; view_canvas lists what each card answers). Cards that answer them go too. The tablet " +
        'shows the same hand-drawn banner as its own delete cross ("Delete this card?", "Delete these 3 cards?", ' +
        "Delete / Keep); only the user's tap on Delete deletes them. The user's writing, a page that answers nothing, " +
        "and a card the user wrote on are refused, with why, and never asked about. Returns the cards deleted, kept, or " +
        `no answer within ${REQUEST_WAIT_S} s, and the refused ones. Use it only when the user asks to remove your answers.`,
      inputSchema: {
        pages: z
          .array(pageRef_)
          .min(1)
          .max(MAX_REMOVE_CARDS)
          .describe("Your answer cards to delete: each one's number in list_pages or its id."),
      },
      annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    async ({ pages }, extra) => {
      const cards: string[] = [];
      const refused: Refusal[] = [];
      for (const p of pages) {
        const rec = tablet.record(p);
        if (rec) {
          if (!cards.includes(rec.id)) cards.push(rec.id);
        } else refused.push({ id: String(p), why: "no such page: give a number from list_pages or a page id" });
      }
      const req: CanvasRequest = { op: "remove", cards };
      if (cards.length === 0) {
        return textResult(requestOutcome(req, { choice: "refused", refused }).text, true);
      }
      return runRequest(req, "mcp remove_cards", extra, refused);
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
  // The install guide, read from the package on each request (one source: the skill file).
  server.registerResource(
    "kobo-install",
    INSTALL_URI,
    {
      title: "Install OpenUI on a Kobo",
      description: "The step-by-step guide: KOReader, NickelMenu and the OpenUI plugin on a Kobo, over USB.",
      mimeType: "text/markdown",
    },
    async (uri) => ({ contents: [{ uri: uri.href, mimeType: "text/markdown", text: readSkill(INSTALL_SKILL) }] }),
  );
  server.registerPrompt(
    "kobo-install",
    {
      title: "Install OpenUI on a Kobo",
      description: "The step-by-step guide to set up the Kobo, for a client that has no shell to run the guide command.",
    },
    async () => ({ messages: [{ role: "user", content: { type: "text", text: readSkill(INSTALL_SKILL) } }] }),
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
  // A stdio front names its session: its latest request makes it the active channel session (channel.ts).
  const session = req.headers[SESSION_HEADER];
  if (typeof session === "string" && SESSION_ID.test(session)) tablet.touchSession(session);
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

/**
 * GET /channel?session=<id>: the stream of a stdio front whose client is a Claude Code channel session (channel.ts),
 * this machine only. Each ask routed to that session (Tablet.routeAsk) is one SSE event whose data is a
 * ChannelEvent (channelEvent); the front writes it to its client as a notifications/claude/channel notification. The
 * stream stays open until the front or the bridge ends.
 */
export async function handleChannel(req: IncomingMessage, res: ServerResponse, tablet: Tablet): Promise<void> {
  const refused = localOnly(req);
  if (refused) return jsonRpcError(res, 403, refused);
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return jsonRpcError(res, 405, "Use GET /channel?session=<id>.");
  }
  const id = new URL(req.url ?? "/", "http://localhost").searchParams.get("session") ?? "";
  if (!SESSION_ID.test(id)) return jsonRpcError(res, 400, "GET /channel needs session=<id> (letters, digits, dashes; at most 64).");
  res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-store", Connection: "keep-alive" });
  res.write(": open\n\n");
  const close = tablet.openChannel(id, (a) => {
    if (res.destroyed || res.writableEnded) return false;
    res.write(`data: ${JSON.stringify(channelEvent(a, tablet))}\n\n`);
    return true;
  });
  res.on("close", close);
}
