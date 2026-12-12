# A handwritten look for the e-ink adapter

Date: 2026-12-11. Method: code and docs read only. No code from other repositories was run. One local script read the OpenType tables of font files (fontTools); that only parses data.

Goal: answers, UI text and the widgets themselves (boxes, buttons, tables, charts) look like ink on paper, the way penecho's "AI handwriting" setting does.

Labels: **Code** = seen in source, with file:line. **Doc** = written in a project's own docs. **Measured** = read from a file by me. **Claim** = a third-party statement, not checked. **Guess** = my estimate, to test.

Short names for paths:

| Short | Path | Version |
| --- | --- | --- |
| `I/` | `github.com/<owner>/<repo>` (the repositories named below) | shallow clones, 11 Dec 2026 |
| `I/penecho` | penecho/penecho | `170bd65` (3 Dec 2026), AGPL-3.0 |
| `I/rnote` | flxzt/rnote | `eef04ca` (11 Dec 2026), GPL-3.0 |
| `I/riddle` | MaximeRivest/riddle | `0d1a9fe`, MIT |
| `I/muse` | Rkcr7/Muse | `545b70e`, GPL-3.0 |
| `I/remarkable2-ai` | DmitryKatson/remarkable2-ai | `da9ab9b`, MIT |
| `I/inka` | BoltAI/Inka | `18778ed`, MIT |
| `I/pen-pal` | rocoloco/pen-pal | `ef66a90`, MIT |
| `I/ghostwriter` | awwaiid/ghostwriter | `826d050`, MIT |
| `I/pencil-fork` | andrew-lawlor/pencil.koplugin | `564a421` (see `refresh-policy.md`) |
| `K/` | `github.com/koreader/koreader` | KOReader v2026.07.1 |
| `xtext.cpp` | koreader/koreader-base `xtext.cpp`, fetched with `gh api` | base commit `dac2048f` |

## 0. Summary

- **penecho does not synthesise handwriting.** Its "AI handwriting" is an opt-in CSS font stack, `"Bradley Hand, Segoe Print, Comic Sans MS, cursive"`, drawn into an image (Code: `I/penecho/public/app.js:2393-2396`, `:20154`, `:20239`). The default AI font is `"ui-rounded, system-ui, sans-serif"` (Code: `app.js:2394`). For its built-in example pages it also has a tiny seeded single-stroke font with a low-frequency wobble (Code: `I/penecho/public/example-ink.js:1-4`, `:143-151`). It draws no widgets by hand; rough.js appears only in a proposal (Doc: `I/penecho/docs/jevision-smart-suggestions-proposal-2026-09-27.md:261`). It runs in a browser or desktop app, not on e-ink (Doc: `I/penecho/README.md:94-98`).
- The e-ink projects use three methods: a handwriting TTF (Inka, pen-pal), a TTF skeletonised into pen paths and replayed stroke by stroke (riddle, Muse), and a single-stroke Hershey font injected as pen strokes (remarkable2-ai). Inka adds an optional neural synthesis server. None draws widgets in a rough style.
- KOReader's text stack already gives a convincing hand: HarfBuzz runs with its default features (Code: `K/frontend/ui/font.lua:350-357`), so **Caveat's contextual alternates work with no code**. I measured that Caveat's `calt` swaps each letter between three forms (base, `.ss01`, `.ss02`) by context, so repeated letters differ.
- Hand-drawn widgets are the rough.js idea: jitter each endpoint, bow each line, draw it twice, fill with hatching. A seed fixes the result. It ports to pure Lua in about 150 lines. KOReader's blitbuffer has no line primitive, so the host stamps small squares along each polyline, as the pencil plugin does (Code: `I/pencil-fork/pencil.koplugin/main.lua:3686-3706`).
- **Where it fits:** one "hand" style module in the e-ink adapter. It turns component boxes into pure geometry (polylines, hatch lines, text runs with a font role). Every widget renderer calls it. The adapter chooses by component type and existing props. No new props in the OpenUI library.
- **Design system (section 12):** three pens, one roughness level scaled down for rules and data, a seed per statement name and role, a fixed type scale (Caveat for prose, a print hand for labels and data), black ink with hatching instead of fills, and rules so every stroke stands for content.
- **Recommendation for 20 Dec:** (1) Caveat for answers and Playpen Sans or Patrick Hand for labels and data, through KOReader text. (2) Seeded rough geometry for every widget. (3) A cheap "writes itself" reveal, line by line with `fast` refreshes. Skip neural synthesis and the user's own hand until after the contest.

## 1. penecho in depth

What it is. "PenEcho Lines": a workspace that runs coding agents (Claude Code, Codex, Kimi and others) side by side, with an "Interactive AI Canvas" (Doc: `I/penecho/README.md:10-15`, `:61-67`). The canvas takes pen or mouse ink. It ships as a desktop app, an npm package and a web page (Doc: `README.md:94-98`). It is not an e-ink product. License AGPL-3.0-only, with a commercial license on offer (Doc: `README.md:142`). So we cannot copy its code into MIT openui-lua. Ideas only.

How AI text looks handwritten.

- The setting "AI handwriting" picks the font stack `Bradley Hand, Segoe Print, Comic Sans MS, cursive` (Code: `app.js:2395`, `:2593`). These are operating-system fonts. Bradley Hand ships with macOS, Segoe Print with Windows. Neither may be shipped by us (Guess, from their usual licences; not checked).
- The text is drawn into an image with that family: `write_text` calls `textImage(... state.aiFont ...)` (Code: `app.js:20154`, `:20239`). So it is a static raster. I found no write-on animation for AI text (searched `app.js` for reveal, write-in and animate near handwriting).
- No neural model, no per-letter variants, no pressure, no baseline jitter for AI text.

The single-stroke example font (the part closest to what we want).

- `example-ink.js` is "a small single-stroke font and an SVG path sampler. Output is deterministic (seeded)" (Code: `example-ink.js:1-4`). Glyphs are polylines and arcs in a 10-unit cap grid, lower case only plus a few signs (Code: `:10`, `:25-50`).
- Its handwriting effect has five parts (Code: `:110-190`):
  1. an xorshift random generator with a fixed seed (`:110-118`);
  2. resampling every polyline to even point spacing, so strokes look pen-like (`:121-141`);
  3. a low-frequency sine "wobble" on x and y, amplitude 1.2% of the letter size, with a random phase and frequency per stroke (`:143-151`);
  4. per-letter random lift (±0.25 unit), tilt (±0.025) and a fixed slant of 0.12 (`:166`, `:177-183`);
  5. per-letter random spacing (±0.15 unit) (`:187`).
- These strokes are only used to pre-fill example canvases (Doc: `I/penecho/docs/example-canvases.md:105-106`). They are recorded with a nominal `durationMs:240` and placed at once (Code: `I/penecho/src/client/app/example-canvases.js:346`).

Shapes. The model can add "native ink" strokes and shapes (`draw_ink`, "Finish drawing") (Doc: `I/penecho/docs/canvas-agent-visual-explorer.md:18`; Code: `app.js:1274`). Those are model-drawn, not styled by a rough filter. The rough.js / perfect-freehand row is a proposal for "cleaned shapes and wireframes" (Doc: `jevision-...md:261`). Ink Lab (shape recognition) was retired on 29 Sep 2026 (Doc: `I/penecho/docs/ink-lab.md:3`).

Latency, device, assets. Nothing to measure: the text is a local canvas raster. No handwriting font files are bundled; it relies on system fonts.

## 2. Related projects

| Project | Device | How the reply looks handwritten | Animation | Widgets / shapes | License |
| --- | --- | --- | --- | --- | --- |
| riddle | reMarkable Paper Pro | Dancing Script TTF → rasterise a line → Zhang-Suen thinning → trace to ordered polylines (Code: `I/riddle/src/script.rs:1-3`; Doc: `README.md:59`, `:67-69`) | Yes. 26 points per tick, a tick every 14 ms, round brush radius 2, partial update of the dirty box (Code: `src/main.rs:592-612`, `:632`) | none | MIT; font OFL (`fonts/OFL.txt`) |
| Muse | reMarkable Paper Pro | Same pipeline as riddle; ships Caveat, Dancing Script, Kalam, Patrick Hand, Gochi Hand, Indie Flower (Code: `I/muse/muse/src/script.rs:1-3`; Measured: `muse/fonts/`) | Yes; a seeded ±3 px baseline wobble per line (Code: `muse/src/main.rs:1797-1808`) | Tables and diagrams with smooth Catmull-Rom outlines; no jitter found in `diagram.rs` | GPL-3.0 (ideas only) |
| remarkable2-ai | reMarkable 2 | Hershey "scripts" single-stroke cursive, glyphs as polylines in em units (Code: `I/remarkable2-ai/app/text.go:3-11`, `:19-24`) | Yes, injected as real pen events with fixed pressure (Code: `app/device.go:73-75`, `:194-204`) | Pictures traced to centre-line strokes (Doc: `README.md:57-60`) | MIT; Hershey data public domain per its comment |
| Inka | BOOX Note Air (Android) | Dancing Script TTF by default; optional neural synthesis server (Doc: `I/inka/README.md:27-28`, `:165-169`) | Character reveal, 24 ms per character, 55 ms per space (Code: `app/.../page/ReplyOverlayView.kt:85-92`, `:231-232`) | none | MIT; server uses X-rayLaser/pytorch-handwriting-synthesis-toolkit, MIT (Doc: `README.md:245-248`) |
| pen-pal | jailbroken Kindle Scribe | Caveat TTF through Xft, chosen so the answer is "never mistaken for his own strokes" (Code: `I/pen-pal/client/page-answers.h:16-19`) | "Revealed a line at a time, black only, so each step is a small A2-safe update" (same lines) | none | MIT; Caveat OFL |
| ghostwriter | reMarkable 2 | Text is typed through a virtual keyboard, not handwritten (Doc: `I/ghostwriter/README.md:74-75`, `:152-158`) | n/a | SVG paths followed as pen strokes (Code: `src/path_strokes.rs:1-11`) | MIT |
| riddle-rm2 | reMarkable 2 | Port of riddle to armv7 (GitHub description) | as riddle | none | NOASSERTION |

Inka's neural path, in its own words: seed `111111` is "readable and usually under five seconds for short lab-style text" (Doc: `I/inka/docs/design/handwriting-server-setup.md:141-144`). Hardware not stated. The model samples randomly; one seed (`24680`) gave "collapsed, slow, hard-to-read samples" (same file, `:149`).

Other finds from GitHub search (11 Dec 2026):

- sjvasquez/handwriting-synthesis (Graves RNN, 4.8k stars) has **no license**, so it cannot be used. Its demo caps lines at 75 characters and a fixed alphabet (Code: `demo.py:42-58`, via `gh api`).
- hsfzxjy/handwriter.ttf (Apache-2.0) runs handwriting synthesis inside a font through HarfBuzz's WASM shaper. KOReader's HarfBuzz is very likely built without WASM (Guess).
- seshakiran/pagescribe.koplugin (AGPL-3.0) is KOReader pen ink, not AI replies.
- No project draws hand-styled **widgets** on e-ink. This would be new.

## 3. rnote (the look the user pointed to)

License: GPL-3.0 (Measured: `I/rnote/LICENSE:1-2`). We may not copy its code into MIT openui-lua. The ideas below are general techniques. The rough geometry itself comes from `roughr`, a Rust port of rough.js, which is MIT (`I/rnote/Cargo.toml:80-81`; crates.io API: license MIT, repo orhanbalci/rough-rs).

How rnote styles strokes and shapes:

- Three styles for every shape: `Smooth`, `Rough`, `Textured` (Code: `I/rnote/crates/rnote-compose/src/style/mod.rs:30-40`).
- **Rough** = roughr with a seed, stroke width 2.4, fill style default hachure at -41 degrees (Code: `style/rough/roughoptions.rs:9-42`). Fill styles: solid, hachure, zigzag, zigzag-line, crosshatch, dots, dashed (`:71-96`). It keeps the seed so a shape redraws the same, and "advances" it for the next new shape (`:49-52`; `style/mod.rs:76-80`). It widens bounds by a fixed 20 px for rough shapes (`roughoptions.rs:45-47`). rnote does not expose roughness or bowing; it uses roughr defaults (Code: `style/rough/mod.rs:18-28`).
- **Smooth** pen paths have variable width. Each segment gets a start and end width from the pressure, through a pressure curve: const, linear, sqrt, cbrt, pow2, pow3 (Code: `style/mod.rs:324-360`; `style/smooth/mod.rs:244-290`). Curves are split into short lines first.
- **Textured** draws many small elliptic dots along the stroke, density 5 by default, radii about 1.2 x 0.3 plus 10% of the width, from a seeded distribution (Code: `style/textured/texturedoptions.rs:11-53`). This is the pencil look.
- Brush styles are marker (a highlighter layer), solid and textured (Code: `rnote-engine/src/pens/pensconfig/brushconfig.rs:23-30`, `:121`).
- Input smoothing uses Google's ink stroke modeler (`ink-stroke-modeler-rs`) (Code: `builders/penpathmodeledbuilder.rs:9`). That smooths the user's pen, not generated ink.

Portable to Lua on KOReader's blitbuffer:

| rnote idea | Port? | Notes |
| --- | --- | --- |
| Rough shapes with a stored seed | Yes | Rewrite from the rough.js article and MIT rough.js, not from rnote. |
| Hachure and cross-hatch fills | Yes | Scan-line fill of a polygon at an angle (see section 4). |
| Pressure curve to width | Yes | A one-line function. For generated ink we fake "pressure" (thicker on down-strokes, thin at stroke ends). |
| Variable-width segments | Partly | Stamp squares of changing size; good enough at 300 ppi (Guess). |
| Textured pencil dots | Yes, but skip | Grey dots need the slower `ui` refresh, and the effect is invisible after DU (section 7). |

## 4. Sketchy widgets: technique and a Lua port

The rough.js method (Doc: https://shihn.ca/posts/2020/roughjs-algorithms ; options https://github.com/rough-stuff/rough/wiki ; MIT, https://github.com/rough-stuff/rough):

- **Roughness.** Every point moves to a random spot inside a small circle. Default `roughness` 1; 0 is a perfect shape.
- **Bowing.** A line becomes a curve through the two jittered end points and two jittered points near 50% and 75%. The offset grows with line length. Default `bowing` 1.
- **Double stroke.** Each line is drawn twice with different jitter, like a hand going back over it. Excalidraw turns this off for dashed lines (`disableMultiStroke`) (Code: https://github.com/excalidraw/excalidraw/blob/master/packages/element/src/shape.ts).
- **Hachure fill.** Rotate the polygon by the hachure angle, run horizontal scan lines every `hachureGap` (default 4 x stroke width), rotate the segments back, draw each as a rough line. Cross-hatch = a second pass at +90 degrees.
- **Seed.** Same seed, same shape, even at another size (Doc: https://roughjs.com/posts/release-4.0).
- **Excalidraw** stores a seed per element, lowers roughness for small elements (under 20x50 px), and uses `preserveVertices` so corners stay put at low roughness (Code: `shape.ts`, `adjustRoughness`, `generateRoughOptions`).

Hand-drawn check mark: two rough segments, short down-stroke then a longer up-stroke, a slight overshoot at the end. A cross: two rough diagonals. A "circled" choice: an ellipse that does not close, start and end overlapping by 10-20 degrees, like rough.js ellipses with `curveFitting` below 1.

Why the seed matters on e-ink. If jitter changed on every repaint, every redraw would move every line by a few pixels. Each refresh would then touch more pixels, show visible shimmer and leave more ghosting (Guess, from how DU and AUTO update only changed pixels; see `refresh-policy.md` section 1). With a fixed seed per component, a repaint of unchanged content changes no pixels. The seed must come from the component's identity and its role (for example "Card frame"), never from its position, so a layout shift does not reshuffle the strokes.

Port to Lua (pure, Lua 5.1 / LuaJIT / 5.4, no bit operators):

```lua
-- Park-Miller generator: exact in doubles, no bit ops.
local function rng(seed)
  local s = seed % 2147483646 + 1
  return function()
    s = (s * 16807) % 2147483647
    return s / 2147483647
  end
end

-- Seed from a component id and a role, e.g. "card:3/frame".
local function seed_of(key)
  local h = 7
  for i = 1, #key do h = (h * 31 + key:byte(i)) % 2147483647 end
  return h
end

-- One rough line as a polyline: jittered ends, bowed middle.
local function rough_line(r, x1, y1, x2, y2, rough, bow, out)
  local len = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)
  local j = rough * math.min(2, len / 200 + 0.5)   -- less jitter on short lines
  local function d() return (r() - 0.5) * 2 * j end
  local nx, ny = (y1 - y2) / (len + 1e-9), (x2 - x1) / (len + 1e-9)
  local b = bow * rough * len / 200 * (r() - 0.5) * 2
  out[#out + 1] = { x1 + d(), y1 + d(),
                    x1 + (x2 - x1) * 0.5 + nx * b + d(), y1 + (y2 - y1) * 0.5 + ny * b + d(),
                    x1 + (x2 - x1) * 0.75 + nx * b * 0.6 + d(), y1 + (y2 - y1) * 0.75 + ny * b * 0.6 + d(),
                    x2 + d(), y2 + d() }
end
```

The host then smooths each polyline (Catmull-Rom or a quadratic through the points) and stamps it. The constants above are a starting point, not tuned (Guess).

Drawing on KOReader. The blitbuffer has `paintRect`, `paintCircle`, `paintBorder`, `paintRoundedRect`, but no line or path call (Code: `K/base/ffi/blitbuffer.lua:1704`, `:1948`, `:2096`, `:2169`; I listed every `paint*`/`draw*` method). The pencil plugin draws a thick line by stamping a `width x width` square every `width/2` px (Code: `I/pencil-fork/pencil.koplugin/main.lua:3686-3706`; `lib/geometry.lua:109-112`). We do the same. No anti-aliasing: pure black ink suits `fast` and `a2` refreshes (section 7).

## 5. Fonts and stroke data we may ship

Handwriting outline fonts (for KOReader's normal text path):

| Font | Variation built in | License | Notes |
| --- | --- | --- | --- |
| Caveat | `calt` cycles base, `.ss01`, `.ss02` forms by context (Measured: GSUB lookup 3, 96 chaining subtables, nested lookups map to `.ss01`/`.ss02`) | OFL-1.1 (Measured: name table) | Used by pen-pal and Muse. Condensed, so it fits cells. Variable font (has `fvar`/`gvar`); KOReader will use its default instance (Guess). |
| Playpen Sans | "seven different glyphs for each character", a shuffler so no shape repeats nearby (Doc: https://fonts.google.com/specimen/Playpen+Sans/about) | OFL-1.1 (https://github.com/TypeTogether/Playpen-Sans) | A print hand. Best candidate for labels and numbers. Not measured locally. |
| Dancing Script | `init`, `fina` forms, no `calt` (Measured) | OFL-1.1 | Connected cursive; harder to read small. Used by riddle and Inka. |
| Patrick Hand | no `calt`, no `tnum` (Measured) | OFL-1.1 | Clear print hand; same shape every time. |
| Kalam, Gochi Hand, Indie Flower | no `calt` (Measured) | OFL-1.1 | Gochi has only `liga`. |
| Virgil (Excalidraw's first font) | not checked | OFL-1.1 (`gh api repos/excalidraw/virgil`) | Excalifont's own file says "All rights reserved"; license unclear, do not ship. |

KOReader applies these features. `font.lua` sets `hb_features = { "+kern", "+liga" }` on top of HarfBuzz defaults, and its comment lists `calt` among features HarfBuzz may enable (Code: `K/frontend/ui/font.lua:350-365`). `xtext.cpp` passes them to `hb_shape` (Code: `xtext.cpp:613-640`, `:894`). HarfBuzz enables `calt` by default for horizontal text (Claim: https://harfbuzz.github.io/shaping-opentype-features.html). To verify on the emulator: write "aaaa" in Caveat and check the forms differ.

Single-stroke fonts (polylines, for drawn and animated text):

| Font | Style | License |
| --- | --- | --- |
| Hershey (scripts, cursive, sans) | 1960s plotter fonts; "scripts" is a joined cursive | Free for any use if the Hershey/Hurt acknowledgement travels with the data and it is not converted to the NTIS format (Claim: https://www.signcustomiser.com/posts/general/single-line-fonts , quoting Inkscape's files) |
| EMS fonts (EMS Allure, EMS Casual Hand, EMS Felix, EMS Delight, ...) | Single-line versions of Google script and hand fonts | OFL-1.1 (Doc: https://gitlab.com/oskay/svg-fonts) |
| Relief SingleLine | Clean sans, not handwriting | OFL-1.1 (https://github.com/isdat-type/Relief-SingleLine) |

EMS Casual Hand and EMS Allure are the most hand-like (Guess, from names and their source fonts; not viewed). They are SVG fonts; a build-time tool in `tools/` would convert them to a Lua table of polylines.

## 6. Options compared

Realism and cost columns are Guesses unless a source is given. "Kobo CPU" is the Libra Colour's MediaTek SoC (`refresh-policy.md` line 4).

| Option | Realism | Cost on the Kobo | E-ink refresh fit | Legibility for UI text | License | Effort |
| --- | --- | --- | --- | --- | --- | --- |
| (a) Handwriting TTF through KOReader text (Caveat, Playpen Sans) | Good. `calt` variants hide repetition. Uniform stroke, no wobble. | Lowest. FreeType glyph cache. | One-shot `ui` per block. Reveal line by line with `fast` then one `ui` (pen-pal method). | Good for Playpen Sans and Patrick Hand at normal sizes; Caveat needs a larger size (Guess). | OFL fonts; ship `OFL.txt`. | 0.5 day |
| (a+) Same TTF, skeletonised and replayed (riddle, Muse) | Best "writes itself" look on device. Uniform pen width. | Thinning per line on device; Guess tens of ms per line in LuaJIT. | Pure black strokes, ideal for `fast`/`a2` animation. | Same as the font, but thin strokes lose weight at small sizes. | Algorithm is public (Zhang-Suen); riddle is MIT if we borrow. | 1-1.5 days |
| (b) Single-stroke vector font (Hershey scripts, EMS) as pen strokes | Fair. Hershey looks mechanical; add penecho-style wobble, slant, lift and spacing jitter. | Low to medium: each glyph is 10-40 points, stamped. | Ideal for animation; pure black. | Weak for small text and digits (Guess). | Hershey notice or OFL. | 1 day plus a converter in `tools/` |
| (c) Neural synthesis on the Mac (Graves RNN server) | Highest, varies like real writing. | None on device; strokes arrive as data. | Ideal for animation. | Poor for UI: unstable seeds, limited alphabet, 75-char lines in the reference code. | X-rayLaser toolkit MIT; weights not checked; sjvasquez unlicensed. | 2+ days; "under five seconds" per short text (Doc: Inka) plus network. |
| (d) The user's own hand, captured with the Kobo pen | Very personal. Glyph seams show unless letters are print style. | Low; same as (b). | Same as (b). | Depends on the user. Risk: answers look like the user's own notes, which pen-pal avoids on purpose (`page-answers.h:16-18`). | User's own. | 1.5-2 days: capture boxes, normalise, store. |
| (e) Rough widget geometry (rough.js idea, seeded) | High for boxes, rules, checks, hatching. | Medium: Guess a few thousand stamps per widget; measure. | Pure black; static after first draw, so `ui` or `fast`. Seeds keep repaints identical. | Rules and boxes do not hurt legibility if roughness stays low inside tables. | Own code, idea from MIT rough.js. | 1 day |

## 7. Refresh fit

From `refresh-policy.md`:

- `fast` (DU) and `a2` never block KOReader; DU is "any to B/W" and leaves new grey content as is; A2 is B/W to B/W only (lines 18-24, 62-63).
- Every refresh rect is widened to a multiple of 16 px (line 52).

So:

- Stroke-drawn ink (options a+, b, c, d, e) is pure black with no anti-aliasing. It fits `fast`, and `a2` for the animation itself.
- Anti-aliased TTF text (option a) has grey edges. If we reveal it with `fast`, the edges may stay wrong. Finish each paragraph with one `ui` refresh of its box (Guess; test on device).
- Rough shapes overshoot their box. Widen every dirty rect by the maximum jitter plus half the stroke width. rnote uses a fixed 20 px (`roughoptions.rs:45-47`); we can compute it.
- Keep ink black. Colour needs `partial` or `full` with dither, which block (lines 18-22), and Kaleido colour is only 150 ppi.
- Animation must never hold back streaming. If new content arrives, finish the current stroke batch at once and move on (Guess; a design rule).

## 8. Legibility limits: what stays crisp

- **Numbers in tables and Metrics.** Use the print hand (Playpen Sans or Patrick Hand), not Caveat or Dancing Script. Neither Caveat nor Patrick Hand has tabular figures (Measured: no `tnum`), so right-align numeric cells instead of relying on equal digit widths. If digits still read badly on the device, fall back to the normal UI font for numeric cells only.
- **Small text.** Below about 9 pt, use the print hand with roughness 0 for nearby rules (Guess; test).
- **Table rules.** Low roughness (about 0.3), single stroke, no bowing on short cell borders. Excalidraw also lowers roughness for small elements (`shape.ts`, `adjustRoughness`).
- **Tap targets.** Hit-test the ideal rectangle, never the jittered outline. Keep targets at least about 7 mm, about 83 px at 300 ppi (Guess, from common touch guidelines).
- **Fills.** Hatching replaces grey fills. Keep hatching out from under text: hatch only bars and the space around a label, or use a double outline instead.
- **Chart data.** Jitter must not move data. Keep bar tops and line vertices exact (rough.js `preserveVertices`), jitter only the stroke between them.

## 9. Where it fits in our layers

Confirmed: it is a text and shape **style in the e-ink adapter**, plus an optional stroke-animation feature. Reasons:

- The core never draws (`CLAUDE.md`, "Layers"). The look is the adapter's job: "look, refresh policy, pen input, pages" (`docs/NOTES.md:71`).
- The geometry is pure maths, so it belongs in the adapter, which any e-ink host can reuse. Only stamping pixels and FreeType text are host work.

Proposed split (planned, nothing exists yet):

| Layer | Owns |
| --- | --- |
| e-ink adapter, `hand` style module | `line`, `box`, `ellipse`, `check`, `cross`, `hatch`, `underline` → polylines with a width; `text(role, string)` → a text run with a font role (`hand_prose`, `hand_label`, `data`); seeding by component id and role; roughness per context; optional stroke font layout for animation |
| e-ink adapter, refresh policy | dirty rect + margin, `fast` for strokes, `ui` to settle grey text |
| `hosts/koreader/` | maps font roles to TTF files; stamps polylines on the blitbuffer; draws text with KOReader's text widgets |

Who chooses the style: **the adapter, by component type and existing props.** OpenUI's library stays unchanged (`docs/NOTES.md:72`), so there is no "handwritten" prop. Existing props already carry enough meaning, for example `Text.variant` heading or body and `Button.variant` primary or secondary (Measured: `tests/fixtures/openui-1.0/library.json:44`, `:72`). A user setting in the host can switch the whole look between "hand" and "print".

Starting map (to tune on the device):

| Component | Hand style |
| --- | --- |
| Text (body) | `hand_prose` (Caveat) |
| Text (heading) | Caveat, larger, with a rough underline |
| Card | rough box, double stroke, no fill |
| Button primary / secondary | double-stroke box with thicker ink / single rough box; label in `hand_label` |
| Tag | an open ellipse around the word |
| Input | a rough line to write on (fits pen input) |
| Select, choice chips | label in `hand_label`; chosen item circled or ticked |
| Checkbox | rough square plus hand check mark |
| Table | rules at roughness 0.3; header in `hand_label`; numbers right-aligned in `hand_label` or `data` |
| Metric | value large in `hand_label`, caption small |
| Chart | rough axes; bars as rough boxes with hachure; lines through exact data points |
| Stack | nothing drawn |

## 10. Recommendation for 20 Dec

Build in this order. Each step stands alone, so the demo improves even if a later step is dropped.

1. **Hand fonts first (half a day, low risk).** Font roles in the adapter; Caveat for prose, Playpen Sans for labels and data (Patrick Hand if Playpen Sans reads badly). Ship the OFL texts. This alone gives the penecho look, and better, because Caveat varies its letters.
2. **Rough widget geometry (one day).** The `hand` module with seeded `line`, `box`, `ellipse`, `check`, `hatch`, and a host stamp function. Apply it to Card, Button, Input, Table rules, choice chips and Chart. This is new: no prior e-ink project draws widgets by hand.
3. **"Writes itself" reveal (half a day).** Reveal answer text line by line with `fast`, then one `ui` per paragraph, as pen-pal does. Draw rough boxes stroke by stroke with `fast`; they are pure black.
4. **Only if time remains:** skeletonise Caveat lines and replay them stroke by stroke, as riddle does (MIT, port with credit).

Do not build for the deadline: neural synthesis (needs a server, a few seconds per reply, unclear weights license) and the user's own handwriting (capture tool, and answers could be mistaken for the user's notes).

Keep it behind the adapter's style switch, because the Renderer track is judged on spec coverage, streaming and code (`docs/NOTES.md:9`). The hand look is demo polish. It must not touch the core.

## 11. Not verified, to test

- Caveat's `calt` alternates actually show in KOReader (emulator check: "aaaa" and "llll").
- Cost of stamping a full screen of rough widgets on the Kobo. Measure the time of one full repaint in the emulator first, then on the device.
- Whether a `fast` reveal of anti-aliased text needs the settling `ui` refresh.
- Legibility of Caveat and Playpen Sans at table sizes on the 300 ppi panel.
- How EMS Casual Hand and Hershey scripts look; I did not render them.

## 12. Proposed design system for the e-ink adapter

Everything in this section is a **proposal** unless a source is given. Sizes are in device pixels on the 300 ppi black-and-white layer: 1 mm is about 11.8 px, 1 pt is about 4.2 px. Tune every number on the real device.

The rule behind all of it: every widget draws through the `hand` module with these tokens, and nothing else draws ink. Then the look stays the same across components.

### 12.1 Tokens

**Pens (stroke widths).** Three pens only.

| Token | Width | Used for | Source or reason |
| --- | --- | --- | --- |
| `pen.fine` | 2 px (0.17 mm) | hatching, table rules, chart gridlines, Separator | rough.js draws hachure at half the stroke width by default (`fillWeight`, https://github.com/rough-stuff/rough/wiki) |
| `pen.medium` | 3 px (0.25 mm) | card and input frames, chart axes, check boxes, circles | Inka asks its synthesis server for 0.30 mm ink (`I/inka/docs/design/handwriting-server-setup.md`, request example) |
| `pen.bold` | 5 px (0.42 mm) | check marks, primary button frame, heading underline, the line of a LineChart | riddle writes with a round brush of radius 2 (about 5 px wide) at 96 px text (Code: `I/riddle/src/main.rs:41`, `:602`) |

Stroke-drawn ink is pure black and not anti-aliased, so it suits `fast` refreshes (section 7).

**Roughness.** One base level, scaled down where precision matters.

| Token | Value | Used for | Source |
| --- | --- | --- | --- |
| `rough.frame` | 1.0, double stroke, bowing 1 | cards, buttons, inputs, tags, check boxes | rough.js defaults: roughness 1, bowing 1, two strokes per line (https://shihn.ca/posts/2020/roughjs-algorithms) |
| `rough.rule` | 0.4, single stroke, no bowing | table rules, chart axes, Separator | Excalidraw lowers roughness for small elements and turns off the double stroke for non-solid lines (`shape.ts`, `adjustRoughness`, `generateRoughOptions`) |
| `rough.data` | 0 at data points | bar tops, line vertices, scatter points | rough.js `preserveVertices` (wiki); proposal: data must not move |
| max offset | 2 px x roughness | clamp for every jittered point | rough.js `maxRandomnessOffset` default 2 (Excalidraw's copy of the generator, `packages/sloppy/src/generator.ts`) |

Small elements (under about 20 x 50 px) use half the roughness, as Excalidraw does (`shape.ts`, `adjustRoughness`).

**Seeding rule.** `seed = hash(statement name .. "/" .. role .. "/" .. index)`, for example `"card3/frame/0"`. The statement name is the OpenUI Lang variable that defines the component, so it stays the same while the answer streams. Never use position or time. A repaint then changes no pixels (section 4). rnote also stores one seed per shape (`I/rnote/crates/rnote-compose/src/style/rough/roughoptions.rs:25-27`).

**Spacing scale.** 12, 24, 36, 48, 72 px (1, 2, 3, 4, 6 mm). Inner padding of a frame is at least 24 px, so the jitter (up to 2 px) plus the pen never touches text. Gap between blocks is 36 px. Page margin is 48 px.

**Type scale.** Two hands and one fallback.

| Role | Font | Size | Used for |
| --- | --- | --- | --- |
| `type.prose` | Caveat | 54 px (about 13 pt) | answer text, Text body, Callout text |
| `type.heading` | Caveat, bold instance if available | 72 px (about 17 pt), plus a `pen.bold` underline | Text heading, CardHeader title |
| `type.label` | Playpen Sans (or Patrick Hand) | 42 px (about 10 pt) | buttons, form labels, choices, tags, table headers, chart labels |
| `type.data` | Playpen Sans (or Patrick Hand) | 38 px (about 9 pt) | table cells, axis numbers, Metric captions |
| `type.data.fallback` | the KOReader UI font | 38 px | numeric cells only, if handwritten digits read badly on the device |
| `type.code` | the KOReader monospace font | 34 px | CodeBlock; code must stay exact |

Caveat looks smaller than a print font at the same size, so it is set larger (Guess, from its small x-height; test).

**Palette (Kaleido 3).**

- **Ink:** black only, by default. Colour on Kaleido 3 is 150 ppi, and colour waveforms are used only by the blocking `partial` and `full` refreshes (`refresh-policy.md`, lines 18-22).
- **Greys:** only in static areas that settle with a `ui` refresh. DU turns light grey white (`refresh-policy.md`, line 63), so no grey in anything drawn with `fast`.
- **Accent:** none by default. Proposal: one optional dark accent (for example a deep blue, like penecho's default AI ink colour `#2563eb`, `I/penecho/public/app.js:2392`) for one purpose only: the AI's selection marks (circled choice, tick). Large marks only, never text.
- **Fills:** hatching instead of fills. `hatch.light` = lines at -41 degrees every 4 x pen (rough.js defaults: angle -41, gap 4 x stroke width, wiki). `hatch.cross` = the same plus +49 degrees. `hatch.dense` = every 2 x pen. Series in a chart differ by hatch pattern, not by colour.

### 12.2 Components

Component names are from the official library (`I/openui/packages/react-ui/src/genui-lib/`, commit `d347e54`). The adapter picks the style from the component type and its existing props. No new props.

| Component | Looks like | Hand or print |
| --- | --- | --- |
| Text (body) | plain lines of `type.prose`; no frame | hand |
| Text (heading), CardHeader | `type.heading` with a `pen.bold` rough underline under the first line only | hand |
| Card | `rough.frame` box in `pen.medium`; no fill, no shadow | frame hand; content by its own rules |
| Button (primary) | double box in `pen.bold`, label in `type.label` | hand; label print hand |
| Button (secondary) | single box in `pen.medium` | as above |
| CheckBoxGroup / CheckBoxItem | rough square, 48 px, `pen.medium`; checked = a `pen.bold` tick that overshoots the box a little | hand; label print hand |
| RadioGroup, Select, SelectItem, choice chips | each option as `type.label`; the chosen one circled with an open ellipse (start and end overlap) | hand; label print hand |
| SwitchGroup | drawn as a check box; a switch shape adds no meaning on paper | hand |
| Input, TextArea | a `rough.rule` line to write on (TextArea: one line per expected row), label above in `type.label` | hand; the user's own ink is the value |
| Slider, DatePicker | skip or show as text with the value, per section 9 of `constrained-surfaces.md` | print hand |
| Tag | an open ellipse around the word in `pen.medium`. Variant `success` adds a small tick, `danger` a small cross, `warning` an exclamation mark; `neutral` and `info` add nothing (variants: `Tag/index.tsx:25`) | hand; word print hand |
| Callout | a rough left bar in `pen.bold` and the text in `type.prose`; no box | hand |
| Separator | one `rough.rule` line, `pen.fine` | hand |
| Metric, Kpi | value in `type.label` at 2x size, caption in `type.data` | print hand |
| Table | outer box `rough.rule` in `pen.medium`; inner rules `pen.fine`; header in `type.label`; cells in `type.data`; numbers right-aligned | rules hand; text print hand |
| CodeBlock | rough box in `pen.fine`; code in `type.code` | print |
| BarChart, HorizontalBarChart | rough axes (`rough.rule`); bars as rough boxes with `hatch.light`, exact tops; values as `type.data` labels | hand; labels print hand |
| LineChart | rough axes; the data line in `pen.bold`, exact at every point; one hatch-free line per series, told apart by dash or marker shape | hand |
| AreaChart | as LineChart, with `hatch.light` under the line | hand |
| ScatterChart | small hand crosses at exact points | hand |
| PieChart, RadialChart, RadarChart, SingleStackedBarChart | sorted horizontal bars with percentages (the pie fallback already decided, `constrained-surfaces.md` section 9); single stacked bar stays a bar with hatched segments | hand |
| Image | drawn as is inside a `pen.fine` rough frame | n/a |

### 12.3 Relevant graphics

- **Every stroke stands for something.** It is a component frame, a rule, a mark or data. No doodles, no textures, no shadows, no ornaments. Proposal; it also keeps refreshes small.
- **Chart type follows the data shape.** The model chooses the component, and the adapter keeps that choice, with these exceptions (proposal, building on `constrained-surfaces.md` section 9):
  - parts of a whole (Pie, Radial) → sorted bars with percentages, as Slack's fallback does;
  - many categories or long labels → horizontal bars (pi-openui does this, `constrained-surfaces.md` section 9);
  - an ordered x axis (dates, steps) → keep the line;
  - over 20 points or 12 slices → clip, as Slack does (`constrained-surfaces.md` line 51).
- **Marks carry meaning, once.** Tick = done or yes; cross = no or error; circle = chosen; underline = heading. Do not reuse a mark for decoration. Proposal.
- **Icons only when the model sends one.** Draw an `Icon` only if the hand set has a matching mark (tick, cross, arrow, exclamation). Otherwise show its label text or skip it. No icons added by the adapter. Proposal.
- **Emphasis by weight, not colour.** Use `pen.bold`, a double frame or an underline. Colour is the one optional accent for AI selection marks only.
- **Legibility wins over style.** If a rule in this section makes text harder to read on the device, drop the hand style for that element and keep print. Section 8 lists the cases.
