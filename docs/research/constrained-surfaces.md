# How OpenUI renderers degrade on constrained surfaces

Date: 2026-12-11. Method: shallow clones, code read only, nothing run.
Clones were shallow clones of the GitHub repositories named below (11 Dec 2026).
Paths below are relative to the clone named in each section.

## 1. Short answer

- Every surface keeps the same parser and swaps only the render functions.
  The component list is cut down per surface, and that reduced list is what
  goes into the model's prompt.
- Things the surface cannot show are handled in four ways: dropped, simplified
  to text, rasterised to an image, or rejected with an error sent back to the
  model. Silent dropping is the parser default. The better projects add strict
  checks on top.
- Streaming on slow surfaces is always "render the complete-lines prefix, skip
  if unchanged, debounce, replace with the final render". One project (the
  WhatsApp adapter) refuses to show partial output at all.

## 2. thesysdev/openui: packages/channels

Files: `packages/channels/ARCHITECTURE.md`, `src/core/walker.ts`,
`src/core/types.ts`, `src/<platform>/library.ts`, `src/<platform>/stream.ts`,
`src/ui/charts.tsx`, `src/slack/charts.ts`.

### Component mapping

One library per platform. Each component carries its own render function
(`defineBlockComponent` in `src/core/walker.ts`). The Zod schema and the
description of each component become the prompt (ARCHITECTURE.md, "Component
vocabulary").

| Platform | Output | Notable vocabulary |
|---|---|---|
| Slack | Block Kit | about 40 components: Header, Section, Fields, Chart, Table, Button, Select, Form |
| WhatsApp | array of Cloud API messages | Header, Text, Fields, Divider, Image, Chart, Location, Table, Markdown, Card (max 3 buttons), Select (max 10 options). No forms (`src/whatsapp/library.ts`, header comment) |
| Telegram | one card, edited in place | typed blocks, tables, checklists, Details, Chart, inline keyboard |
| Teams | Adaptive Card 1.5 | Table, FactSet, Columns, inline Input fields plus one submit button |
| Discord | components v2 message | max 40 components and 4000 chars of text (`src/discord/library.ts`, prompt rules) |

### What happens to what the surface cannot show

- **Unknown component or prop: dropped silently.** `walk()` in
  `src/core/walker.ts` returns `[]` when a node's type has no render function.
  The parser does the same by spec (`spec/language.md` section 8.2,
  `unknown-component`: "Component dropped").
- **Over a hard limit: clipped or cut, with a console warning.** WhatsApp Card
  keeps the first 3 buttons (`nodes.slice(0, 3)`) and warns. Select keeps 10
  options. Labels are clipped with an ellipsis (`clip(s, n)`: 20 chars for a
  button, 24 for a list row, 1024 for body, 4096 for a text message).
  Slack charts are clipped to 20 points, 12 slices, 20-char labels
  (`src/slack/charts.ts`).
- **Simplified to text.** WhatsApp Table becomes a monospace aligned block in
  triple backticks. Divider becomes a row of dash characters. Fields become
  `*label:* value` lines. Header becomes one bold line.
  Same file, `Table`, `Divider`, `Fields`, `Header`.
- **Rasterised.** Charts on WhatsApp, Telegram, Discord, Teams (and Slack past
  the 2-chart limit) are drawn to a PNG. The render function only records a
  `ChartSpec` (`ctx.addChart`) and emits a placeholder. The transport then
  rasterises and uploads it. Slack: native `data_visualization` first, PNG as
  the fallback (ARCHITECTURE.md, "Charts").
- **Error card.** If the root does not parse, `errorMessage()` returns a fixed
  fallback message (`ChannelLibrary` in `src/core/types.ts`).

### Charts

`src/ui/charts.tsx`: recharts draws an SVG at a fixed 420x260 logical size,
resvg turns it into a PNG at 2x. Comment in the file: "chat apps show images
~300px wide, so text stays legible". The legend is drawn into the SVG by hand
because recharts renders it as HTML. Six fixed colours. Light and dark theme.
The data type is renderer-neutral: `ChartSpec { type, labels, values, title,
series, xLabel, yLabel }` (`src/ui/types.ts`, used in
`src/telegram/library.ts` lines 199-230). That split (model writes data, host
picks the drawing) is the useful part.

### Interaction on limited input

- Slack, Telegram, Teams: the message is edited in place. The host stores
  `{ source, state }` per message. A tap sends an action id. The engine
  re-parses, restores state, applies the action, re-renders, edits the message
  (ARCHITECTURE.md, "Interaction flow").
- One normalised event covers every input style: `Interaction { actionId?,
  value?, patch? }` (`src/core/types.ts`). `patch` is a batch of field values
  (Teams `Action.Submit`, WhatsApp Flow). This is the key trick for a slow
  screen: many edits, one submit, one refresh.
- WhatsApp cannot edit. Every tap produces a NEW message, so the prompt tells
  the model to keep cards short and self-contained.
- Reply ids carry the action in a short string (`chat:{"a":...,"v":...}`;
  Telegram has a 64-byte limit, so the prompt says "Option values must be
  SHORT ids").

### Streaming

`src/slack/stream.ts` and `src/discord/stream.ts`:
- Buffer the model text. On a timer, cut at the last newline
  (`buf.lastIndexOf("\n")`), render that prefix, and edit the message.
- Skip when the output is unchanged (`body === lastSent`), when nothing
  renders, or when the render is the error card. Swallow all errors. Previews
  are "pure best-effort".
- Charts are dropped from previews (no uploads mid-stream). Queries use
  defaults instead of calling tools.
- Debounce comes from the platform rate limit, not from taste: Slack 500 ms
  (`chat.update` about 50 per minute), Discord 1200 ms (about 5 edits per
  5 s). The final full render replaces the preview in the same message.
- The Slack prompt rule that makes this look good: "Statement order:
  `root = Root([...])` FIRST, then $variable declarations, then each component
  in the order it appears in the card ... so this order makes the UI build
  top-to-bottom" (`src/slack/library.ts` line 903).

### Keeping the model inside the surface

- A reduced library per platform, plus platform rules in `additionalRules` of
  `library.prompt(...)`. Examples (all in `buildSystemPrompt`):
  - WhatsApp: "A Card holds AT MOST 3 buttons. For more choices, use a Select";
    "Messages cannot be edited"; "prefer one focused card over long
    dashboards".
  - Discord: "A message holds at most 40 components and 4000 characters";
    "Discord has no text or number inputs in messages".
  - Telegram and Teams: "Everything renders into ONE ... message that updates
    in place"; "Keep to 6 or fewer buttons"; "Only use Image with a URL you
    know is a direct image file ... use Chart".
- Intentional gaps are written down (ARCHITECTURE.md: "Intentionally not
  covered: external_select ... file_input ...").
- Hard caps still clip, so a bad model output cannot break the payload.

## 3. thesysdev/openui: spec/prompt.md and the library declaration

- A LibrarySpec is one JSON document: `id`, `root`, `schema` (JSON Schema, one
  `$defs` entry per component), `components` (signature plus description),
  `componentGroups`, `functions`, `actions` (`spec/prompt.md` section 2).
- Rule that matters for us: "The prompt MUST NOT teach features the target
  client does not support" (section 1). The options `toolCalls`, `bindings`,
  `builtinFunctions`, `editMode`, `inlineMode` switch whole prompt sections on
  and off (section 4.2).
- `library.extend({ components: { remove: [...] } })` removes components from
  the list, from every slot union, and from groups (section 2.8). This is the
  clean way to derive a reduced library from a big one.
- "The LibrarySpec drives prompt generation and validation, not rendering.
  Each platform writes its components natively" (section 2.6). So a Lua core
  needs: spec in, prompt out, parser, and a render table keyed by component
  name.
- Descriptions: "SHOULD say what the type does not: units, ranges, and when to
  use each enum member" (section 5.2). Props are positional. New props go at
  the end only (section 3.2).
- Streaming rules the parser must follow (`spec/language.md` section 4):
  complete statements are parsed once; the unfinished tail is closed implicitly
  each chunk; "No placeholders" (an unresolved reference is left out, not shown
  as a hole); queries and mutations wait until the stream ends; the host
  signals the end; "Streaming equals parsing".
- Error table: `unknown-component` drops the component. `missing-required`
  fills from the default or drops the component. `excess-args` drops the extra
  arguments but renders (language.md section 8.2).

## 4. thesysdev/openui: packages/react-email

Files: `packages/react-email/src/library.ts`, `src/components/*.tsx`.
- Email is a degraded surface (no script, no state). The library has 44
  components, all static: Template, Section, Columns, Heading, Text, Button
  (a link with `href`, not an action), Image, Divider, CodeBlock, Stats, and
  so on. Anything interactive is simply not declared.
- `emailAdditionalRules` steers the model: "Keep email designs clean and
  focused - avoid too many colors or fonts", "Always provide both subject and
  previewText". Component groups carry usage notes.
- No streaming concern: output is rendered once to HTML by
  `@react-email/render`.
- Lesson: "static only" is a legitimate library. Buttons become links and the
  state machinery is not declared.

## 5. newtonapple/pi-openui (terminal)

Files: `README.md`, `docs/design.md`, `docs/interaction.md`,
`src/lang/library.ts`, `src/blocks/charts.ts`, `src/pi/extension.ts`.

- 23 components. It owns its parser instead of using lang-core, because
  lang-core "silently drops mistyped children, reports them only in a side
  field" (`docs/design.md`, "Decisions worth remembering").
- **Errors go to the model.** `checkSource` validates arity, types, enums,
  limits, undefined names, cycles, and cross references. Any mistake throws
  with line numbers and the signatures involved; the model fixes it and tries
  again (`src/pi/extension.ts`, `execute`; README "What you get").
- **Hard limits at the door** (`LIMITS` in `src/lang/library.ts`): source
  100 KB, 1500 elements, depth 16, bars, points, table rows and columns,
  Choice options, and so on. The prompt reference ends with "Prefer far less:
  the reader sees one terminal screen." (line 845).
- **Reference on demand.** The tool has `reference=true`, and the guideline
  says to call it once before the first draw: "Never guess a signature"
  (`src/pi/extension.ts`, `promptGuidelines`).
- **Charts in cells.** The terminal is a grid of one glyph and one style per
  cell (`docs/design.md`). Bars use eighth blocks (`█▇▆...`) and fall back
  from vertical to horizontal bars when the width is too small
  (`src/blocks/charts.ts`, `barChart`). Pies use half blocks, curves and the
  map use braille (2x4 dots). Labels are truncated with an ellipsis to fit.
- **Small screens.** Pan rather than cut: wide blocks scroll under a pan bar.
  Rows of buttons and tabs wrap. A table squeezes only down to a minimum
  column width, then scrolls. A cut cell becomes tap-to-read-in-full
  (`docs/design.md`, "Small screens").
- **Interaction.** A Button without an action "sends its label to the
  assistant". A click arrives as the user's next message. A `Choice` only
  stages the answer; all answers go as ONE message when the user presses
  "Send answers". Every Choice has an "Other..." row that opens a text editor.
  Prompt guideline: ask all questions in one widget, then act on the answers.
  This batching is the same idea as `patch` above.
- **Notes.** The user pins a comment on a table cell or node, reviews a
  numbered message, then sends it. Nothing is sent without a read-through.
- **Streaming: none.** The widget is a tool call, drawn when complete.
  I found no streaming code in `src/pi/*.ts` or `src/lang/library.ts`
  (grep for "stream" hit only a comment about codemode).
- **Compatibility.** Sessions store the source and re-render on load. A
  "restore" mode cuts oversized values and ignores extras instead of failing
  (`docs/design.md`, "Compatibility").
- **Cost control.** Render cache, interned cells, routing budget in expansions
  (not time), so results do not depend on machine speed.

## 6. OverskillDev/openui-rails

Files: `docs/DESIGN.md`, `lib/openui/rails/starter_library.rb`,
`lib/openui/rails/progressive.rb`, `lib/openui/rails/helper.rb`,
`app/views/openui/components/*.erb`.

This is a full web surface, so it is less about degrading and more about
clean structure.
- One ERB partial per component. The library DSL names the partial
  (`renders: "openui/components/metric"`). Nothing the model writes can run
  code, select a template, or emit markup (DESIGN.md, Goals).
- A small starter library, on purpose: "layout, text, a table, key-value
  pairs, a callout and a chart. No forms, no actions, no raw HTML"
  (`starter_library.rb`). Eight components: Stack, Card, Text, Table, Col,
  KeyValue, Callout, Chart. Its prompt rules say: "Put the direct answer
  first", "Numbers in Col data and Chart series are plain numbers, not strings
  with units".
- Chart is inline SVG, bar/line/pie only, capped at 60 labels and 8 series,
  with a "No data" fallback (`helper.rb`, `openui_chart_svg`).
- Prompt output is byte-identical to the reference generator, checked by golden
  tests (DESIGN.md, "Prompt parity"). Conformance fixtures from the spec
  repository are the parser test suite. Reuse these fixtures for the Lua core.
- Streaming: `Progressive` diffs two consecutive renders and sends only the
  smallest changed nodes, keyed by stable ids `"#{mount}-#{statement}"`.
  Replacing by id is idempotent, so a lost fragment heals on the next one.
- Placeholders: the spec says none, but the gem has an option
  `placeholders: true` that draws `div.openui-pending` only in slots that can
  hold a component, never in scalar props (DESIGN.md, "Placeholders are an
  option").
- Limits: caps on bytes, pending tail, statements, depth, string length,
  elements. A cap records an error and stops; nothing raises on model input.
- Deferred: forms, binding, actions, queries (DESIGN.md, "Deferred"). The
  parser still classifies them so the prompt can grow without parser change.

## 7. open-wa/wa-automate-nodejs: packages/plugin-sdk/src/openui.ts

The strictest adapter, because a bad output becomes a real message to a person.
- Six components only: `TextMessage`, `Receipt`, `BookingCard`, `ReplyButtons`,
  `ChoiceList`, `Form`, wrapped in a root `Message`.
- `openUIPrompt(allowed)` builds a reduced library per call with
  `openwaLibrary.extend({ components: { remove: [...] } })` and sets
  `toolCalls: false, bindings: false, builtinFunctions: false`. Extra rules:
  "Return exactly one Message containing one allowed component. Use only
  literal data and component references." and "A card displays details; it
  does not create a booking".
- `compileOpenUI` rejects anything incomplete, with errors, unresolved or
  orphaned statements, queries, mutations, or state. It then re-validates the
  props with Zod: "Revalidate with Zod: OpenUI's renderer intentionally
  tolerates imperfect output."
- Header comment: "Accept complete, static messages only; partial streaming UI
  must never cause a send." So: no streaming at all.
- Mapping and degradation: Receipt becomes bold-label text lines, with
  `*_~` and backticks stripped from model text (`plain()`), because the
  WhatsApp format characters are in-band. Other components map to native
  interactive messages.
- Interaction result is plain text for the agent: `Selected button: X`,
  `Selected option: X`, `Form response:\n...` (`openUIResponseText`). It
  checks the id exists in the original content before it believes a reply.
- Canonical re-serialisation: `jsonToOpenUI` writes the validated props back
  as clean source, so what is stored is what was checked.

## 8. Patterns worth copying

1. **Cut the library, then say why in the prompt.** Use `extend`/`remove` and
   `additionalRules` with hard numbers. Every project does this.
2. **Data spec, not drawing.** The model writes `Chart(type, labels, values)`.
   The host chooses SVG, PNG, braille, or 1-bit pixels.
3. **Strict validation with an error loop** (pi-openui, wa-automate), on top of
   the lenient parser, with caps that clip instead of crash.
4. **One normalised interaction** `{actionId, value, patch}` and store
   `{source, state}` per screen. Batch inputs and submit once.
5. **Streaming = complete-line prefix, skip unchanged, debounce, best-effort,
   final replace.**
6. **Order the program in display order** (`root` first) so streaming reveals
   top to bottom.

## 9. Decision: full official library, skip what cannot be rendered

The decision (11 Dec 2026):

1. Use the full official OpenUI component library, unchanged. The same
   library and prompt work for every surface, as on OpenUI's other renderers.
2. Do not remove components with `library.extend({ components: { remove } })`.
3. The e-ink adapter skips any component or prop it cannot render, and keeps
   rendering the rest of the tree. The parser already drops unknown
   components by spec (`spec/language.md` section 8.2); the adapter does the
   same for known components it cannot show.

### Alternative considered and not chosen

Other constrained surfaces reduce the library: the channels package and the
WhatsApp adapter call `library.extend({ components: { remove: [...] } })`
(sections 2 and 7), and `spec/prompt.md` section 1 says a prompt "MUST NOT
teach features the target client does not support". That approach was not
chosen, because openui-lua keeps one library shared with the other surfaces.
The cost: the model may emit components the e-ink adapter skips.

### Kinds of content the e-ink adapter is likely to skip

| Kind | Why it does not fit e-ink | Evidence |
| --- | --- | --- |
| Colour-only meaning (colour props, series colours, colour variants) | Colour is 150 ppi on Kaleido 3, and colour refreshes are slower than black and white | `docs/eink/refresh-policy.md` |
| Animation, loading states, auto-refresh, hover and tooltip | Every repaint is a visible refresh | `docs/eink/refresh-policy.md` |
| Layout that hides content: tabs, carousels, accordions | A hidden tab costs a refresh to reveal (section 5, "Small screens") | section 5 |

### Platform rules in the prompt

Use `additionalRules` with hard numbers, as the channel adapters do
(section 2, "Keeping the model inside the surface"). Two rules carry over
unchanged from other projects:

- "Use plain text, not a widget, for a single value or a short answer"
  (pi-openui, section 5).
- "Return exactly one Message containing one allowed component. Use only
  literal data and component references." (wa-automate, section 7). Adapt the
  idea: name the one root the e-ink adapter expects.

The numbers for these rules (lines per screen, table size, chart points)
are not decided. See "To verify".

### Fallbacks in the e-ink adapter

For components the model still emits:

- **Unknown component or prop.** The parser drops it by spec
  (`spec/language.md` section 8.2). The adapter also records it, so a prompt
  bug is visible in development.
- **Over a cap.** Clip with an ellipsis. WhatsApp clips labels and keeps the
  first 3 buttons (section 2). pi-openui turns a cut cell into
  tap-to-read-in-full (section 5).
- **Pie chart.** Draw a sorted bar chart with percentages. Slack does the
  same for its fallback (`src/slack/charts.ts`).
- **Colour props.** Ignore them.
- **Chart drawing.** Keep a `ChartSpec` as the data type, the same shape the
  channels package uses (section 2, "Charts"). The model sends data, the host
  chooses how to draw it (section 8, pattern 2). pi-openui draws bars with
  eighth blocks and switches to horizontal bars when labels are long
  (section 5, "Charts in cells").
- **Strict check before drawing.** pi-openui and wa-automate re-validate
  and send line-numbered errors back to the model (sections 5 and 7). Whether
  the adapter does this is open; see "To verify".

### Interaction

- Store `{source, state}` per screen, as the channels `MessageStore` does.
- Batch inputs and submit once. This is the Teams and pi-openui "Send answers"
  model (sections 2 and 5).
- Return a short result text to the model that is checked against the
  original ids ("Selected option: X"), as wa-automate does (section 7).

## 10. Streaming on a slow-refresh screen

What the evidence supports:

1. **Parse as the text arrives, draw rarely.** Keep the channels pipeline:
   cut at the last newline, parse the complete statements, skip if the output
   is unchanged. A Slack or Discord debounce of 0.5 to 1.2 s comes from API
   limits (section 2, "Streaming"). On the Kobo the limit is the refresh
   time. See `docs/eink/refresh-policy.md` for the cited
   values.
2. **Draw by whole blocks.** Draw a block only after its statement is
   complete. Rails `Progressive` shows how to diff by stable statement id and
   change only the new nodes (section 6).
3. **Order the program in display order**, so new content appears below old
   content (section 8, pattern 6).
4. **No placeholders.** The spec forbids them (`spec/language.md` section 4,
   rule 5). Unresolved references are absent.
5. **Defer charts and tools until the end**, as channels does for chart
   uploads and Queries (section 2).
6. **Final render.** When the host signals the end, render the complete
   program once. If validation fails, keep the last good draw, as
   `render-error` says ("the last good render is kept").
7. **Short answers: do not stream.** pi-openui and wa-automate draw only when
   complete (sections 5 and 7).

## 11. Limits of this study, and what to verify

Not read: all of `src/core/engine.ts` (the interaction flow comes from
ARCHITECTURE.md and the types); the Teams and Telegram render functions;
whether the `createLibrary` prompt output for a `Page` root differs from the
reference.

### To verify

| Open point | Test that settles it |
| --- | --- |
| Time between streaming draws on the Kobo | Play a recorded model stream into the Lua renderer on the device. Time partial and full refreshes. |
| Numbers for the prompt rules (lines per screen, table rows and columns, chart points, label length) | Render sample screens on the device with the chosen font. Count what fits. |
| Whether diffing by stable statement id gives a useful partial refresh | Run the same stream with and without id diffing on the device. Compare refresh count and time. |
| Whether the adapter should send validation errors back to the model | Measure the extra model call time against the time of one bad screen on the device. |
| Whether the first page can be prepared in memory while the user reads the previous one | Time a page turn with a pre-built page on the device. |
| Which component names and props to remove | Read the official library declaration and compare each component with the table in section 9. |
