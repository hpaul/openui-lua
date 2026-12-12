# KOReader emulator tooling

Development tooling only. It never ships in the library or in a host package.

It runs the KOReader desktop emulator on a Mac, set up as a Kobo Libra Colour (1264x1680). Use it to develop the KOReader host. Record the final demo on the real Kobo, because the OpenUI contest requires the real surface.

| Path | Purpose |
| --- | --- |
| `run.sh` | Links the patches into the emulator, then starts it. |
| `patches/` | KOReader user patches for the emulator. |
| `demo/` | Hand-coded demo screens. They do not parse OpenUI Lang. |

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
| `OPENUI_DEMO` | `0` starts without the demo screen. |
| `OPENUI_DEMO_FILE` | Which demo file to show. |
| `EMULATE_READER_FLASH` | Flash length in ms for full refreshes. |
| `EINK_PAPER`, `EINK_GHOST`, `EINK_SAT`, `EINK_PEN_FAST` | Paper look, ghosting, saturation, fast pen mode (`2-eink-paper.lua`). |
| `EMU_ON_TOP`, `EMU_WIN_W`, `EMU_WIN_H` | Keep the window on top, and its size (`2-window-on-top.lua`). |

## Patches

KOReader user patches are files in `<datadir>/patches/` named `<priority>-name.lua`. Priority 2 runs after the UI is ready. Priorities 3 to 7 are reserved and never run. A demo named `3-...` silently did nothing. Patches need an emulator restart.

| File | What it does |
| --- | --- |
| `2-eink-paper.lua` | Paper look and ink colour: desaturated, half-resolution colour, paper grain, ghosting. A fast pen mode skips the flash for partial, ui, fast and a2 refreshes. |
| `2-window-on-top.lua` | Sets the window to 632x840 points and keeps it always on top. |
| `2-openui-demo.lua` | Hot-reload loader. It watches the demo file once a second and shows it again when the file changes. |

## Demos

- `demo/sequence.lua` is scripted. Handwriting appears letter by letter, then thinking dots, then three option cards. A pen circle picks one card. Charts grow in. A big Clear button replays everything.
- `demo/static.lua` is an earlier single-screen mock-up.

All data is made up. Both are drawn by hand with KOReader widgets and blitbuffer calls. They hot-reload within one second.

## Retina

KOReader renders at the window's pixel size, which is 2x the size in points. So 632x840 points equals the Kobo's 1264x1680 pixels.

## Window manager (OmniWM)

OmniWM tiled and resized the emulator window and broke the layout. A float rule fixes it: app `luajit`, title `KOReader`. The rule is saved in `~/.config/omniwm/settings.luau`. IPC was turned on once to add it and is now off again.

## Lessons

- Lay out from `Screen:getWidth()` and `Screen:getHeight()` when you build, and rebuild on the `SetDimensions` event.
- Redraw the whole screen after a layout change. Otherwise old pieces stay behind.
- Pen ink should use "fast" refreshes.
