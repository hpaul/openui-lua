// The answer style the bridge gives its own Claude (eink-note.txt, "Answer style") and agents (mcp.ts, STYLE): a
// mix of components chosen by the shape of the content, naming only components the e-ink adapter draws, with
// examples that are valid OpenUI Lang for the pinned chat library. What the adapter draws comes from the adapter
// itself: adapters/eink/layout.lua supported() (its handlers), run by test/eink-components.lua under luajit or lua,
// and the parts its handlers draw, named as strings there (`it.type == "StepsItem"`, `sections("SectionItem")` in
// adapters/eink/components/*.lua). Run: npm test.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import type { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { createApp } from "../src/app.ts";
import { findOnPath } from "../src/claude-code.ts";
import { REPO } from "../src/config.ts";
import { memoryEventLog } from "../src/events.ts";
import { STYLE, WIDE_CARDS } from "../src/mcp.ts";
import { loadSystem, SYSTEM_FILES } from "../src/reply.ts";
import { Tablet } from "../src/tablet.ts";
import { config, mcpClient, serve, tabletOptions } from "./harness.ts";

const HELPER = new URL("./eink-components.lua", import.meta.url).pathname;
const COMPONENTS = join(REPO, "adapters/eink/components");

/**
 * Drawn by the adapter, but on the Kobo only as a crossed frame: the host shows local files only
 * (hosts/koreader/paint.lua, can_image), and Claude has none. The note names them only to rule them out.
 */
const NOT_ON_KOBO = ["Image", "ImageBlock", "ImageGallery"];

/** A component for each shape of content: steps, comparisons, numbers, status, actions, folded detail, next asks. */
const SHAPES = [
  "Steps", "Table", "BarChart", "LineChart", "Callout", "TagBlock", "ListBlock", "Form", "CheckBoxGroup",
  "RadioGroup", "TextArea", "Accordion", "Tabs", "FollowUpBlock",
];

/** The line of the note that rules components out; every other line may name only components to use. */
const NOT_LINE = "Not on this tablet:";

/** Words that are also names of components outside the library (Text, in OpenUI's examples). */
const WORDS = new Set(["Text"]);

interface Program {
  errors: string[];
  children: string[];
  count: Map<string, number>;
}

/** Runs the Lua helper on `programs`: what the adapter has handlers for, and how the chat library reads each. */
function lua(programs: string[]): { handlers: Set<string>; programs: Program[] } {
  const bin = findOnPath("luajit") ?? findOnPath("lua");
  assert.ok(bin, "luajit or lua is on PATH (the repository's Lua tests need them too)");
  const r = spawnSync(bin, [HELPER, REPO], { input: programs.join("\n----\n"), encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  const handlers = new Set<string>();
  const out: Program[] = [];
  for (const line of r.stdout.split("\n")) {
    const [kind, ...rest] = line.split(" ");
    const cur = out[out.length - 1];
    if (kind === "drawn") for (const t of rest) handlers.add(t);
    else if (kind === "program") out.push({ errors: [], children: [], count: new Map() });
    else if (kind === "error" && cur) cur.errors.push(rest.join(" "));
    else if (kind === "children" && cur) cur.children = rest.filter((t) => t !== "");
    else if (kind === "count" && cur) cur.count.set(rest[0] ?? "", Number(rest[1]));
  }
  assert.equal(out.length, programs.length, r.stdout);
  return { handlers, programs: out };
}

/** The type names the adapter's handlers name as strings: the parts they draw inside a parent (StepsItem, Col, ...). */
function parts(): Set<string> {
  const found = new Set<string>();
  for (const file of readdirSync(COMPONENTS).filter((f) => f.endsWith(".lua"))) {
    for (const m of readFileSync(join(COMPONENTS, file), "utf8").matchAll(/"([A-Z]\w*)"/g)) found.add(m[1] ?? "");
  }
  return found;
}

/** The names in `text` of the components in `names`, as whole words (not an action step such as @ToAssistant). */
function mentions(text: string, names: Iterable<string>): string[] {
  return [...names].filter((n) => new RegExp(`(?<![@\\w])${n}\\b`).test(text)).sort();
}

/** The example programs of the note: each starts with `root = ` and ends at a blank line. */
function examples(note: string): string[] {
  return [...note.matchAll(/^root = [^\n]*(?:\n(?!\n)[^\n]*)*/gm)].map((m) => m[0]);
}

/** The note without its example programs and without the line that rules components out. */
function prose(note: string): string {
  let text = note;
  for (const ex of examples(note)) text = text.replace(ex, "");
  return text
    .split("\n")
    .filter((l) => !l.startsWith(NOT_LINE))
    .join("\n");
}

let systemPrompt: string;
let note: string;
let notLine: string;
/** The chat library's components. */
let library: Set<string>;
/** Every component name OpenUI's prompt uses: the library's, and the ones only its examples use. */
let known: Set<string>;
/** Library components the adapter draws, with a handler or as a part of one. */
let drawn: Set<string>;
/** Of those, the ones an answer may use on the Kobo. */
let usable: Set<string>;

before(() => {
  const spec = JSON.parse(readFileSync(join(REPO, "examples/library/openui-chat.json"), "utf8")) as { components: object };
  library = new Set(Object.keys(spec.components));
  const { handlers } = lua([]);
  const p = parts();
  drawn = new Set([...library].filter((n) => handlers.has(n) || p.has(n)));
  usable = new Set([...drawn].filter((n) => !NOT_ON_KOBO.includes(n)));
});

before(async () => {
  assert.deepEqual(SYSTEM_FILES.slice(0, 2), ["system-prompt.txt", "eink-note.txt"], "the note comes right after OpenUI's prompt");
  [systemPrompt = "", note = ""] = await loadSystem();
  notLine = note.split("\n").find((l) => l.startsWith(NOT_LINE)) ?? "";
  known = new Set(library);
  for (const m of systemPrompt.matchAll(/(?<![@\w])([A-Z][A-Za-z]*)\(/g)) known.add(m[1] ?? "");
  for (const w of WORDS) known.delete(w);
});

describe("the component lists", () => {
  it("come from the adapter: every library component is drawn, and the checked lists are drawn too", () => {
    // The adapter keeps the whole official library (it skips only what is not in it).
    assert.deepEqual([...library].filter((n) => !drawn.has(n)), []);
    for (const n of [...NOT_ON_KOBO, ...SHAPES]) assert.ok(drawn.has(n), `${n} is drawn`);
  });
});

describe("eink-note.txt, Answer style", () => {
  it("names a component for each shape of content", () => {
    assert.match(note, /^## Answer style$/m);
    assert.deepEqual(SHAPES.filter((n) => !mentions(prose(note), [n]).length), []);
    assert.match(note, /mix them: when the content allows, one card has 3 to 5 different kinds/);
    assert.match(note, /never add one as filler, and never force content into one that does not fit it/);
  });

  it("names only components the adapter draws and the Kobo shows", () => {
    const named = mentions(prose(note), known);
    assert.deepEqual(named.filter((n) => !usable.has(n)), [], "named but not usable on the Kobo");
    assert.ok(named.length >= 20, `a wide choice (${named.join(", ")})`);
  });

  it("rules out, on one line, the images and the components OpenUI's examples use outside the library", () => {
    const ruled = mentions(notLine, known);
    assert.deepEqual(NOT_ON_KOBO.filter((n) => !ruled.includes(n)), []);
    assert.deepEqual(ruled.filter((n) => usable.has(n)), [], "a usable component is ruled out");
    assert.ok(ruled.some((n) => !library.has(n)), "names one of the examples' components outside the library");
  });

  it("has examples that are valid for the chat library and mix 3 to 5 kinds", () => {
    const list = examples(note);
    assert.ok(list.length >= 3, `${list.length} examples`);
    const kinds = new Set<string>();
    for (const [i, p] of lua(list).programs.entries()) {
      assert.deepEqual(p.errors, [], `example ${i + 1} parses`);
      assert.deepEqual([...p.count.keys()].filter((t) => !usable.has(t)), [], `example ${i + 1} uses only usable components`);
      const distinct = new Set(p.children);
      assert.ok(distinct.size >= 3 && distinct.size <= 5, `example ${i + 1} mixes ${[...distinct].join(", ")}`);
      for (const k of distinct) kinds.add(k);
      // Its own limits: at most 3 items, at most 2 follow-ups.
      for (const item of ["StepsItem", "ListItem", "RadioItem", "CheckBoxItem"]) assert.ok((p.count.get(item) ?? 0) <= 3, item);
      assert.ok((p.count.get("FollowUpItem") ?? 0) <= 2, "follow-ups");
    }
    assert.ok(kinds.size >= 6, `the examples differ (${[...kinds].join(", ")})`);
  });

  it("shows a tappable ListItem: an action label (4th argument) and an action (5th)", () => {
    const item = /ListItem\([^\n]*?\)\)/.exec(prose(note))?.[0];
    assert.ok(item, "a ListItem example");
    const [p] = lua([`root = Card([list])\nlist = ListBlock([${item}])`]).programs;
    assert.deepEqual(p?.errors, []);
    assert.equal(p?.count.get("ListItem"), 1);
    assert.match(item, /^ListItem\("[^"]*", "[^"]*", null, "[^"]+", @ToAssistant\(/);
  });

  it("keeps the e-ink limits and the earlier rules", () => {
    for (const rule of [
      "small 7-inch e-ink tablet",
      "keep the whole answer inside it",
      "The screen has no colour",
      "Text only as short labels, or one short sentence",
      "Answer the question first: the first component is the answer itself, not an introduction.",
      "Plain, easy English (the user is not a native speaker).",
      "No filler, no subtitle that repeats the title, no closing remarks.",
      "At most 3 list items or table rows, unless the user asks for more.",
      "At most 2 follow-ups.",
      "never restate their question",
    ]) {
      assert.ok(note.includes(rule), rule);
    }
  });
});

describe("mcp.ts STYLE, for agents", () => {
  let server: ReturnType<typeof createApp>;
  let client: Client;
  let tablet: Tablet;

  before(async () => {
    tablet = new Tablet(tabletOptions(memoryEventLog()));
    server = createApp(config(), undefined, tablet, { systemPrompt, einkNote: note });
    client = await mcpClient(await serve(server));
  });

  after(async () => {
    await client.close();
    tablet.close();
    server.close();
    server.closeAllConnections();
  });

  it("names a component for each shape, and only components the adapter draws and the Kobo shows", () => {
    assert.deepEqual(SHAPES.filter((n) => !mentions(STYLE, [n]).length), []);
    assert.deepEqual(mentions(STYLE, known).filter((n) => !usable.has(n)), []);
    assert.match(STYLE, /one card has 3 to 5 different kinds/);
    assert.match(STYLE, /A ListItem can be tapped only with both an action label and an action/);
  });

  it("goes out in the server's instructions with the canvas rules, and the note with examples is a resource", async () => {
    const instructions = client.getInstructions() ?? "";
    assert.ok(instructions.includes(STYLE));
    for (const rule of ["request_clear", "remove_cards", "annotate marks", "Never offer the user an action you have no tool for."]) {
      assert.ok(instructions.includes(rule), rule);
    }
    const r = await client.readResource({ uri: "openui://eink-note" });
    assert.equal((r.contents[0] as { text?: string } | undefined)?.text, note);
  });

  it("tells agents to stay content-sized and to ask for a full-width card only for wide content", async () => {
    assert.match(WIDE_CARDS, /^Stay content-sized by default \(no layout\.width/);
    assert.match(WIDE_CARDS, /a Table with 4 or more columns, a chart with many points, a timeline, side-by-side views/);
    assert.match(WIDE_CARDS, /use layout\.width "full" for those\.$/);
    assert.ok((client.getInstructions() ?? "").includes(WIDE_CARDS), "in the canvas rules");
    const { tools } = await client.listTools();
    for (const name of ["show", "ask"]) {
      const layout = tools.find((t) => t.name === name)?.inputSchema.properties?.["layout"] as
        | { properties?: { width?: { description?: string } } }
        | undefined;
      const description = layout?.properties?.width?.description ?? "";
      assert.ok(description.includes(WIDE_CARDS), `${name}: layout.width says when to go wide`);
      assert.match(description, /"full" for the screen width less margins/, name);
    }
  });
});
