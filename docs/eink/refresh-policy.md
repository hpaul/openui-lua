# E-ink refresh policy for the Kobo Libra Colour

Date: 2026-12-11. Method: code and docs read only. Nothing was run.
Device: Kobo Libra Colour, KOReader codename `monza`, MediaTek SoC, Kaleido 3 panel, 1264x1680, Kobo Stylus 2.

Labels: **Code** = seen in source, with file:line. **Doc** = written in a project's own docs or comments. **Claim** = a reviewer, vendor or forum statement, not checked.

Short names for paths used below:

| Short | Path | Version |
| --- | --- | --- |
| `K/` | `github.com/koreader/koreader` | KOReader v2026.07.1, commit `9192014d` (31 Jul 2026) |
| `mxcfb` | `K/base/ffi/framebuffer_mxcfb.lua` | same |
| `uim` | `K/frontend/ui/uimanager.lua` | same |
| `P/` | `github.com/mysticknits/pencil.koplugin` | mysticknits/pencil.koplugin, commit `ab56278` |
| `PF/` | `github.com/andrew-lawlor/pencil.koplugin` | andrew-lawlor/pencil.koplugin (maintained fork), commit `564a421` |

## 0. Summary

- On this device, only `fast` (DU) and `a2` (A2) refreshes never block KOReader. `ui` (AUTO) waits until the controller accepts it. `partial`, `flashui`, `flashpartial` and `full` block until the panel has finished drawing.
- Colour waveforms (GCC16, GLRC16) are used only when the refresh has the dither flag **and** is `partial` or `full`. `ui` never switches to a colour waveform.
- KOReader clears ghosting by promoting every 6th `partial` refresh to a flash. 6 is the default of the user setting `full_refresh_count`.
- The pencil fork measured that black pen ink drawn with `fast` removes the pen stalls that `ui` caused.
- So the adapter should use: `fast` for black ink and inversions, `ui` for streaming and small UI, `partial` for page turns, `flashui` (or `full` with dither for colour) for screen entry and ghost cleaning.

## 1. Waveform modes on the Libra Colour

### How the mapping is chosen

- `KoboMonza` sets `isMTK = yes`, `hasEclipseWfm = yes`, `hasColorScreen = yes`, `display_dpi = 300` (Code: `K/frontend/device/kobo/device.lua:533-556`). It does not override `hasReliableMxcWaitFor`, so it keeps the default `yes` (Code: same file `:134`). So the wait ioctls are real, not the 2.5 ms sleep stub (Code: `mxcfb:260-265`, `:1066-1071`; `K/frontend/device/kobo/device.lua:679-684`).
- At init, every MTK or Mk7 Kobo gets `canHWDither = yes`, and a colour MTK Kobo gets `hasKaleidoWfm = yes` (Code: `K/frontend/device/kobo/device.lua:794-801`).
- The Kobo branch first sets generic Kobo modes (Code: `mxcfb:944-998`). The MTK block then replaces them (Code: `mxcfb:1006-1064`). The Elipsa 2E exceptions (`Kobo_condor`) do not apply to `monza` (Code: `mxcfb:1040-1053`).
- Numeric waveform values come from `K/base/ffi/mxcfb_kobo_h.lua:105-118`: DU=1, GC16=2, GL16=3, GLR16=REAGL=4, A2=6, GCK16=8, GLKW16=9, GCC16=10, GLRC16=11, AUTO=257.

### Table: KOReader refresh type to waveform (day mode)

"Waits" lists what KOReader blocks on, from `mxc_update` (Code: `mxcfb:273-479`).

| KOReader type | Waveform sent | Update mode | Waits (blocks the UI thread) | With dither flag and colour on | Source |
| --- | --- | --- | --- | --- | --- |
| `a2` | A2 (6) | PARTIAL | none | A2 (no change) | `mxcfb:809-812`, `:1021` |
| `fast` | DU (1) | PARTIAL | none | DU (no change) | `mxcfb:804-807`, `:1022`, `:452-455` |
| `ui`, `[ui]` | AUTO (257) | PARTIAL | waits for **submission** of its own update | AUTO (never promoted) | `mxcfb:789-792`, `:1023`, `:452-461`, `:366-367` |
| `partial`, `[partial]` | GLR16 (REAGL, 4) | forced to FULL | waits for **completion** of the previous update, then of its own | GLRC16 (11) + CFA flag | `mxcfb:779-782`, `:1027-1028`, `:341-351`, `:417-420`, `:439-448`, `:370-386` |
| `flashpartial` | GLR16 | FULL | same as `partial` | GLRC16 + CFA flag | `mxcfb:784-787` |
| `flashui` | AUTO | FULL | completion of its own; also of the previous one if full-screen | AUTO (never promoted) | `mxcfb:794-797`, `:1024`, `:343`, `:439-448` |
| `full` | GC16 (2) | FULL | completion of the previous update (GC16 rule), then of its own | GCC16 (10) + CFA flag | `mxcfb:799-802`, `:1025`, `:342`, `:377-379` |

Notes:
- `[ui]` and `[partial]` are not special on this backend. They fall back to `ui` and `partial` (Code: `K/base/ffi/framebuffer.lua:180-191`; `mxcfb` defines no `NoMerge` imp).
- Night mode: `partial` becomes GLKW16 and stays FULL; flashes and GC16 become GCK16 (Code: `mxcfb:389-413`, `:1030-1032`). Colour waveforms are left alone in night mode (Code: `mxcfb:396-397`).
- Every refresh rect is widened to a multiple of 16 px, because the MTK driver can cut a refresh one pixel short (Code: `mxcfb:1014-1019`, `:283`). So a 3 px pen dot refreshes at least a 16x16 block.
- Every refresh first wakes the controller through `/proc/hwtcon/cmd` (Code: `mxcfb:139-141`, `:306-308`, `:1037`).
- The debug log line `mxc_update: WxH region @ (x, y) with marker M (WFM: n & UPD: m)` shows the waveform and mode actually sent (Code: `mxcfb:423`). For AUTO it shows 257, not the waveform the driver picked.

### What each mode is for, speed and ghosting

Times are the FBInk author's rough figures for e-ink controllers in general (Doc: FBInk `fbink.h`, https://github.com/NiLuJe/FBInk/blob/master/fbink.h). They are not measured on MTK or on Kaleido.

| Waveform | Good for | Rough time | Ghosting | Notes |
| --- | --- | --- | --- | --- |
| A2 | B/W to B/W only: keyboard, animation | ~120 ms | most | "Should be limited to very specific use-cases (e.g., keyboard)" (Doc: `uim:498-499`) |
| DU | any to B/W: inversion highlights, pen tracing | ~260 ms | light | "Will never flash". New content that is not pure B/W is left as is (Doc: FBInk). The fork says DU turns light grey selection white (Doc: `PF/pencil.koplugin/main.lua:875-876`). |
| AUTO | mixed UI | depends | depends | The controller picks the mode by a histogram of the rect (Doc: FBInk). Which mode it picks on MTK is unknown. |
| GLR16 (REAGL) | text on white | ~450 ms | reduced, and no black flash | "flashpartial will NOT actually flash" on REAGL devices (Doc: `uim:505-506`). |
| GC16 | images, the clearing flash | ~450 ms | lowest | flashes when FULL (Doc: FBInk) |
| GLRC16 | colour highlights on text | unknown | unknown | Kaleido only (Doc: FBInk) |
| GCC16 | colour images | unknown | unknown | Kaleido only (Doc: FBInk) |

- Claim (vendor blog, Penstar, sells competing tablets): Kaleido 3 colour refresh is 500-800 ms, B/W 250-400 ms. https://penstar.ai/blogs/e-ink-technology/kaleido-3-vs-traditional-eink . No method is given.
- Claim (Inkframe): E Ink does not publish waveform timings; Kaleido 3 text speed is that of the Carta panel under the colour filter. https://inkframe.net/en/comparisons/e-paper-refresh-rate-comparison
- Doc: FBInk says a wait-for-complete ioctl blocks for "~150ms to north of 500ms, depending on the waveform mode" (Doc: `mxcfb:260-262`).

## 2. Ghosting: how KOReader clears it

- **The every-N setting.** `UIManager.FULL_REFRESH_COUNT` reads the setting `full_refresh_count` (or `night_full_refresh_count` in night mode). The default is `DEFAULT_FULL_REFRESH_COUNT = 6` (Code: `uim:17`, `:21-23`). Menu: Screen > E-ink settings > Full refresh rate, with Never (0), Every page (1), Every 6 pages, three custom values (defaults 12, 22, 99) and Every chapter (-1) (Code: `K/frontend/ui/elements/refresh_menu_table.lua:6-16`, `:53-107`). It is saved by `UIManager:setRefreshRate` (Code: `uim:718-737`).
- **Promotion.** Only `partial` counts. At most one count per repaint tick. When the counter reaches N-1, a `partial` without a region becomes `full`, and a `partial` with a region becomes `flashui` (Code: `uim:1153-1175`). `ui` is left out on purpose, because ReaderHighlight uses full-screen `ui` (Doc: `uim:1158-1162`). `flashpartial` does not count (Doc: `uim:502`).
- **Reset.** An explicit `full` with no region resets the counter (Code: `uim:1134-1137`).
- **Skip one count.** `UIManager:avoidFlashOnNextRepaint()` marks the tick as already counted (Code: `uim:1330-1333`).
- **Pages with images.** If an image covers 7.5% or more of a page, or the coverage changed by that much, the reader sets the dither flag and does one `full` when the page is first drawn (Code: `K/frontend/apps/reader/modules/readerview.lua:274-288`). Setting `refresh_on_pages_with_images`, default on.
- **Scrolling.** While the reader scrolls, every refresh is downgraded to `fast` (Code: `uim:1129-1132`; `readerview.lua:807`). Scrolling therefore uses DU and ghosts.
- **User opt-out.** `avoid_flashing_ui` turns `flashui` into `ui`, `flashpartial` into `partial`, and a regional `partial` into `ui` (Code: `uim:1139-1152`; menu `K/frontend/ui/elements/screen_eink_opt_menu_table.lua:20-26`).
- **Merging.** Rects queued in the same tick that touch or overlap are merged into one rect, and the merged refresh takes the strongest mode, in the order a2 < fast < ui < partial < [ui] < [partial] < flashui < flashpartial < full (Code: `uim:1060`, `:1188-1203`). Dither spreads to the merged refresh (Code: `uim:1095-1102`).
- **What stock Kobo does.** Claim (PC Watch review): Nickel on the Libra Colour seems to refresh the whole screen on every page turn, and ghosting is low as a result. https://pc.watch.impress.co.jp/docs/column/ebook/1590713.html . Claim (eWritable review): Nickel's notebook "intermittently flashes to perform anti-aliasing on existing strokes". https://ewritable.net/brands/kobo/tablets/kobo-libra-color/

**What this means for our adapter.**
1. If we use `partial` for every streamed repaint, every 6th repaint will flash. That is a black flash every ~9 s at a 1.5 s throttle. So do not stream with `partial`.
2. `ui` and `fast` never count towards promotion, so the adapter must schedule its own ghost cleaning for screens that only use them.
3. Page turns can use `partial` and inherit the user's every-N choice. That keeps our app consistent with KOReader's own reader.
4. Keep the status line, the streamed body and the pen area apart (not even touching), or the merge step will turn a cheap refresh into a slower one.

## 3. Pen latency

### KOReader's own stylus path

- KOReader 2026.07 has no ink drawing of its own. It sorts stylus samples out of the touch slots and hands them to one registered callback before gesture detection (Code: `K/frontend/device/input.lua:460-518`). The slot has `slot, id, x, y, tool, timev` (Doc: `input.lua:463`). Returning true removes the sample from gesture detection (Code: `input.lua:506-517`).
- The callback runs on every `SYN_REPORT` (Code: `input.lua:1080-1085`). Pen data uses slot 4, away from finger slots (Code: `input.lua:184`, `:259-261`). Tool types: pen 1, eraser 2, highlighter 3 (Code: `input.lua:27-31`). On Kobo, `BTN_STYLUS` and `BTN_STYLUS2` select eraser and highlighter (Code: `input.lua:744-754`; key map `K/frontend/device/kobo/device.lua:835-836`).
- Hovering pen samples are dropped (Code: `input.lua:1075-1078`).

### pencil.koplugin (original)

- Registers the stylus callback (Code: `P/pencil.koplugin/main.lua:320-340`).
- For each sample it draws the segment straight into `Screen.bb` and grows one dirty bounding box (Code: `P/.../main.lua:663-719`).
- At most every 16 ms it refreshes that box with `Screen:refreshUI`, which is AUTO, bypassing the UIManager queue (Code: `P/.../main.lua:100`, `:721-736`). Its comment: "Use UI refresh mode for proper color rendering on color e-ink" (Doc: `:732`).
- 600 ms after the last stroke it queues a `fast` refresh of the strokes' bounding box (Code: `P/.../main.lua:105`, `:1822-1855`).
- Eraser: repaints the page and refreshes the erased strokes' box with `refreshUI` or `refreshFast` (Code: `P/.../main.lua:419-426`, `:520-527`).

### Maintained fork (andrew-lawlor)

- Same 16 ms batching, but black pen ink uses `Screen:refreshFast` (DU). Colour, grey, highlighter and night mode keep `refreshUI` (Code: `PF/pencil.koplugin/main.lua:702-705`, `:847-861`).
- Flushes the last dirty box on pen lift, so the end of a stroke shows at once (Code: `PF/.../main.lua:825-828`, `:833-845`).
- 600 ms after writing stops it does one `Screen:refreshUI` on the strokes' box, to restore anti-aliasing and colour (Code: `PF/.../main.lua:1884-1911`).
- Its stated cause of the lag: on MTK, KOReader waits for submission of every non-fast partial update, and the controller holds back an update that overlaps one still running, "about a quarter of a second" (Doc: `PF/README.md:32`; `PF/.../main.lua:847-854`). This matches the code: `wait_for_submission_after` applies to PARTIAL updates that are not A2 or DU (Code: `mxcfb:450-461`, `:1011-1012`). The 250 ms figure is the fork author's claim.

### Numbers

| Number | What it measures | Source |
| --- | --- | --- |
| Original: median 12 ms, p90 43 ms, 2 of 63 strokes stalled over 150 ms | Longest gap between two stylus samples in a stroke, on a Libra Colour, KOReader 2026.07.1. This is time KOReader was busy, **not** pen-to-ink light latency. | Doc: `PF/README.md:18-26`; method in `PF/pencil.koplugin/lib/profile.lua:1-12`. One user session per version, 63 and 44 strokes. |
| Fork: median 3 ms, p90 61 ms, 0 of 44 over 150 ms | same | same |
| First point after a pause can wait ~60 ms while the display wakes | same | Doc: `PF/README.md:34` |
| Kobo Stylus 2 stroke latency "about 30 ms" in Nickel | not stated | Claim: e-reader.com.tw review, https://e-reader.com.tw/2026/05/20/kobo-libra-colour-review/ |
| "noticeable latency", strokes lag the pen | Nickel notebook, opinion | Claim: eWritable review (link above) |
| "no lag when writing and drawing" | Nickel notebook, opinion | Claim: TechRadar, https://www.techradar.com/tablets/ereaders/kobo-libra-colour-review |

No public pen-to-pixel measurement for KOReader on this device was found.

Other pen facts:
- The Libra Colour uses the Microsoft Pen Protocol, not Wacom EMR (Claim: eWritable; also MyEreader, https://myereader.substack.com/p/kobo-libra-colour-review-e-ink-colour).
- After a full-screen flash or a partial refresh, ink can lag in that area until the eraser is tapped (Claim: issue https://github.com/mysticknits/pencil.koplugin/issues/107, Libra Colour, fixed-layout PDF). Cause not known.
- Lag grows with many strokes and big documents on the Elipsa 2E (Claim: issues #66 and #67 in the same repo). The fork attributes part of it to saving on every stroke (Doc: `PF/CHANGELOG.md:75`).

## 4. Colour on Kaleido

- **When KOReader uses colour waveforms.** Only when all three hold: the refresh has the dither flag, the device has `hasKaleidoWfm`, and colour rendering is on (Code: `mxcfb:370`). Then `partial` (GLR16) becomes GLRC16 and `full` (GC16) becomes GCC16 (Code: `mxcfb:371-380`). KOReader assumes the dither flag means image content (Doc: `mxcfb:363`).
- **`ui` and `flashui` are never promoted**, on purpose, "in order not to affect and slow down the FM" (Doc: `mxcfb:366-369`). So colour drawn with `ui` is sent as AUTO. Pencil uses `ui` for colour ink and calls it "proper color rendering" (Doc: `P/.../main.lua:732`).
- **CFA processing.** Colour waveforms also get `HWTCON_FLAG_CFA_EINK_G2` to boost saturation (Code: `mxcfb:382-385`, `:1056-1063`; value `K/base/ffi/mxcfb_kobo_h.lua:102`). The setting `no_cfa_post_processing` turns it off (Code: `K/frontend/device/kobo/device.lua:703`; `K/base/ffi/framebuffer.lua:548-550`).
- **Colour updates always use FULL mode** and so block until done (Code: `mxcfb:415-420`, `:439-448`). FBInk says the same: GCC16 and GLRC16 "expect to *always* be flashing" (Doc: FBInk `fbink.h`).
- **Hardware dithering.** On MTK with dither: DU uses Y8 to Y1, everything else Y8 to Y4 (Code: `mxcfb:707-721`). `dev_no_hw_dither` turns it off (Code: `K/frontend/device/generic/device.lua:357-371`).
- **Colour on or off.** `color_rendering` setting; default is on for a colour screen (Code: `K/frontend/device/generic/device.lua:264-271`).
- **How to request the flag.** Pass `refreshdither = true` to `setDirty`, or set `widget.dithered = true`; one dithered refresh in a tick spreads the flag to the merged refresh (Code: `uim:520-521`, `:590-596`, `:630-633`, `:1270-1274`, `:1296-1303`).
- **DU and A2 drop colour.** DU leaves non-B/W content as is (Doc: FBInk). The pencil authors avoid `fast` over colour swatches because it greys them out (Doc: `P/.../main.lua:760-762`) and keep colour ink on `ui` (Code: `PF/.../main.lua:702-705`).
- **Known MTK flicker.** Highlight then unhighlight flickers on MTK; the comment ties it to CFA processing (Doc: `mxcfb:463-478`).
- Claim: colour is 150 ppi, B/W 300 ppi (Doc: `docs/NOTES.md`; PC Watch spec table).

## 5. Tips from `yous-dev-eink-agent.md` against the Kobo

| # | Tip | Holds on the Kobo? | KOReader type and waveform | Evidence |
| --- | --- | --- | --- | --- |
| 1 | Throttle streaming repaints to about 1 per 1.5 s | Expected yes: 1.5 s is well above one ~450 ms update. Questions 1, 2 and 7 test it, also for colour. | `ui` (AUTO, waits for submission only) on the changed rect | Waits: `mxcfb:452-461`. Times: FBInk. Overlap stalls of ~250 ms: `PF/README.md:32` (claim). Colour 500-800 ms: Penstar (vendor claim). |
| 2 | Turn pages instead of scrolling | Yes. KOReader itself drops to DU while scrolling, which ghosts; page turns get a clean REAGL update. | Page turn: `partial` without a region (GLR16, clean, no flash). Every Nth becomes `full` (GC16). | `uim:1129-1132`, `uim:1163-1175`, `mxcfb:1027-1028`. Nickel flashes every page on this model (PC Watch, claim). |
| 3 | Fast refresh only for small rects, plus one clean flash on entering a screen | Yes, with one change: `fast` is only right for pure black-and-white content. Grey or colour rects need `ui`. | Small B/W rects: `fast` (DU). Small grey or colour rects: `ui` (AUTO). Screen entry: `flashui` (AUTO+FULL), or `full` with dither (GCC16) if the screen has colour images. | `uim:493-501`; FBInk on DU; `P/.../main.lua:760-762`; `mxcfb:370-380`. |
| 4 | Fixed status line | Yes. A fixed rect lets us refresh only that rect. It must not touch the body rect, or the two merge. | `ui` on the status rect | Merge: `uim:1188-1203`. Collision stall: `PF/README.md:32` (claim). |
| 5 | Filter leaked tool-call markers | Not a display rule. **Belongs to the model runner, not the adapter.** | n/a | `yous-dev-eink-agent.md` section 7.1 |
| 6 | Keep typing and secrets off the device | Not a display rule. **Belongs to the model runner** (and setup), **not the adapter.** | n/a | `yous-dev-eink-agent.md` section 3 |
| 7 | Agent-loop guard rails | Not a display rule. **Belongs to the model runner, not the adapter.** | n/a | `yous-dev-eink-agent.md` section 4 |

## 6. Proposed refresh policy for the e-ink adapter

The adapter should speak in intents (`ink`, `stream`, `tap`, `page`, `enter`, `clean`). The KOReader host maps each intent to a refresh type. That keeps the adapter free of KOReader names and lets another e-ink host map the same intents. The mapping below is for the Libra Colour.

| Intent | Rule | KOReader call | Evidence |
| --- | --- | --- | --- |
| `enter` | When a new root replaces the screen, refresh the whole screen once with a flash. Reset our ghost counter. | `setDirty(w, "flashui")` with no region. If the screen has colour images or charts: `setDirty(w, "full", nil, true)` (GCC16). | `uim:500-501`; `mxcfb:377-379`; tip 3 |
| `stream` | Parse every chunk. Paint at most once per 1.5 s, plus once when a block completes. Refresh only the union of changed rects. Never use `partial` while streaming. | `setDirty(w, "ui", rect)` | `partial` blocks and counts towards flashes: `mxcfb:341-351`, `:439-448`, `uim:1163-1175`. Tip 1. |
| `stream` (colour block done) | When a chart or colour block is finished, refresh its rect once in colour, and keep it out of the flash counter. | `setDirty(w, "partial", rect, true)` (GLRC16), then `UIManager:avoidFlashOnNextRepaint()` in the same tick | `mxcfb:371-376`; `uim:1330-1333` |
| `page` | When content overflows, turn the page. Do not scroll. | `setDirty(w, "partial")` with no region; add dither if the page has colour. KOReader's own every-N promotion (user setting, default 6) does the cleaning. | `uim:17`, `:1163-1175`; `readerview.lua:807`, `:833`; tip 2 |
| `ink` (black pen) | From the stylus callback: draw into the screen buffer, grow one dirty box, refresh it at most every 16 ms, flush on pen lift. Call the screen directly, not through the UIManager queue. | `Screen:refreshFast(x, y, w, h)` (DU, no waits) | `PF/.../main.lua:847-861`, `:825-845`; `mxcfb:452-455`; `PF/README.md:18-34` |
| `ink` (colour or grey pen) | Same batching, but DU drops colour. | `Screen:refreshUI(x, y, w, h)` (AUTO). Question 14 tests a black DU stroke redrawn in colour on pause. | `P/.../main.lua:732`; `PF/.../main.lua:702-705` |
| `ink` (pause) | 600 ms after the last stroke, refresh the strokes' box once to restore anti-aliasing and colour. While the pen is down, hold back `stream` repaints that touch the pen area (question 6 tests whether this is needed). | `Screen:refreshUI(box)` | `PF/.../main.lua:1884-1911`; `PF/README.md:32` |
| `tap` / tick | Show feedback on the touched rect at once, then run the action. B/W inversion or a black tick: `fast`. Final state with text, grey or colour: `ui`. | `setDirty(nil, "fast", rect)`, `UIManager:forceRePaint()`, `UIManager:yieldToEPDC()`, then the callback; final `setDirty(w, "ui", rect)` | KOReader's Button: `K/frontend/ui/widget/button.lua:397-421`, `:423-447`, `:461-476`; `uim:493-497` |
| status line | One fixed rect that touches nothing else. Refresh it only when its text changes. | `setDirty(w, "ui", status_rect)` | `uim:1188-1203`; tip 4 |
| `clean` | Count our own `ui` and `fast` refreshes per screen, because KOReader does not count them. After N (start with 6, KOReader's default; question 8 finds the real value), and once when a stream ends, clean the screen. | Stream end: one full-screen `partial` (REAGL clean, no black flash), with `avoidFlashOnNextRepaint()`. Every Nth clean or on user request: `flashui`, or `full` with dither if colour. | `uim:1158-1162`, `:1330-1333`; `uim:505-506` (REAGL does not flash) |

Also:
- Respect the user's `avoid_flashing_ui`. KOReader already applies it inside `_refresh` (Code: `uim:1139-1152`), so the adapter needs no extra code.
- The desktop emulator has no e-ink controller, so it cannot show waits or waveform speed. Our `2-eink-paper.lua` patch only mimics the flash (Code: `tools/koreader-emulator/patches/2-eink-paper.lua:131-145`). Every timing in this policy must be checked on the device.

## 7. To verify on the real Libra Colour

KOReader's logger stamps lines only to the second (Code: `K/frontend/logger.lua:73`). So for timings, add our own millisecond timer in a host debug patch. In the file manager, turn on Tools > More tools > Developer options > Enable debug logging (setting `debug`), and "verbose" for the `triggering refresh` lines (Code: `K/frontend/apps/filemanager/filemanagermenu.lua:535-584`; `K/frontend/ui/elements/filemanager_menu_order.lua:138-150`; `uim:1304`). On a Kobo the log is KOReader's `crash.log` (Doc: `PF/README.md:102`).

Useful existing log lines: `refresh: <type> x y w h dither` (Code: `mxcfb:779-812`), `mxc_update: ... (WFM: n & UPD: m)` (`mxcfb:423`), `refresh: wait for completion of marker` (`mxcfb:441`), `refresh: wait for submission of marker` (`mxcfb:456`), `_refresh: promote refresh to` (`uim:1172`), `_refresh: Enqueued` (`uim:1206`), and `... ioctl failed:` on errors.

| # | Question | How to measure |
| --- | --- | --- |
| 1 | How long does each refresh type block KOReader? | In a host debug patch, wrap `Screen.refreshFastImp`, `refreshUIImp`, `refreshPartialImp`, `refreshFlashUIImp`, `refreshFullImp` and `refreshA2Imp` with `time.now()` before and after, and log type, rect size, dither and ms. Run each type 20 times on a 200x200 rect and on the full screen, grey and colour content, dither on and off. Report median and p90. |
| 2 | How long until the panel has finished drawing, per waveform? | After each refresh, call `UIManager:waitForVSync()` (it waits for the last marker, `uim:1345-1347`, `mxcfb:814-820`) and time it. Same matrix as question 1. This gives the real waveform duration, including GLRC16 and GCC16, which have no published figure. |
| 3 | Which waveform does AUTO (`ui`) pick for text, grey and colour? | Not visible in the log (it shows 257). Compare question-2 timings of `ui` with those of DU, GL16-like `partial` and GC16 on the same content. Also film it (question 4) and look for the DU look (no grey) or a flash. |
| 4 | What is the pen-to-ink light latency with `fast` vs `ui`? | Film the screen and the pen tip with a phone at 240 fps (about 4 ms per frame). Draw quick strokes. Count frames from the tip passing a point to ink appearing there. 20 strokes per mode. Also log the max gap between stylus `timev` values per stroke, like the fork's profiler (`PF/pencil.koplugin/lib/profile.lua`). |
| 5 | What is the stylus sample rate? | Log `slot.timev` deltas in the stylus callback (`input.lua:463`) over a 5 s steady stroke. This sets a floor on ink smoothness and tells whether 16 ms batching is too short or too long. |
| 6 | Do stream and pen refreshes collide? | Stream a long answer with `ui` at 1.5 s while writing in a separate area, then in an overlapping area. Log blocked ms per refresh (question 1) and the max stylus gap. If the overlap case stalls, keep the "hold stream repaints near the pen" rule. |
| 7 | Is 1.5 s the right streaming throttle? | Stream the same long fixture at 1.0, 1.5 and 2.0 s. Log blocked ms per repaint and total time to final screen. Film it and judge readability while text arrives. Pick the shortest value with no growing backlog. |
| 8 | How fast does ghosting build up with `ui` and `fast` only? | Show a fixed test page, then repaint the body with `ui` 2, 4, 6, 10 and 15 times with changing text. Photograph each step under the same light at the same angle. Pick N as the step before ghosting is visible. Repeat with colour content. |
| 9 | Does a non-flashing `partial` (REAGL) clear enough ghosting at stream end, or is `flashui` needed? | After question 8's worst case, apply one full-screen `partial`, photograph; then one `flashui`, photograph. Compare. |
| 10 | How do colour blocks look with `ui` vs `partial`+dither (GLRC16) vs `full`+dither (GCC16), and with CFA post-processing off? | Draw the same chart four ways, including `no_cfa_post_processing = true`. Photograph under the same light. Time each (question 2). |
| 11 | Does the MTK highlight flicker (`mxcfb:463-478`) hit our tap feedback? | Film a tick on a checkbox at 240 fps with `fast` then `ui`, and with `fast` only. Count flicker frames. |
| 12 | Does the "laggy ink after a flash" issue (#107) happen to us? | Draw, trigger a `flashui`, draw again in the same place. Log blocked ms per ink refresh and the stylus gap right after the flash. |
| 13 | Firmware check | Note the Kobo firmware version and KOReader build in each log, so results can be compared across firmware versions. Search the log for `ioctl failed` to catch wait timeouts. |
| 14 | Does a live stroke drawn in black with DU, then redrawn in colour on pause, look right? | Draw a colour pen stroke both ways (colour with `ui` throughout, and black DU then a `ui` redraw after 600 ms). Film at 240 fps and photograph the result. Compare latency (question 4) and final colour. |
| 15 | Does colour drawn with `ui` (AUTO) show without the CFA saturation boost? | Draw the same colour swatch with `ui` and with `partial`+dither (GLRC16). Photograph both under the same light. |
