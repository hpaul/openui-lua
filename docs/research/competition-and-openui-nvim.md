# Competition map and openui-nvim deep dive

Date of research: 11 Dec 2026. Method: `gh search repos` (about 100 queries), `gh api` for file trees and READMEs, web search, and a shallow clone of openui-nvim. No code from other repos was run. All claims about test results come from READMEs and code, not from runs.

Clone used for file:line citations: github.com/Xuefeng-Zhu/openui-nvim (commit 1031da3, 11 Dec 2026).

## Part 1. The competition

### Short answer

- Nobody has an e-ink, Kobo, KOReader, reMarkable, Kindle, stylus or handwriting OpenUI renderer. Verified for GitHub as of 11 Dec: repo searches for "OpenUI Lang e-ink / Kobo / reMarkable / stylus", "openui koreader", "openui eink", "openui kindle", "openui pen", "openui handwriting", and code searches for `"OpenUI Lang"` with koreader, e-ink, eink, remarkable, kindle, stylus, handwriting all returned nothing. Also none of the ~35 README files I read mention e-ink, Kobo, KOReader, reMarkable, Kindle or stylus.
- Caveat: GitHub search only sees public, indexed repos. People who have not pushed yet (entries are open until 20 Dec) are invisible. This is the main unknown.
- The public leaderboard is not open yet. https://www.burnthechat.com/leaderboard/ says "The leaderboard opens soon" (fetched 11 Dec).
- Lua overlap exists but is not on our surface: `openui-nvim` (Lua, Neovim), `openui-love2d` (Lua, game engine), `openui-roblox` (Luau). None runs on e-ink.
- Closest "pen" idea: `AswinWebDev/inkform` (draw with mouse or pen, Blender builds 3D). Application track, Blender, not a renderer for a pen device.

### Context from the contest site

- Renderer track is judged on spec coverage, streaming quality, and the code. https://www.burnthechat.com/ (Renderer card).
- The site lists Vim, Go, Godot, Blender and Unity as "your stack is next". Those are exactly where the crowd went (see table).
- Entry needs a public X or LinkedIn post tagging @openuidev. Many people also use the 1.0 fixture suite as their score card (59 level-1 programs, 12 level-2 interactions, 4 streaming fixtures).

### Table of relevant repos

"Conf." is the claim in the README, not something I measured. "Tests" counts files with test-like names in the git tree, so it is only a rough maturity hint. Dates are from GitHub (created / last push).

| Repo | Created / pushed | Stars | Track | Surface, language | Conformance claim | Maturity | Overlap with us |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Xuefeng-Zhu/openui-nvim | 11 Dec / 11 Dec | 0 | Renderer | Neovim floating windows, Lua | 59/59 L1, 12/12 L2, 4/4 streaming | about 5,000 lines core, CI on 3 Neovim versions, stylua, luacheck | Lua. Strongest Lua core. No e-ink |
| Xuefeng-Zhu/openui-roblox | 11 Dec / 11 Dec | 0 | Renderer | Roblox GUI, Luau | 59/59, 12/12, 230/230 total | 256 files, CI | Luau (near Lua). No e-ink |
| Xuefeng-Zhu/openui-godot, -emacs, -minecraft, -obsidian, -figma | 10 to 11 Dec | 0 | Renderer / wildcard | Godot, Emacs, Minecraft, Obsidian, Figma | 59/59, 12/12 (Emacs also 144/144 fixture bytes) | 186 to 256 files each, CI | None. Same author, same method, one core per host (7 entries) |
| Alvinagustus/openui-love2d | 10 Dec / 10 Dec | 0 | Renderer | LÖVE 2D, Lua | no 59/59 claim (README shows "80/100" only) | 22 files, no CI, needs a Node bridge | Lua only. Weak |
| DrDanielGrace/openui-godot | 11 Dec / 11 Dec | 0 | Renderer | Godot 4, GDScript | 64/64 + 12/12 | 182 files, no CI | None |
| Pranav-Karra-3301/openui-godot | 11 Dec / 11 Dec | 0 | Renderer | Godot 4 | 59/59, 12/12, 1.0/1.1 | 389 files, CI | None |
| Chinteyley/openui-godot | 11 Dec / 11 Dec | 0 | Renderer | Godot 4, 28 controls | 59/59 | 207 files, no CI | None |
| himanshu748/openui-blender | 9 Dec / 10 Dec | 0 | Renderer | Blender, Python | 59/59, 12/12 | 190 files, few tests, no CI | None |
| Marc-Dvci/blender-lang | 10 Dec / 10 Dec | 0 | Renderer | Blender, Python | 59/59, 12/12 | 311 files, CI | None |
| NgDG24/openui-tui | 10 Dec / 10 Dec | 0 | Renderer | Terminal, Python | "71/71 official" on 1.1, 59/59, 12/12 | 196 files, no CI | None. Terminal, but not e-ink |
| Markgatcha/go-lang | 11 Dec / 11 Dec | 1 | Renderer | Terminal, Go, zero deps | 59/59 L1, 12/12 L2 | 212 files, CI | None |
| Nirikshak01/openui-vi, openui-go | 8 to 9 Dec | 0 to 1 | Renderer | Vim-style terminal (Python), Bubble Tea (Go) | 59/59 (vi) | 87 and 43 files | None |
| ganeshmshetty/openui-gpui, haowjy/openui-gpui, sameerbandaru/gpui-openui | 8 to 11 Dec | 0 to 1 | Renderer | Rust GPUI | 59/59 (ganesh) | 310 files with CI (ganesh); others small | None |
| adityavardhansharma/openui-zig | 10 Dec / 11 Dec | 0 | Renderer | Zig, native renderers | 59/59, 12/12 | 224 files, CI | None |
| spjoes/openui-3ds | 10 Dec / 10 Dec | 0 | Renderer | Nintendo 3DS, C++17 | 59/59 | 39 files, CI | Small embedded handheld. Not e-ink |
| itsolaph/openui-qt | 9 Dec / 9 Dec | 0 | Renderer | Qt6 PySide6 | 59/59, 12/12 | 178 files | None |
| mevlanayalcin/openui-imgui | 11 Dec / 11 Dec | 0 | Renderer | Dear ImGui, C++20 | 86/86 (their own count) | 58 files, no CI | None |
| aoyamari/rillbuf | 11 Dec / 11 Dec | 0 | Renderer | Emacs, Emacs Lisp | 59/59, 12/12 | 124 files, no CI | None |
| ivarunchaudhary/openui-textual | 11 Dec / 11 Dec | 0 | Renderer | Textual TUI, Python | none stated | 236 files, CI | None |
| MandalorianBatman/openui-solid | 10 Dec / 11 Dec | 1 | Renderer | Solid 2, TypeScript | 82 components | 375 files | None. Has a YouTube demo already |
| vroby65/kittyui, phileas98/openui-terminal, hieple7985/openui_renderer_unity, vishxrad/openui-minecraft, R-o-h-t/openui-renderer | 7 to 11 Dec | 0 to 1 | Renderer | Kitty terminal, terminal, Unity, Minecraft, unknown | none stated | small to medium | None |
| AswinWebDev/inkform | 11 Dec / 11 Dec | 0 | Application | Draw with mouse, finger or pen, Blender builds 3D | 16/16 own tests | 150 files | Pen word only. Not a renderer, not e-ink |
| wenod/openui-lang, FireBird1998/openui-rs | 3 Dec; 16 Oct | 5; 3 | Not an entry (before contest, already in the OpenUI integrations list) | Rust | passes official suite (wenod) | wenod 181 files, CI; openui-rs large | Reference ports, not competitors |
| Application-track repos (backlog-triage, learn-anything, tote-ui, splitscreen, oikos, spotter, and about 15 more) | 3 to 11 Dec | 0 to 2 | Application | Web | n/a | n/a | Different track |

I did not list every web demo repo. The table covers the Renderer-relevant ones I found. Pre-contest ports (Rails, Flutter, .NET, SwiftUI, EffectUI, pi-openui) are in the search output and are not competitors for the prize.

### Strongest Renderer-track competitors

My judgment, with the reasons:

1. **Xuefeng-Zhu family** (nvim, roblox, godot, emacs, minecraft, obsidian, figma). Seven repos in two days, each with CI, the full 59/59 + 12/12 fixture run, and a README written to the judging criteria. This is the most polished and the broadest group (my judgment). Biggest threat on "spec coverage" and "the code".
2. **Pranav-Karra-3301/openui-godot** and **Marc-Dvci/blender-lang**. Full fixtures, CI, large codebases.
3. **ganeshmshetty/openui-gpui** and **adityavardhansharma/openui-zig**. Full fixtures, CI, native stacks.
4. **MandalorianBatman/openui-solid**. Already has a public demo video and a post.
5. **Markgatcha/go-lang**, **NgDG24/openui-tui**. Good conformance claims, terminal surface.

Where we differ: all of these draw on a screen with a mouse or keyboard. None targets a physical e-ink device with a pen. Judges value "somewhere it doesn't run yet", and a real Kobo on video is a clear difference. Everyone else is on the same 59/59 scoreboard, so conformance alone will not separate us. A guess: streaming quality on e-ink (few, batched refreshes) is where we can score.

### Unchecked

- X and LinkedIn posts: web search found only `#BurnTheChat` tweets about Blender and Qt (https://x.com/olaph_lol/status/2130739559650742296), and YouTube demos for Solid, Emacs. I could not browse X search itself. Entries may exist there that have no GitHub repo yet.
- Private repos and repos created after my run cannot be seen. One step that would settle it: re-run the same `gh search repos "openui" --created ">=2026-12-01"` on 19 Dec and check the leaderboard once it opens.

## Part 2. Xuefeng-Zhu/openui-nvim

Repo: https://github.com/Xuefeng-Zhu/openui-nvim. MIT, created 11 Dec 2026. Core size: `lua/openui/lang/` is 21 files, 5,063 lines, 140 KB. All paths below are relative to the repo root.

### 1. Does the core depend on Neovim?

**Almost pure Lua. One optional detection of `vim`, nothing else.**

Every `vim` mention inside `lua/openui/lang/`:

- `lua/openui/lang/json.lua:3-9`. `local editor = rawget(_G, "vim")`, `local native = editor and editor.json`, and `M.null = editor and editor.NIL or setmetatable({}, ...)`. This is a soft check. Without `vim`, it builds its own null sentinel.
- `lua/openui/lang/json.lua:258-276` (`M.decode`). If `native` exists and `ordered` is false, it uses `vim.json.decode` and `editor.islist`. Otherwise it falls back to `decode_ordered`, a pure Lua JSON decoder in the same file. The comment at line 260 says the library spec always needs ordered decoding, so the library path never uses `vim.json`.
- The grep `vim\.` over `lang/` finds only the comment at `json.lua:260`. There are no `vim.api`, `vim.fn`, `vim.loop`, `vim.uv` or `vim.schedule` calls in `lang/`.

Other non-portable uses in `lang/`:

- `lua/openui/lang/json.lua:77`. `io.open(path, "rb")` to read files (`M.read`). Standard Lua, fine on KOReader.
- `lua/openui/lang/library.lua:133`. `debug.getinfo(1, "S").source:sub(2):match("^(.*[/])")` to find the bundled `spec/library.json` (used at `library.lua:136`). Works wherever the source path starts with `@`. Guess: works in KOReader plugins, but I did not test it.
- `lua/openui/lang/runtime.lua:13`. `table.unpack or unpack`. Handles 5.1 and 5.2+.
- `lua/openui/lang/tools.lua:31-39`. `pcall(timer.cancel)` and `pcall(request.cancel)`. These are host-supplied callbacks, not Neovim calls.

The repo has a test that enforces this: `tests/standalone.lua:1` asserts `vim == nil`, then loads the core with `package.path` only, streams two chunks, loads a program and checks the root element (lines 8 to 16). The test runner starts it with `luajit` when available (`tests/run.lua:19-27`). CI installs LuaJIT for it (`.github/workflows/ci.yml:24-27`). `NOTES.md:5` calls the core "host-independent Lua 5.1".

### 2. Lua versions

- Target: Lua 5.1 / LuaJIT. `NOTES.md:5` says Lua 5.1. `.luacheckrc:1` sets `std = "luajit"`.
- No `goto` or labels, no `bit.*` / bitwise operators, no `//` integer division, no `utf8.*`, no `string.pack`, no `setfenv`, no `loadstring` in `lang/`. The grep hits for `//` are string comparisons of comment markers (`source.lua:72,100,152`, `validation.lua:116-117`). `utf8` hits are the module's own function `json.utf8` at `json.lua:86`, which builds UTF-8 bytes by hand.
- `ffi` and `jit` are not used. It also avoids Lua patterns for the OpenUI regex feature: it has its own regex engine in `lua/openui/lang/regex.lua` (286 lines).
- The pcall-based Lua 5.4 compatibility looks fine by reading, but the CI only runs LuaJIT. So 5.4 is unverified.

### 3. Streaming and change tracking

- API: `StreamingParser.new(library)`, `:push(chunk)`, `:finish()` (`lua/openui/lang/parser.lua:30`, `199`, `209`). `push` appends to `self.source` and returns a full "provisional program" snapshot (`parser.lua:199-206`). `finish` runs the same compile path as batch `parse` (`parser.lua:209-221`).
- Reuse between chunks: `Parser:update` keeps `self.prefix` (the text already consumed as complete statements) and rescans only the tail (`parser.lua:161-184`). It falls back to a full rescan if the prefix changed or a comment/marker reveals a continuation (`parser.lua:165-168`). `NOTES.md` says "the lexer and parser reuse completed statements across chunks" (`NOTES.md`, Architecture).
- A parse exception becomes a diagnostic `parse-exception` and an empty program, not a crash (`parser.lua:186-197`).
- Runtime: `Runtime:load(program)` evaluates it and calls `render()` (`lua/openui/lang/runtime.lua:151-193`, `246-312`). `render` builds one new `frame` table `{program, root, state, errors, evaluator}` and calls every subscriber with it (`runtime.lua:292-307`), through `pcall`. Subscribe with `Runtime:subscribe(listener)` (`runtime.lua:85-97`).
- **No changeset or diff per chunk.** I grepped `lang/` for `changed`, `diff`, `dirty`, `delta`: no hits except an `epoch` counter (`runtime.lua:70,164,220`) that tracks loads for cancelling stale actions, not diffs. Each frame is a whole new tree. Only error diagnostics are de-duplicated (`Runtime:publish_errors`, `runtime.lua:99-107`, using `json.equal`). The Neovim renderer redraws from the whole frame (`lua/openui/render/init.lua` uses extmarks). For e-ink we would have to compute our own tree diff, to refresh only changed regions.

### 4. Test runner and the 59/59 and 12/12

- Entry: `nvim --headless -u NONE -l tests/run.lua` (`Makefile:5`, `ci.yml:31`). `tests/run.lua` builds `package.path`, then runs `conformance.run`, `regressions.run`, and, when `vim` exists, fixture integrity (if a sibling OpenUI checkout exists), the Neovim renderer suite and the standalone LuaJIT check (`run.lua:12-39`). It prints `name: passed/total` and exits 1 on any mismatch (`run.lua:50-57`).
- Counting: `tests/conformance.lua:204-216` makes three suites. For each fixture file found, it runs the check in `xpcall` and counts pass or fail (`conformance.lua:218-240`). File type decides the suite: `expected.json` or `validation.json` is a level-1 program, `interactions.json` is level-2, `chunks.json` is a streaming fixture (`conformance.lua:233-240`).
- **The count is hard-coded as an assertion.** `conformance.lua:244-247` asserts the totals equal 59, 12 and 4, or fails with "unexpected fixture inventory". So the "59/59" is not a README claim only. The runner fails if the fixture folder does not have exactly those numbers, and if any one fails.
- Streaming check: `byte_boundaries` (`conformance.lua:~180-200`) splits every program at every byte offset, pushes both halves, and requires that `finish()` equals the batch parse. It also feeds one byte at a time. Total splits are printed (the README says 410).
- Fixture source: `tests/fixtures/1.0` is a copy of the official `spec/fixtures/1.0` folder from thesysdev/openui. CI has a separate job that checks out the pinned upstream commit `1d57534909714a1006ad5614444a6bfb3532dc1d` and compares file inventory and bytes (`ci.yml:38-56`, `conformance.lua:~150-175`). That gives the "144/144" line. So the fixtures are not edited. Good evidence.
- Test discovery without Neovim uses `io.popen("find ...")` (`conformance.lua:222-231`). That means the conformance suite itself can run under plain `luajit` on a Unix host, but not on KOReader.
- Not run by me. The repo says the full suite passed on Neovim 0.13 and nightly (`NOTES.md`, Verification). That is the author's claim.
- Other suites: `tests/regressions.lua` (428 lines, 17 cases), `tests/render.lua` (1,870 lines, Neovim renderer, 37 cases).

### 5. Could the core run unchanged in KOReader?

**Almost. Verdict: reusable with no logic changes, but not literally unchanged. Plan for three small items.** This is from reading; I did not run it on KOReader.

Why it likely works:
- No `vim.*` calls (section 1). LuaJIT 2.1 is the target.
- No 5.2+ features (section 2).
- A standalone test already proves it loads without `vim` and streams.

What needs attention:
1. **Module path.** Everything requires `openui.lang.*` (for example `lang/parser.lua:1-7`). KOReader plugins live in `plugins/name.koplugin/`. We must add that folder's `lua/` directory to `package.path` before `require`. A one-line change in our plugin, not in the core.
2. **Library file path.** `library.lua:133` uses `debug.getinfo` to locate `../spec/library.json`. Keep the directory layout (`lua/openui/lang/` next to `lua/openui/spec/`), or load the library explicitly with `LibrarySpec.load(path)` (`library.lua:128`) or `from_json` (`library.lua:120`). Safe either way.
3. **Speed at start.** The library is a 4,518-line JSON file decoded by the pure Lua decoder in order mode (`json.lua:258-276`). Never measured. On a Kobo CPU this might take noticeable time. Guess: fine once, but cache the decoded table or pre-generate a Lua table file. Measure on device.
4. Our license: MIT. Copying is allowed with the notice. The bundled library JSON and fixtures carry upstream MIT notices (`lua/openui/spec/LICENSE`, `tests/fixtures/LICENSE`).

Also needed on our side, not in the core: a tree diff for partial e-ink refresh (section 3), a KOReader widget renderer, pen input, and the async hosting of tools and timers (the core takes host-supplied providers, `tools.lua`).

Contest note: the contest rewards "the code". Vendoring another entrant's core is allowed by MIT, but a judge will see it. Our own core, checked against the same fixtures, is a safer story. Guess; ask the organisers if unsure.

### 6. Code quality

- Structure: clear single-purpose modules: `lexer` 105, `syntax` 272, `parser` 222, `compiler` 307, `evaluator` 419, `runtime` 544, `tools` 436, `values` 343, `json` 378, `library` 356, `regex` 286, `serialize` 239, `validation` 238, `builtins` 222, `source` 176, `references` 173, `interactions` 162, `editing` 63, `headless` 45, `model`, `init` (lines per file from `wc -l`). Public API in `lang/init.lua` (lines 1-33). The biggest files are around 500 lines. Easy to read.
- Comments: sparse but useful. LuaLS `---@class` / `---@field` type annotations on the program and parser types (`parser.lua:6-24`). `runtime.lua` has the most comments (47 comment lines). Most files have fewer than 10. Short doc comments on the public functions.
- Error handling on bad model input: good. Parse exceptions are caught (`parser.lua:186-197`). Evaluator errors are caught per expression (`evaluator.lua:66`, `404`). Listener and handler errors are caught by `pcall` (`runtime.lua:105,303,319,452`). On a renderer failure it keeps the last good view (`runtime.lua`, comment above `render_view`). Bad programs give diagnostics with codes such as `no-root` and `parse-exception`. The fixtures include 13 error cases (`tests/fixtures/1.0/errors/`).
- Tooling: stylua and luacheck run in CI (`ci.yml:57-68`), matrix on three Neovim versions.
- Weak points (guesses): no diff output, no 5.4 CI, bundled library of 82 components decoded at runtime, and `conformance.lua` uses `find` through `io.popen`, so the test runner is Unix-only without Neovim.

## What I could not check

- Whether the openui-nvim core really runs on KOReader's LuaJIT. Not run, by rule. One step that settles it: on our side, copy `lua/openui/lang/` and `lua/openui/spec/` to a scratch folder and run `luajit tests/standalone.lua` and a conformance run there. Because the user said never to run code from other repos, I leave this to the user to approve.
- The real size of competition not yet on GitHub (X, LinkedIn, Discord).
- Star counts are all 0 to 5, so no signal there yet.
