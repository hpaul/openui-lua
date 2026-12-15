# Handoff notes

Read this first when you start a new session. State as of 11 Dec 2026.

## Contest

- Burn The Chat, a buildathon by OpenUI: https://www.burnthechat.com
- Entries open 8 Dec 2026 and close 20 Dec 2026. Voting closes 21 Dec. Winners are announced 22 Dec.
- Target track: Renderer ("make OpenUI render somewhere it doesn't run yet"). It is judged on 1) spec coverage, 2) streaming quality, 3) the code.
- Prizes:

| Track | Prize |
| --- | --- |
| Renderer (our target) | Mac Studio M5 Max |
| Application | 14" MacBook Pro M5 Max |
| Wildcard | Apple Vision Pro M5 |
| Top of the public leaderboard (votes) | PS5 Pro |

- An entry needs a name with one line, the track, a repo or package link, and a demo video of about 1 minute. Renderer entries also need install steps. Post publicly on X or LinkedIn and tag @openuidev.
- The FAQ says the demo video must show OpenUI running live on the real surface. So the emulator is for development, and the real Kobo is for recording.
- Checked on 11 Dec 2026: the OpenUI integrations page (https://www.openui.com/docs/integrations) lists no Lua renderer. Existing renderers include React, Vue, Svelte, Angular, SwiftUI, Jetpack Compose, Flutter, HarmonyOS, Blazor, Elixir/LiveView, Rails, Rust (`openui-lang` crate and `openui-rs`), .NET, chat channels, a terminal renderer (`pi-openui`) and Handsontable spreadsheets.
- The Elixir and Rust ports mention a 1.0 conformance suite (fixtures) in the OpenUI repo, github.com/thesysdev/openui. Use it to measure spec coverage.
- Reference ports to read: the zero-dependency Elixir parser (github.com/boxxxie/openui_lang) and the Rust crate (github.com/wenod/openui-lang).

## Device

- Bundle: Kobo Libra Colour with Kobo Stylus 2, 299.99 EUR at Fnac Madeira. It was in stock for pickup on 11 Dec 2026. The user plans to buy it on 12 Dec 2026.
- Screen: 1264x1680. Black and white is 300 ppi. Colour is 150 ppi (Kaleido 3).
- The firmware version is unknown until the device is in hand.
  - 4.x: KOReader installs through NickelMenu. This is the easy case.
  - 5.x: NickelMenu does not load. KOReader has a separate kobov5 build, started through KFMon. A community downgrade to 4.x exists.
  - Do not log in or update the device before you check the version.
- Fnac accepts returns within 14 days only with the original box and no signs of use.
- KOReader 2026.07 added stylus support, including SDL pen events in the desktop emulator.
- `pencil.koplugin` (github.com/mysticknits/pencil.koplugin) reads the Kobo Stylus 2 on the Libra Colour. It has an emulator mode. Use it as the reference for pen input.

## Prior art

Many "handwrite, the AI answers on the page" projects exist: Riddle and its ports, ghostwriter, Muse, Inka, Pen Pal, PaperAgent, inkling and Inkwell. None of them uses OpenUI, and none runs on a Kobo. PaperAgent draws tables and charts as ink, but they are not interactive.

What sets this project apart: OpenUI components that you use with the pen. You tick, circle, strike through or write into a field. The pen action goes back to the model as an OpenUI event.

## Development environment

The emulator tooling, the KOReader build and the lessons from it are in `tools/koreader-emulator/README.md`. Run it with `tools/koreader-emulator/run.sh`. For now the model (Claude) is called from the Mac and drives the emulator.

## Research

- `docs/research/constrained-surfaces.md`: how other OpenUI renderers degrade on small surfaces, and the e-ink library decision.
- `docs/research/native-renderers.md`: what to copy from the SwiftUI, Compose, Flutter, HarmonyOS and .NET renderers.
- `docs/research/ports-rust-elixir-dotnet.md`: the Rust, Elixir and .NET ports of the parser.
- `docs/research/reference-lang-core.md`: study of the reference `lang-core` and its conformance runner.
- `docs/eink/refresh-policy.md`: e-ink refresh policy for the Kobo Libra Colour, with the tests still to run on the device.
- `docs/eink/yous-dev-eink-agent.md`: what an existing e-ink AI agent (Pockit) teaches us.

## Plan

There are 9 days to the 20 Dec deadline. Build the smallest complete entry first.

1. Days 1-3: pure-Lua streaming parser and evaluator that pass the OpenUI 1.0 conformance suite. Port it from the Elixir or Rust implementation. Keep it Lua 5.1 / LuaJIT compatible and free of dependencies.
2. Days 4-5: KOReader renderer (the main part). Map OpenUI components to e-ink widgets. Draw the stream block by block, so the e-ink refresh looks deliberate. Send pen gestures back as OpenUI events. Record on the real Kobo.
3. Day 6: next host after KOReader: to be decided.
4. Days 8-9: montage video, one-line installs, the post.

If time runs out after step 2, that is still a complete Renderer entry.

## Decisions (11 Dec 2026)

- Ground the port in OpenUI's other surfaces: port the reference `lang-core` design, test with the 1.0 conformance suite, shape the host API like the official SwiftUI and Jetpack Compose renderers. Research notes are in `docs/research/`.
- Port the parser to Lua; do not call OpenUI's JavaScript parser. Keep one provenance file that lists every place the Lua port differs from the reference, like `swift-lang/Sources/OpenUILang/Provenance.swift` does.
- Three layers: `core/` (parser and interpreter, surface-agnostic, returns a program tree plus changesets), an e-ink adapter (look, refresh policy, pen input, pages; reusable by any e-ink host), and `hosts/koreader/` (draws with KOReader widgets, reads the Kobo pen).
- Component library: the full official OpenUI library, unchanged; nothing is removed with `library.extend`. The e-ink adapter skips any component or prop it cannot render and renders the rest (see `docs/research/constrained-surfaces.md` section 9).
- Dev tooling lives in `tools/` and never ships in the library or a host package.
- openui-lua is a general pure-Lua OpenUI library. It is not tied to any host or editor. KOReader is the first host.
- A Neovim OpenUI plugin with its own Lua core already exists: github.com/Xuefeng-Zhu/openui-nvim (MIT, created 11 Dec 2026; its README claims 59/59 Level 1 and 12/12 Level 2). It does not change our direction. We may borrow ideas, with credit.
- License: MIT.
- No git commits until the base is built and well tested. Then one commit, or at most two.
- For now the model (Claude) is called from the Mac and drives the emulator.
- 15 Dec 2026: the bridge moved from `tools/bridge/` to `bridge/` and ships as the npm package `openui-kobo` (the repository root); an MCP client starts it over stdio, and `openui-kobo install` replaces `tools/kobo/install.sh`.

## Open decisions

- Final project name.
- Which further hosts. Neovim is already covered by openui-nvim.
