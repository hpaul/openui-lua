# KOReader emulator tooling

Development tooling only. It never ships in the library or in a host package.

It runs the KOReader desktop emulator on a Mac, set up as a Kobo Libra Colour (1264x1680). Use it to develop the KOReader host. Record the final demo on the real Kobo, because the OpenUI contest requires the real surface.

| Path | Purpose |
| --- | --- |
| `run.sh` | Links the OpenUI plugin and the patches into the emulator, then starts it. |
| `patches/` | KOReader user patches for the emulator. |
| `scenarios/` | Scripted sessions with the plugin: pen strokes, taps, screenshots. |
| `scenario.sh` | Plays a scenario without a window, with a private bridge and a stand-in Claude. |
| `demo/` | The old demo (`hand.lua`), replaced by the plugin; it goes once the user confirms its deletion. |

## KOReader build

KOReader v2026.07.1 is built from source in `.local/koreader` (git-ignored, about 1.9 GB). No ready-made macOS app exists.

`run.sh` starts the built emulator directly with `./luajit reader.lua`. It does not run `./kodev` first. So the build folder can move. The binaries use relative paths. Only a rebuild needs the original CMake cache.

To rebuild:

1. Install the Homebrew packages: `automake binutils findutils gnu-getopt meson nasm util-linux wget`.
2. Add the GNU-tools PATH from KOReader's `doc/Building.md`.
3. Delete the CMake cache in the build folder.
4. Run `./kodev build` in `.local/koreader`.

## Run

```bash
tools/koreader-emulator/run.sh
```

`run.sh` is the source of truth for the environment variables. Read its header and the patch headers. The main ones:

| Variable | Effect |
| --- | --- |
| `KOREADER_DIR` | KOReader checkout with a built emulator. Default: `.local/koreader`. |
| `OPENUI_APP` | The plugin app shown at start: `paper` (default), `canvas` or `none`. |
| `OPENUI_SCENARIO` | A scenario file to play (see Scenarios). |
| `OPENUI_PLUGIN` | Open the app from another plugin folder, for example an install staged by `openui-kobo install` (`node bridge/src/cli.ts install`) into a scratch folder. |
| `OPENUI_BRIDGE_URL`, `OPENUI_DOC_DIR`, `OPENUI_AUTO_ASK=0` | The bridge, the document folder, auto-answer off, for this run (`hosts/koreader/settings.lua`). |
| `OPENUI_CANVAS_DIR`, `OPENUI_CANVAS_SEED=fixtures`, `OPENUI_CANVAS_SETTLE=ui` | The canvas folder; an empty canvas starts with 30 cards from `tests/fixtures/pages` instead of the paper pages; the settle refresh after a pan (`partial` is the default). |
| `OPENUI_MOUSE_PEN` | `0`: the right mouse button stays a finger. |
| `EMULATE_READER_FLASH` | Flash length in ms for full refreshes. |
| `EMULATE_READER_W`, `EMULATE_READER_H` | Screen size. Default 632x840 points, which is 1264x1680 pixels on a Retina Mac. |
| `EINK_PAPER`, `EINK_GHOST`, `EINK_SAT`, `EINK_PEN_FAST` | Paper look, ghosting, saturation, fast pen mode (`2-eink-paper.lua`). |
| `EMU_ON_TOP`, `EMU_WIN_W`, `EMU_WIN_H` | Keep the window on top, and its size (`2-window-on-top.lua`). |

## Patches

KOReader user patches are files in `<datadir>/patches/` named `<priority>-name.lua`. Priority 2 runs after the UI is ready. Priorities 3 to 7 are reserved and never run. A demo named `3-...` silently did nothing. Patches need an emulator restart.

| File | What it does |
| --- | --- |
| `2-eink-paper.lua` | Paper look and ink colour: desaturated, half-resolution colour, paper grain, ghosting. A fast pen mode skips the flash for partial, ui, fast and a2 refreshes. |
| `2-window-on-top.lua` | Sets the window to 632x840 points and keeps it always on top. |
| `2-openui-reload.lua` | Opens the plugin app (`OPENUI_APP`) through the plugin's own `main.lua`, as Tools > OpenUI paper does on the device. It looks at the `.lua` files under `core/`, `adapters/` and `hosts/` once a second and reopens the app when one changed. It plays `OPENUI_SCENARIO`; while a scenario plays there is no hot reload. |
| `2-mouse-pen.lua` | The right mouse button draws as the pen. |
| `2-openui-demo.lua` | The old demo's loader. It runs only with `OPENUI_APP=demo`, and goes with the demo. |

## The plugin

`run.sh` links `hosts/koreader/openui.koplugin` into the emulator's `plugins/`, so the Tools menu has OpenUI canvas, OpenUI paper, OpenUI settings and OpenUI pen probe, as on the device. The plugin's `main.lua` finds `core/`, `adapters/` and `hosts/` three folders up (on the device: `repo/` inside the plugin). When `build/clay/luajit/openui_clay.so` exists (`tools/clay/build.sh mac`), `run.sh` links it as the plugin's `lib/openui_clay.so`.

## Scenarios

A scenario is a Lua file in `scenarios/` that returns a list of steps: pen strokes, finger taps, holds and swipes, shell commands, and screenshots with KOReader's `Screen:shot` (the framebuffer, not the window). The steps go through KOReader's own input paths, the stylus callback and Gesture events. The header of `patches/2-openui-reload.lua` lists the step kinds.

```bash
tools/koreader-emulator/scenario.sh paper
```

`scenario.sh` starts a bridge on port 8797 (`SCENARIO_PORT`) whose Claude is `bridge/test/fake-claude.ts` (it answers with `scenarios/<name>-answer.txt`), runs the emulator without a window at 1264x1680 with an empty document, and stops both at the end. The output is in `.local/scenarios/<name>/`: the screenshots, `steps.log`, `emu.log`, `bridge.log`, the bridge's `events.jsonl` and the document folder `doc/`. Two runs of the same scenario give the same screenshots and, with times and session ids left out, the same events.

`paper.lua` covers the paper app: an agent's page that is split onto two pages, a strike that removes a callout, handwriting in a field, a slider and a button with the pen, a blank page, auto-answer twice with the answer drawn while it streams, a press on Claude's answer, a long page split twice, a swipe back, and a new document.

`canvas-pan.lua` covers the canvas pan viewer (scenarios named `canvas*` open the canvas on a fresh canvas of the fixture pages). Fingers go in as raw touch frames through KOReader's GestureDetector. It pans up, left, a long wandering path, a fast swipe, a hold then a pan, a trip four screens down and back, a palm while the pen writes, the page buttons, every pan undone, and a close and reopen. After each settle `app:check()` logs how many pixels of the view differ from a fresh compose (seams, leftovers) and of the screen from the view; all must be 0, and back at the start the view must equal the first one. The last report counts the direct framebuffer refreshes (A2 frames and `partial` settles; UIManager's refreshes are not counted), the closest two A2 frames, and A2 frames outside the view or off 16 px rows. `OPENUI_CANVAS_SETTLE=ui scenario.sh canvas-pan` runs it with the `ui` settle.

`canvas-ink.lua` covers writing and answers on the canvas (phases P4, P5): run it with `OPENUI_CANVAS_CARDS=2 FAKE_CLAUDE_DELAY_MS=150 SCENARIO_PORT=8796 tools/koreader-emulator/scenario.sh canvas-ink`. Synthetic pen strokes on empty canvas become ink cards; auto-answer asks about them and the stand-in Claude's page (`canvas-ink-answer.txt`) streams into a card beside the writing; a longer answer pushes a card below it down; a finger hold drags an ink card with its answer; a pen-tip hold drags an answer card; the pen writes in the answer's text box and taps its button (the next turn); then a close and reopen. Last (decision D20), writing near the screen's right and bottom edges on empty canvas gets an answer that starts on the screen at its spinner's place (kept through a pan while it waits) but keeps its full width and height, so it reaches past the screen's edges; run it with `FAKE_CLAUDE_DELAY_MS=3000 FAKE_CLAUDE_CHUNK=100000` to see the spinners. `steps.log` lists the cards (id, kind, box, link) after each part and the same `app:check()` pixel counts. Finger frames are stamped with their planned times: KOReader's input loop runs no UIManager task while its hold timer waits and no input comes, so frames injected by tasks would otherwise all arrive after a hold.

## Retina

KOReader renders at the window's pixel size, which is 2x the size in points. So 632x840 points equals the Kobo's 1264x1680 pixels.

## Window manager (OmniWM)

OmniWM tiled and resized the emulator window and broke the layout. A float rule fixes it: app `luajit`, title `KOReader`. The rule is saved in `~/.config/omniwm/settings.luau`. IPC was turned on once to add it and is now off again.

## Lessons

- Lay out from `Screen:getWidth()` and `Screen:getHeight()` when you build, and rebuild on the `SetDimensions` event.
- Redraw the whole screen after a layout change. Otherwise old pieces stay behind.
- Pen ink should use "fast" refreshes.
