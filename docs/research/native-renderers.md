# Native OpenUI renderers: what to copy for the Lua host layer

Research date: 2026-12-11. All repos were shallow-cloned from GitHub
(`github.com/<owner>/<repo>`, as named below) and read only. No code from them was run.
Paths below are relative to each repository's root. Line counts come from `wc -l` on source files (tests, generated files
and JSON catalogs left out unless noted).

Folder names: `openui` (official), `mitrevski`, `titan-flutter`, `mtwichel-flutter`, `harmony`, `dotnet`.

## 1. Short answer

- Six of the seven implementations **port the parser** to the host language. Only **Harmony** calls the official JS
  parser (bundled with esbuild, run inside the app's JS engine).
- Every one of them treats the render tree as a **function of the full text so far**. The host passes the growing
  string plus an `isStreaming` flag. None of them sends patches to the host.
- Only the **official Swift and Kotlin** renderers keep **long-lived node objects** and tell the UI which single
  nodes changed. That is the pattern an e-ink host needs.
- Actions and state are always **callbacks out of the runtime**; two-way fields are written back through a store
  keyed by `$variable` or by form and field name.
- Unknown components draw nothing, or a small diagnostic once the stream ends.

## 2. Comparison table

| Impl | Parser | Host API shape | Streaming render | Component set | Unknown component | Renderer size |
|---|---|---|---|---|---|---|
| Official Swift (`openui/packages/swift-lang`) | Port of `lang-core` 1.3 | `OpenUIView(text, isStreaming:, state:)` plus env modifiers `.openUILibrary`, `.onOpenUIAction`, `.onOpenUIError` | Incremental parse, evaluate, then **reconcile into persistent `Node`s**, assign `content` only if changed | None built in. Library `intelligent-ui-swift`: 50 components | Node with no view draws `EmptyView`; error `unknown-component` reported | 5,471 (OpenUI target) + 6,470 (OpenUILang) + 1,665 (macros) |
| Official Kotlin (`openui/packages/kotlin-lang`) | Port (`openui-lang`) | `OpenUIView(source, isStreaming, library, state, tools, actions, onAction, onError, onStateUpdate)` | Same design as Swift | None built in. `intelligent-ui-kotlin`: same 50 | Same; also a `Placeholder` node kind | 5,702 (compose) + 8,158 (lang) |
| Mitrevski SwiftUI (`mitrevski`) | Port, tested against upstream fixtures | `OpenUIView(response:isStreaming:library:)` or `OpenUIRuntime` (`update(response:isStreaming:)`, `onAction`, `onStateUpdate`, `onError`) | Incremental parse; **whole evaluated root re-rendered**, SwiftUI diffs | 82 (chat lib 84 listed in README) | `OpenUIElementView` renders nothing | Rendering 1,156 + Components 3,289 + Lang 5,566 + Library 3,071 |
| titan Flutter (`titan-flutter`) | Port in pure Dart (`lib/src/core/lang.dart`) | `OpenUIRenderer(library, response, isStreaming, onAction, ...)` or `OpenUIController` (`push`, `finish`, `onAction` stream, `formState`) | Incremental parser returns **same node objects** for unchanged statements; renderer caches widget per node | 82 | `SizedBox.shrink()` | renderer.dart 2,949 + controller 319 + core 4,476 |
| mtwichel Flutter (`mtwichel-flutter`) | Port (`openui_core`) | `Renderer(library, componentRegistry, toolRegistry, response, isStreaming, onAction, ...)` | Re-parse and rebuild each update; keeps a "last good root" | 17 | Visible error placeholder | openui pkg 1,332 + components 1,858 + core ~4,900 |
| Harmony (`harmony`) | **Official JS `lang-core` 1.0.1** bundled | `OpenUiLanguageStream.append(chunk, complete)` feeds `OpenUiController.apply(change)`; `controller.subscribe`, `onAction` | Parser JSON to IR, validate, **skip apply if tree JSON is unchanged**, keep last valid tree | 23 (legacy) plus a mapped profile with upstream signatures | Rejected by catalog validation | ETS 2,277 + JS adapters 836 |
| .NET Blazor (`dotnet`) | Own C# implementation from a written spec (`spec/language.md`) | `<OpenUIProgram Program IsStreaming Tools OnHostEvent OnErrors StateBinding>` or `Chunks` stream | Session appended per chunk; **each Blazor component redraws only if its props differ by value** | Core has none. `Blazor.Mud` package: 63 drawn components plus 20 items | `UnknownContent` fragment, shown only after stream ends | Blazor 2,019 + Mud views 3,865 (Core 14,655) |

Sources for the table: see the sections below.

## 3. Per implementation

### 3.1 Official Swift: `openui/packages/swift-lang`

- **Parser.** A port. `README.md` line 3 area: "`OpenUILang` (the parser and headless runtime, a port of
  `@openuidev/lang-core` 1.3)". `Sources/OpenUILang/Provenance.swift` lists every deviation from lang-core.
  Each file names the lang-core file it ports in its first line (verified, e.g. `Parser+Stream.swift` line 1).
- **Streaming parser.** `Sources/OpenUILang/Parser+Stream.swift`: "Completed statements are parsed once, when a
  newline ends them at depth 0; anything the incremental scan does not model exactly falls back to batch parses."
  It has `push(chunk)`, `set(fullText)` and `finish()`.
- **Session.** `Sources/OpenUI/API/OpenUISession.swift` `update(source:isStreaming:)`: if the new text starts with
  the old text, append only the delta, otherwise `replace` (new parser, keep state and query results).
- **One refresh path.** `Sources/OpenUI/Runtime/Session+Refresh.swift` header: "parse -> initialize the store ->
  evaluate the root -> reconcile the tree -> queries -> errors". Every trigger (text, edit, action, query result)
  runs inside `transaction { }`; only the outermost one refreshes, once.
- **Reconcile, the key pattern.** `Sources/OpenUI/Runtime/NodeTree.swift`: "a node is reused while its prop,
  position path in that prop and type stay; its content is assigned only when it differs, so SwiftUI reruns only
  the views that changed." The code: `if node.content != content { node.content = content }` (end of `update`).
  An identity skip (`node.element === element`) reuses a whole unchanged subtree. A node's key is
  `ChildKey(prop, path:[Int], type)` in `Runtime/Node.swift`.
- **Node data.** `Runtime/Node.swift`: `NodeContent { names, props: [PropContent], objectSlots }`, where
  `PropContent` is `.absent | .data(value) | .slot([[SlotEntry]])` and `SlotEntry` is
  `.scalar | .child(Node) | .other`. Equality of `NodeContent` is the redraw gate.
- **Registering components.** Macro `@OpenUIComponent struct FlightCard: View` turns stored properties into prompt
  props (README "Components and props"). `OpenUILibrary(root:components:)`; `.extend` to add more. Four kinds:
  component, model (data-only part), inline object, union.
- **Receiving the tree.** The host does not receive a tree. `NodeHost.swift` hands each view an
  `OpenUIComponentContext` that reads its own node.
- **Updates while streaming.** Host passes whole text each time (README "Streaming"). While streaming, controls are
  disabled, queries wait, errors are held back (`blocked` is `isStreaming` in `Session+Refresh.swift`).
- **Actions.** `Runtime/Actions.swift` `press(...)`: validates the form first when asked, then runs the plan's
  steps in order (`@Run` query or mutation, `@ToAssistant`, `@OpenUrl`, custom). Host handler gets
  `.continueConversation | .openURL | .custom`; each carries `formName` and `formState` (README "Actions").
  Typed handlers: `.onOpenUIAction(CopyToClipboard.self) { ... }`.
- **State.** `OpenUIState` is a saved JSON of `$variables` and form fields (README "State"). `Runtime/StateStore.swift`:
  one `VersionCell` per key; a view that read key `k` is invalidated only when `k` changes.
- **Two-way binding.** `@OpenUIBinding var count: Int`; the model passes `$passengers`, writes go to the store
  (README "Two-way values").
- **Forms.** `OpenUIFormField(name, value:, rules:)`, `OpenUIForm(name)`; rules `required, email, url, numeric,
  min, max, minLength, maxLength, pattern`. `form.submit(label, action)` validates registered fields first.
- **Observer hook.** `API/OpenUIRenderObserver.swift`: `didRender / didMount / didUnmount` per node, plus layout
  reports with frames. Marked internal and test-only. Useful idea for an e-ink dirty tracker.
- **Size.** 5,471 lines in `Sources/OpenUI` (API, Runtime, Views), 6,470 in `Sources/OpenUILang`, 1,665 in
  `Sources/OpenUIMacros`.

### 3.2 Official Swift library: `openui/packages/libraries/intelligent-ui-swift`

- `README.md`: "50 components in six groups (Layout, Text, Inputs, Media and data, Play, Drawing) with root `Col`,
  and 59 `@functions`". YouTube and HtmlView are left out because they need a web view.
- From `Sources/OpenUIIntelligentUI/IntelligentUI.swift`:
  - Layout: Col, Row, Box, Grid, Card, Carousel, Popover, Divider, Spacer.
  - Text: Title, Text, Caption, Label, Badge, Link, List, ListItem, Markdown, Quote, Code, Math.
  - Inputs: Button, IconButton, Pressable, Input, TextArea, Select, SegmentedControl, Slider, Checkbox,
    RadioGroup, DatePicker, Timer, Form.
  - Media and data: Image, Icon, Table, Chart.
  - Play: Flashcard, Celebration.
  - Drawing: Svg, G, Circle, Ellipse, Rect, Line, Path, Polyline, Polygon, SvgText.
- Notes in that file give the prompt text for colors and sizes (for example "gap and padding count 4px steps").
- Size: 16,752 lines of Swift (charts, SVG, date parsing and Lucide icon drawing take most of it).
  Kotlin twin `intelligent-ui-kotlin`: 12,849 lines, same component list (`IntelligentUI.kt`).

### 3.3 Official Kotlin: `openui/packages/kotlin-lang`

- Same design as Swift, same version 1.3.0. `openui-lang/src/main/kotlin/Parser.kt` header comments cite lang-core
  files; `ParserStream.kt` is the stream port. `README.md` says `openui-lang` is "the parser ... (Kotlin standard
  library only)".
- Entry: `api/OpenUIView.kt` `OpenUIView(source, isStreaming, library, modifier, state, tools, actions, onAction,
  onError, onStateUpdate, content)`. It does `SideEffect { session.update(source, isStreaming) }`.
- Component registration: KSP annotation processor turns `@OpenUIComponent @Composable fun FlightCard(...)` into a
  generated `FlightCardComponent` (README "Example"). So the host never writes a registry by hand.
- Node tree: `runtime/NodeTree.kt` ("A subtree whose element is the same instance as last time ... is skipped, with
  its entry count and limit errors replayed"). `runtime/Node.kt` has `NodeKind { View, Part, Placeholder }`.
  `view/NodeHost.kt` is the single composable every node goes through.
- `RenderCountTest.kt`: a test that the number of component renders equals the number of content runs when props
  change. That is a ready-made idea for a test of "only changed regions redraw".
- Size: 5,702 lines compose runtime, 8,158 lines `openui-lang`, plus KSP processor.

### 3.4 Mitrevski SwiftUI: `mitrevski`

- Parser: "a Swift implementation of the spec ... ported from `@openuidev/lang-core` and tested against it"
  (`README.md`). Conformance fixtures in `OpenUITests/Fixtures`; README claims identical results for 106 programs
  (claim from README, not re-checked).
- API: `OpenUI/Rendering/OpenUIView.swift`; `OpenUI/Lang/Runtime/OpenUIRuntime.swift` (`update(response:isStreaming:)`
  calls `streamParser.set(response)`, then `initializeStoreIfNeeded`, `runQueryEffects`, `recompute`, `collectErrors`).
- Rendering: `OpenUIRuntimeView` draws `runtime.root` (an evaluated `ElementNode`). `OpenUIElementView` looks up
  `runtime.library.component(named:)?.renderer` and calls it with a `ComponentContext`. No persistent node objects:
  the whole evaluated tree is rebuilt per update and SwiftUI diffs it.
- Registering: `ComponentDefinition(schema) { context in ... }` with a schema DSL (`ComponentSchema("TripCard",
  props: [.required("title", .string)])`), and `library.replacingRenderer(for:)` to swap one renderer.
- Props access: `ComponentProps` helpers `string`, `text`, `number`, `bool`, `array`, `elements`
  (`Rendering/ComponentContext.swift`), with JavaScript-like coercions.
- Actions: `runtime.onAction` gets only conversation and URL actions; `@Run`, `@Set`, `@Reset` and form
  validation are handled inside (README "Chats").
- Components: names in `Components/OpenUILibraries.swift`: CardHeader, TextContent, MarkDownRenderer, Callout,
  TextCallout, Image, ImageBlock, ImageGallery, CodeBlock, Separator, InlineHeader, Label, Table, EditableTable,
  BarChart, LineChart, AreaChart, HorizontalBarChart, RadarChart, PieChart, RadialChart, SingleStackedBarChart,
  ScatterChart, Form, FormControl, Input, TextArea, Select, DatePicker, Slider, CheckBoxGroup, SwitchGroup,
  RadioGroup, Chips, OptionCards, Button, Buttons, IconButton, Tabs, Accordion, Steps, Carousel, TagBlock, Tag,
  Icon, EntityList, ListBlock, Text, BoldText, IconText, ImageText, ImageTextLarge, MetricIndicatorInline,
  MetricIndicatorWithStrikethrough, SnippetCardBlock, OverviewCardBlock, ContextCardBlock, CompositeCardBlock,
  VisualCardBlock, Card, FollowUpBlock, SectionBlock (chat) and Card, Stack, Modal (standard). These are the
  `react-ui` libraries, not the `intelligent-ui` library.
- Unknown: `OpenUIElementView` has no else branch, so nothing is drawn (line "Unknown and data-only components
  render nothing").

### 3.5 titan Flutter: `titan-flutter`

- Parser: pure Dart port in `lib/src/core/lang.dart` (3,226 lines). README: "A pure-Dart Flutter renderer for
  OpenUI Lang 1.2.0".
- API: `OpenUIRenderer(library:, response:, isStreaming:, onAction:, onStateUpdate:, initialState:, toolProvider:,
  registry:, controller:)`. Controller mode (`runtime/controller.dart`): `push(chunk)`, `finish()`,
  `Stream<ActionEvent> onAction`, `onError`, `formState`, `queryData`. The controller is a `ChangeNotifier`.
- Custom components: `ComponentRegistry.withBuilder(name, (context, node, renderChild) => Widget)`
  (`core/registry.dart`). `renderChild` lets a host component render its children through the same pipeline.
- Streaming and patching: `runtime/renderer.dart` lines ~158-172 explain it. The incremental parser "returns the
  same ElementNode objects for unchanged statements", so `_buildCache: Map<ElementNode, Widget>` returns the
  identical widget and Flutter skips the subtree. A subtree is not cached if it read form state or ran a custom
  builder. Cache clears at 1000 entries. Host contract: never mutate state values in place, because change
  detection is by identity.
- Forms: README: "Form edits still re-parse fully".
- Components (README, 82): Layout 11, Content 16, Data 21, Forms 19, Actions 3, Lists 2, Composite cards 10. Same
  `react-ui` set as Mitrevski.
- Unknown: comment at `renderer.dart` ~643: "Unknown names ... render empty, never a crash".
- Size: renderer 2,949; controller 319; theme 111; widgets 691; charts ~2,700; core 4,476.

### 3.6 mtwichel Flutter: `mtwichel-flutter`

- Parser: port in `packages/openui_core` (`parser/`, `streaming.dart`). Not syntax-compatible: its own
  `docs/canonical-comparison.md` lists gaps (named `$var = @Query(...)` instead of `Query(...)`, fewer builtins,
  17 components against the canonical set). Treat it as a lesson, not a model to copy.
- API: `Renderer(library, componentRegistry, toolRegistry, response, isStreaming, onAction, onContinueConversation,
  onStateUpdate, initialState, onError, rootName)`. Three registries: `LibraryDefinition` (schemas),
  `ComponentRegistry` (`Widget Function(EvalContext, props, renderNode, statementId)`), `ToolRegistry`.
- Streaming: `renderer.dart` `_runPipeline` calls `_parser.set(response)` each update, then `setState`. It keeps
  `_lastGoodRoot`: "Mid-stream, autoClose patches the pending tail differently on every chunk ... prefer the
  cached root over a degraded new parse so the visible tree doesn't flicker". Reset when new text is not a
  continuation of old text.
- Components (17, `openui_components/lib/src/openui_library.dart`): Stack, Card, CardHeader, Separator, Callout,
  TextContent, Markdown, Image, Input, Select, Button, Table, Col, Tabs, TabItem, BarChart, LineChart.
- Unknown: `_renderComp` returns an error placeholder (`UnknownComponentError`, or `MissingRendererError` when the
  library knows it but no renderer is registered).
- Size: `openui` package 1,332; components 1,858; core ~4,900.

### 3.7 Harmony ArkUI: `harmony`

- Parser: **calls the official JS parser.** `tools/build-lang.mjs` bundles `@openuidev/lang-core` with esbuild into
  `openui/src/main/ets/generated/OpenUiLangRuntime.js`; `provenance.json` records version 1.0.1 and a SHA-256.
  `tools/lang/runtime-entry.mjs` header: "The parser and action evaluator below are the upstream implementation".
  The JS engine boundary is `createLanguageSession().push(chunk, complete)` returning a JSON string
  (`openui/src/main/ets/lang/OpenUiLanguage.ets`).
- Host API: `OpenUiLanguageStream(controller, surfaceId).append(chunk, complete)`. It parses, validates with
  `OpenUiCatalog.validateTree`, and calls `controller.apply({kind:'components', components, replace:true})` only
  when `JSON.stringify(components)` differs from the last tree (`lastTree`). On a bad streaming tree it keeps the
  last valid one ("A syntactically materialized streaming node can still be missing a required native prop. Keep
  the last valid tree until this node fills.").
- Controller: `core/OpenUiController.ets` is "format-neutral state owner. Input-language adapters call apply();
  rendering is external." It has `subscribe(listener)`, revisions, field state and `onAction(receipt)`.
- Streaming and patching: `docs/architecture.md`: "Complete program replacement remounts; compatible mapped-state
  patches retain the native manager and surviving nodes." Field edits do not bump the document revision and are
  pushed to native controls without remounting, so keyboard focus survives.
- Actions: `docs/architecture.md` "Legacy Submit is a validated receipt": the controller checks surface, revision
  and static action, validates current fields, then calls the host with a receipt. Business logic stays in the host.
  Model-written form payloads are never trusted.
- Catalog (`tools/lang/library.mjs`, 23): Stack, Row, Card, Text, Option, Facts, Status, Details, Button, Form,
  TextInput, TextArea, Search, Checkbox, Toggle, Select, RadioGroup, Slider, DatePicker, TimePicker, Image, List,
  Dialog. Actions: Choose, Submit. A second "mapped" profile (`tools/lang/mapped-registry.mjs`) uses upstream
  signatures for Input, TextArea, CheckBoxGroup, Buttons, Form, RadioGroup, SwitchGroup (docs/architecture.md).
  Query and Mutation are out of scope.
- Size: ETS 2,277 lines (core 767, lang 216, render 1,294); JS adapters 836. Native drawing comes from the
  third-party AGenUI library (LGPL; `third_party/agenui`).
- Lesson: the catalog is **small on purpose** and the prompt is generated from it, so the model cannot ask for
  what the host cannot draw.

### 3.8 .NET Blazor: `dotnet`

- Parser: own C# implementation "from its specification" (`README.md`, `spec/language.md`). Not a line-by-line
  port. `OpenUI.Lang.Core` is 14,655 lines.
- Layers (README "Drawing it in Blazor"): Core (language, no UI), `OpenUI.Lang.Blazor` (renderer and seam, "no
  components of its own and references no UI library"), a component package (`OpenUI.Lang.Blazor.Mud`).
- Registering: one `LibraryDefinition` class lists groups, component names, props with types, and the view type:
  `new("Heading", "A heading.", typeof(HeadingView), [new("text", TypeShape.String){Required=true}])`. "This one
  class is the parser's library and the system prompt too." Startup validation: `FindProblems()` and `MissingViews`.
- Views: inherit `OpenUIComponent`; helpers `Text("x")`, `Number`, `Flag`, `Items`, `Value("children")`,
  `Input(name)`, `Write(name, v)`, `RunAsync("onPress", label)`.
- Streaming: `ProgramFeed.cs` (47 lines): if the text extends the old text, `session.Append(delta)`; otherwise
  `session.BeginStream()` and append everything. Keeps state across both. `EndStream()` when done.
- Patching: README: "A view draws again only when its props differ by value from the last ones it drew, when the
  stream ends, when a form field it shows is written from elsewhere, or when the host calls `Context.Refresh()`."
  Code: `OpenUIComponent.cs` ~149 compares `((OuiValue)Node).Equals(other.Node)`.
- Error isolation: `OpenUINode.cs` is an error boundary per node; a failing view shows `FailedContent` and the
  session gets `ReportRenderError`.
- Unknown: `UnknownContent` fragment, shown only after the stream ends ("A half-written name is unknown too, so
  this waits for the stream to end").
- Actions out: `OnHostEvent` for `@ToAssistant`, `@OpenUrl`, custom; `OnErrors`; `StateBinding` (`IOpenUIStateBinding`)
  to mirror `$variables` to an outside store. Edit mode: `session.ApplyEdit(patch)`.
- Components: Mud package, 63 views plus 20 items (README claim). The same `react-ui` general set as the Flutter port.
- Size: 2,019 (Blazor) + 3,865 (Mud views).

## 4. Answers to the specific questions

**Port or call the JS parser?** Port: official Swift and Kotlin, Mitrevski, both Flutter, .NET. JS call: Harmony only.
For us the Lua core is a port, so the Swift file layout (`Provenance.swift`, one lang-core file per port file, a list
of deviations) is the most useful template. `Sources/OpenUILang/Provenance.swift` lists 8+ numbered deviations.

**Host API shape.** Three styles:
1. Declarative view with props: `View(text, isStreaming, library, callbacks)` (Swift, Kotlin, Flutter, Blazor).
2. Runtime object the host owns, one per message: `runtime.update(text, streaming)`, `onAction`, `onStateUpdate`
   (Mitrevski `OpenUIRuntime`, titan `OpenUIController`).
3. Controller plus adapter with `apply(change)` and `subscribe` (Harmony).
Style 2 fits Lua. Style 3 gives the cleanest "what changed" story.

**Render while streaming.** Whole tree re-derived from text in all of them. They differ in what the UI layer sees:

| Strategy | Who |
|---|---|
| Persistent node objects, content equality gate, UI redraws only changed nodes | Official Swift, Kotlin |
| Same element objects for unchanged statements, cache widget by object identity | titan Flutter |
| Per-component props equality, `ShouldRender`-style | Blazor |
| Skip apply if serialized tree unchanged, last valid tree kept | Harmony |
| Re-render whole root, rely on framework diff | Mitrevski, mtwichel |

None diffs at statement level in the host. Statement-level reuse lives in the parser (completed statements are
parsed once).

**Actions, state, binding, forms.** All use the same flow: control calls `press(...)` or `write(...)`; runtime
validates the enclosing form; runs `@Set`, `@Reset`, `@Run` itself; passes only `@ToAssistant`, `@OpenUrl` and
custom steps to the host, with form name and form state attached. State is a map keyed by `$name` or by form and
field name, saved as JSON and restorable. Two-way props are marked in the schema (`@OpenUIBinding` in Swift,
`PropAccess.ReadWrite` in .NET, `reactive()` in mtwichel).

**Unknown components.** Draw nothing and report `unknown-component` (official, Mitrevski, titan); show a
diagnostic (mtwichel, Blazor after stream end); refuse at validation (Harmony). Blazor's "wait until the stream
ends" is the right call for e-ink, because half-typed names look unknown.

## 5. Patterns worth copying

1. **Stable node identity plus a content-equality gate** (official Swift `NodeTree.swift`). Key a node by
   `(parent, prop, index path, type)`. Rebuild a node's content table each pass, compare with the old one, and mark
   the node changed only if they differ. This gives per-node dirty flags with no extra cost.
2. **One refresh path in a transaction** (`Session+Refresh.swift`). Many triggers, one refresh: parse, init store,
   evaluate, reconcile, queries, errors. Batches chunks and taps into one repaint.
3. **Hold back what is not ready.** Controls disabled and queries and errors deferred while streaming (official);
   last valid tree (Harmony, mtwichel); unknown-component notice only after stream end (Blazor).
4. **Per-key change cells for state** (`StateStore.swift`): a node depends on the keys it read; a write to key `k`
   marks only readers of `k`. For e-ink: typing in one field repaints one field.
5. **Schema is the single source** (Blazor `LibraryDefinition`, official macros and KSP): one declaration gives the
   parser library, the prompt and the host registry, plus a startup check for missing views.
6. **Test render counts** (Kotlin `RenderCountTest.kt`): assert how many times each component drew.

## 6. Recommended host API for the Lua core

Design goals: no drawing in the core; the host gets a changeset it can turn into dirty rectangles; one repaint per
batch; works the same on a desktop test harness. All names below are a proposal, not taken from any repo.

### 6.1 Calls

```lua
local openui = require("openui")

local lib = openui.library{
  root = "Col",
  components = {
    -- one declaration drives the parser, the prompt and the host registry
    Text   = { props = { {"text","string",required=true}, {"size","string"} }, doc = "A paragraph." },
    Button = { props = { {"label","string",required=true}, {"action","action"} } },
    Input  = { props = { {"value","string",rw=true}, {"name","string"}, {"rules","object"} } },
    Col    = { props = { {"children","node[]"} } },
  },
}
lib:prompt()          -- string for the model
lib:spec()            -- LibrarySpec table, same shape as upstream

local s = openui.session{
  library = lib,
  state   = saved_state,          -- optional; table from s:state()
  tools   = { find_flights = function(args, done) done(nil, result) end },  -- async by callback
  on_action = function(ev) end,   -- see 6.4
  on_state  = function(snapshot) end,
  on_error  = function(errors) end,
}

local changes = s:update(text_so_far, is_streaming)  -- returns a Changeset, never draws
```

`update` takes the full text, like every renderer above. The core checks "starts with old text", appends the
delta if so, and otherwise reparses while keeping state (official Swift `update`/`replace`).

### 6.2 Nodes

```lua
node = {
  id        = 17,            -- unique per session, never reused
  type      = "Button",
  kind      = "view",        -- "view" | "part" (data-only child, parent draws it) 
  props     = { label = "Book", action = <ActionPlan> },   -- evaluated, read-only
  slots     = { children = { node, node, "plain text" } }, -- ordered; scalars stay as strings or numbers
  rev       = 3,             -- bumps only when props or slots content changed
  pending   = false,         -- true while the node comes from the unfinished last statement
  parent    = node_or_nil,
}
s:root()        --> node or nil
s:node(id)      --> node or nil
```

Node tables are long-lived. The core keeps a node while its key `(parent id, prop, index path, type)` stays, the
rule from `NodeTree.swift`. Props are replaced (new table) when content differs and left alone when equal, so the
host can compare table identity cheaply.

### 6.3 Changeset (what the e-ink host uses)

```lua
changes = {
  rev     = 42,                      -- session revision after this update
  added   = { id, ... },             -- new nodes, parents before children
  removed = { id, ... },             -- node ids gone (host drops widgets)
  changed = { id, ... },             -- content rev bumped (props or slots differ)
  moved   = { id, ... },             -- same node, new position in parent's slot
  stable  = true|false,              -- false while is_streaming; see below
}
s:take_changes()  -- same table, for hosts that call update from one place and paint from another
```

Host loop for e-ink:

1. On each chunk call `s:update(...)`. Merge each returned changeset into a pending set (`ids -> reason`).
2. A timer (for example every 600 ms while streaming, immediately on a tap) calls `paint(pending)` and clears it.
3. `paint` for each dirty id: re-measure the widget, take `old_rect` union `new_rect`, and add its parent's rect if
   its size changed (siblings below it moved). Hand the merged rectangles to the refresh call, using a fast partial
   mode for text and a full-quality mode when streaming ends.
4. Skip `pending = true` nodes, or draw them as a flat grey box, so half-written text does not cause ghosting.
   (Our own idea, based on Harmony's last-valid-tree and Blazor's wait-for-end rule.)

### 6.4 Actions, state, forms

```lua
-- Control to core (host calls these on stylus tap or keyboard commit)
s:press(node_id, { label = "Book" })          -- runs the node's action plan
s:write(node_id, "value", "a@b.c")            -- two-way prop or form field; marks readers dirty
s:set_focus(node_id, true|false)              -- focus clears error, blur validates (react-ui rule)
s:validate_form(form_name) --> ok, errors

-- Core to host (callbacks given to openui.session)
on_action = function(ev)
  -- ev = { type = "continue" | "open_url" | "custom",
  --        message = "...", url = "...", name = "...", params = {...},
  --        form_name = "...", form_state = {...} }
end
on_state(snapshot)   -- table of "$var" and form fields, JSON-safe; save it as-is
on_error(list)       -- { {source="parser", code="unknown-component", message=..., hint=...} }

s:state()            -- snapshot now
s:field(node_id)     --> { value=, error=, enabled= }   -- enabled=false while streaming
```

`@Set`, `@Reset`, `@Run` run inside the core. Only conversation, URL and custom steps reach `on_action`, as in
Mitrevski and the official runtimes. Writes mark every node that read that key as `changed`, using per-key read
sets like `StateStore.swift`. Form errors are shown through `field(node_id).error` and also count as a change.

### 6.5 Registering host renderers (thin host layer)

```lua
host = openui.host{
  components = {
    Text = {
      measure = function(node, width) return w, h end,
      paint   = function(node, rect, canvas) end,
      -- optional; if absent, core treats it as pure container
      on_tap  = function(node, x, y) s:press(node.id, {}) end,
    },
  },
  unknown = function(node) return nil end,   -- default: draw nothing, report after stream end only
}
host:attach(s)               -- subscribes to changesets, owns widget table keyed by node id
host:flush(refresh_fn)       -- measure dirty widgets, compute rects, call refresh_fn(rects)
```

`host` is optional sugar. The core must not need it, so a Lua unit test can run the whole thing headless and
assert on changesets (like Kotlin's `RenderCountTest`).

### 6.6 What to leave out of v1

- No diff at statement level in the host; the parser already reuses finished statements.
- No JS engine. Port `lang-core`, keep a `PROVENANCE` file listing each deviation, as `Provenance.swift` does.
- No animation or hover. Use the refresh batch timer instead.

## 7. Not checked

- I did not run any code, so claims about tests and conformance (106 programs, 59 functions) are the READMEs' own.
- Harmony: I did not locate how the bundled JS runs inside the ArkTS app (engine host code).
- titan and mtwichel: I did not read how forms write state back in detail; only the controller and renderer headers.
- Kotlin library component list is taken from the file header, which matches the Swift list; I did not diff names.
- One step that would settle the biggest open question (does the Swift `OpenUIView` redraw only the changed node in
  practice): read `Tests/` for a render-count test in `swift-lang` and `kotlin-lang/.../RenderCountTest.kt`
  (the Kotlin one exists and I read its header; I did not find a Swift twin in the tree listing).

## To verify

| Open point | Test that settles it |
| --- | --- |
| Why the Swift host does not receive the tree | Read `NodeHost.swift` and the SwiftUI README for a stated reason. |
| Whether a rebuilt tree is costly where the host cannot diff | Time a rebuild of the fixture programs in LuaJIT on the Kobo. |
| How Harmony runs the bundled JS | Read the ArkTS engine host code in `harmony`. |
| Whether `moved` is needed in the changeset | Replay the fixtures that reorder children and check whether `changed` alone is enough for the host. |
