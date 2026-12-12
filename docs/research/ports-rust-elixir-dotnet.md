# Non-JavaScript ports of OpenUI Lang: what to learn for a Lua port

Date: 2026-12-11. Method: shallow clones of the GitHub repositories named below, code read only, nothing run. "Verified" below means I read it in the file named. Pass counts come from reading the test code and CI files, not from running them.

## Short answer

The best model for a dependency-free Lua port is **wenod/openui-lang** (Rust). It is the smallest full port (5,569 lines in `src/`), it has no UI or async code, it keeps the JavaScript number and string rules in one file (`src/js.rs`), its streaming code is 173 lines, and its fixture runner is easy to translate. Use **DeepForgeTech/openui-dotnet** as the second source, for its test design (ECMAScript reference data, hostile-input tests, a guard that every fixture becomes a test). **boxxxie/openui_lang** is not a usable model: its real parser is a 6,084-line Zig native library.

## Comparison table

| | wenod (Rust) | voxell (Rust) | boxxxie (Elixir) | ideia4it (Elixir) | DeepForgeTech (.NET) |
|---|---|---|---|---|---|
| Core size | 5,569 lines in `src/` | 8,192 lines in `crates/openui/src/` | 6,301 Elixir in `lib/` plus 6,084 Zig and 176 C in `native/` | 7,365 in `lib/`; 5,873 without LiveView and prompt | 14,655 in `src/OpenUI.Lang.Core/` |
| Spec level | Language 1.1, fixtures 1.0 | 1.0, "milestone 1" | 1.0 | 1.0 | 1.0 |
| Streaming | Incremental for finished statements, re-parse of the open tail | Same idea; re-prepares whole text each push | Native Zig stream object (cannot be ported) | Same idea; re-prepares whole text each push | Scans only new characters; open tail re-parsed every 1,024 new chars |
| Fixtures vendored | Yes, `tests/fixtures/openui-1.0` (pin 2d9a646) | Yes, `tests/fixtures/openui_1.0` (pin 8d9c4c3) | No. Read from `../../openui/spec/fixtures/1.0`; skipped if missing | Yes, `test/fixtures/openui-spec` (pin 9d73d17) | Yes, `tests/fixtures/1.0` (pin 7df27bc) |
| Pass count (from test code) | 59/59 program, 12/12 interactions | 53 run and pass, 6 deferred; says it claims no level | Unknown. Test exists, no count claimed | 59 program plus 12 interaction tests | 59 program, 12 interaction, plus a char-by-char run of every case |
| CI | GitHub Actions: 3 OSes, clippy, fmt, hostile tests in release | GitHub Actions: check, clippy, fmt, doc, test | None (no `.github`) | GitHub Actions: 2 Elixir versions, credo, dialyzer, a React contract test | GitHub Actions: build, test, pack, publish |
| Edit merge | Yes (`merge.rs`, 77 lines) | No | Yes (`merge.ex`, 95 lines) | Yes (`edit.ex`, 92 lines) | Yes (`ProgramMerger.cs`) |
| Serializer | Yes (155 lines) | No | Yes | Yes | Yes |
| Prompt generator | No | No | Yes | Yes, byte-identical to lang-core 1.0.1 | Yes |
| Runtime (state, queries, actions) | Yes, effects returned to host | Partial, host does the rest | Evaluator only | Yes, pure value with effects | Yes, async session |
| Runtime dependencies | serde, serde_json, indexmap, regex, url, icu_collator | none (thiserror only) | Zig compiler at build time, `:json` from OTP | none (LiveView optional) | none beyond the .NET base library |
| License | MIT, plus upstream MIT in `LICENSE-openui` | MIT or Apache-2.0 | MIT stated in `mix.exs` and README; no LICENSE file in the clone | MIT | MIT |
| Last commit seen | 2026-12-03 | 2026-10-20 | 2026-10-25 | 2026-12-05 | 2026-11-16 |

## wenod/openui-lang (Rust)

**Modules** (`src/lib.rs`): `source` (fences, comments, auto-close), `lex`, `syntax` (expression parser), `parse` (statements to a program), `stream`, `materialize` (references, orphans, validation), `eval`, `builtins`, `js` (JavaScript rules), `value`, `library`, `schema`, `runtime`, `merge`, `serialize`, `message`, `rules` (form validation), `check`, `problem`, `ordered`. `lib.rs` says it is a port of `@openuidev/lang-core`.

**Streaming** (`src/stream.rs`). Finished statements are parsed once and kept in `done`. Only the open tail is closed with `auto_close` and parsed again. A scan state (`depth`, `ternary`, `in_str`, `esc`) finds statement ends, and a statement does not end at a newline if the next line starts with `?` or `:`. `refresh()` calls `prepare(&self.buf)` on the whole buffer for every chunk, so the cost is still O(n) per chunk (verified in the file). A half-written `$name` at the end is held back (`trailing_state`).

**Conformance** (`tests/conformance.rs`, `.github/workflows/ci.yml`). The test walks every area and case folder and fails if fewer than 59 are found. For streaming cases it checks the streamed result and a batch parse of the joined chunks. It handles `validation.json`, `patch.oui` (merge), and round-trip cases. A second test, `any_split_equals_whole`, cuts every fixture program at every character and also feeds it one character at a time. `tests/interactions.rs` covers the 12 interaction cases. The README says 59 of 59 and 12 of 12; I did not run them. CI runs `cargo test --all-targets` and the hostile tests in release.

**Shortcuts and gaps.** No prompt generation. No `dataSources` or provenance (lang-core 1.2.0). Not zero-dependency: uses `regex` for fence and statement-head matching (`source.rs`) and `icu_collator` for `@Sort` (`Cargo.toml`). Limits are small constants: `MAX_STEPS` 1,000,000 (`eval.rs`), `MAX_DEPTH` 200 and `MAX_SIZE` 200,000 (`materialize.rs`), syntax depth 64 (`syntax.rs`), 256 KB program cap in `tests/hostile.rs`.

**Ideas worth copying.**
- `src/js.rs`: JavaScript whitespace, `Number()` parsing, `parseFloat`, `Number::toString`, loose equality, `Math.round` and UTF-16 length, in one file with unit tests.
- `src/ordered.rs`: JSON that keeps key order, because props are positional by key order in `library.json`.
- `tests/conformance.rs`: the `claims` function (each expected error claims one actual error that matches the keys it lists) and the `any_split_equals_whole` test.
- `src/lib.rs` header: one-line description of each module.
- `LICENSE-openui` next to `LICENSE`.

## voxell-tech/openui-rs (Rust)

**Modules** (`crates/openui/src/lib.rs`): `lexer`, `syntax`, `lower` (1,574 lines: checks and resolves the program), `document`, `eval` (1,255), `builtins`, `library` (1,016), `stream`, `source`, `limits`, `diagnostic`, `collate`, `js`, `value`.

**Streaming** (`src/stream.rs`). A batch parse is a stream of one chunk plus finish, so the two cannot disagree. The doc comment says completed statements are kept and the open one is closed and parsed again. `docs/compatibility.md` states that each push re-prepares and re-checks the whole text, O(n) per push, "as in the reference".

**Conformance** (`tests/conformance.rs`, `docs/compatibility.md`). The harness has a `DEFERRED` list. The report says 59 cases: 40 pass, 13 pass level 1 only, 6 deferred (`editing/001`, `002`, `003`, `005`, `006` and `state/005-validation-rules`). It states "the crate does not claim any conformance level". No editing, no serializer, no message protocol, no form state or validation rules. A test checks that signatures derived from the library match the ones in `library.json`.

**Ideas worth copying.**
- `docs/compatibility.md`: a section-by-section support table with Supported, Partial, Host and Not implemented, plus a list of deliberate differences from the reference. This is the most honest status document of the five.
- `Limits` struct (`limits.rs`): `max_depth` 96, `max_nodes` 100,000, `max_steps` 1,000,000, `max_string_bytes` 8 MiB; a string costs one step per 64 bytes; overflow is reported once as `limit-exceeded`.
- `PROVENANCE.md` beside the vendored fixtures: pinned commit and the rule "do not edit them".
- The `DEFERRED` list in the test file, with a reason per entry, instead of silent skips.
- Notable: it names five places where it follows the spec text and not the reference. Our port should decide the same question early.

## boxxxie/openui_lang (Elixir plus Zig)

**Structure.** `lib/openui_lang.ex` is a facade. `Parser.parse` calls `ZigNIF.parse_and_materialize`, and streaming is `ZigNIF.stream_new`, `stream_push` (`lib/openui_lang/parser.ex`). The real lexer, parser, stream buffer and validator are in `native/openui_nif.zig` (6,084 lines) and `native/nif_entry.c`. The Elixir `lexer.ex`, `expressions.ex`, `statements.ex` remain, but the parse path I read does not call them except for `Lexer.normalize_number` and a few helpers (verified by grep over `lib/`). The README says "zero runtime package dependencies", but the build needs the `zig` compiler (`mix.exs`).

**Conformance** (`test/openui_lang_test.exs`). The test generates one test per fixture folder. Fixtures are read from `OPENUI_FIXTURES_DIR` or `../../openui/spec/fixtures/1.0`. If the folder is missing, `@fixtures_available?` is false and zero conformance tests are generated, so a bare checkout runs no conformance tests (verified in lines 6-8 and 109-120). There is no CI and no pass count in the README. I cannot say how many pass.

**Ideas worth copying.** Few. The README sentence "Every extracted string is copied to avoid holding a large chunk" is specific to the BEAM. The `parse_symbols` flat symbol table is a niche feature. Not a model for us.

## ideia4it/openui (Elixir)

**Modules.** `AGENTS.md` has a table that maps each Elixir module to the lang-core TypeScript file it ports: `Parser.Lexer` to `parser/lexer.ts`, `Parser.Expression` to `parser/expressions.ts`, `Parser.Statements` to `statements.ts`, `Parser.Materializer`, `Parser.Validator`, `Stream` to `createStreamParser`, `Edit` to `merge.ts`, `Serializer`, `Prompt`, `Message`, `Runtime.*`. Lexer is 227 lines, parser 287, expression parser 201, statements 164, materializer 416, validator 310.

**Streaming** (`lib/openui/stream.ex`, 174 lines). Struct fields: `buffer`, `held`, `completed_prefix`, `completed`, `final`. Each push prepares the whole buffer, checks that it still starts with `completed_prefix` (if not, it resets), splits off new finished statements, and keeps the open tail. A cut-off statement never replaces a finished one with the same name. `finish/1` returns exactly `Parser.parse(whole_text)`. It also holds back bytes of a split UTF-8 character (`split_incomplete_character`).

**Conformance** (`test/openui/conformance_test.exs`, `test/support/conformance.ex`, `test/openui/fixtures_test.exs`, `.github/workflows/ci.yml`). One test per case id, plus a `+interactions` test per case that has `interactions.json`. `fixtures_test.exs` asserts the pinned commit and exactly 59 cases. The interaction runner is a small fake host that runs effects at once (tools, events, tool calls). CI also runs credo, dialyzer, a build without LiveView, and a contract test that runs the official JS parser and this library over the same programs (`examples/react_app`). README: "passes every case of the 1.0 conformance suite"; I count 59 program plus 12 interaction tests from the code.

**Ideas worth copying.**
- The module-to-reference table in `AGENTS.md`.
- `scripts/sync-fixtures.sh <sha>`: pulls the fixtures at an exact commit with `gh api` and writes `UPSTREAM`.
- Prompt output tested byte for byte against the official one (golden files in `test/fixtures/goldens`).
- The contract test: same programs through the official parser and ours, compared.
- Rule in `AGENTS.md`: "Nothing a model generates may raise to the host." For Lua: wrap the entry points in `pcall` and return a `parse-exception` error.

## DeepForgeTech/openui-dotnet (.NET)

**Modules** (`src/OpenUI.Lang.Core/`): `Syntax/` (`SourcePreparer`, `Lexer`, `Segmenter`, `Parser`, `StatementFacts`), `Semantics/` (`Binder`, `Assembler`, `Evaluator`, `Builtins`, `PropValidator`, `EvaluationBudget`, `WiringFacts`), `Values/` (`Ecma.cs`, `OuiValue`, and others), `Runtime/` (session, query cells, forms, validation rules, `EcmaRegex`), `Editing/` (merge, serializer), `Library/`, `Prompting/`, `Protocol/` (message envelope). Parse, bind, assemble and evaluate are separate steps.

**Streaming** (`OpenUIParser.cs`). `OpenUIStreamParser.Append` scans only the new characters. Finished statements are parsed once. A long open statement is re-parsed only after it grows 1,024 characters (`PendingReparseStep`), which avoids quadratic cost when a huge statement arrives one character at a time. A batch parse is `CreateStream().Append(text)` then `Complete()`.

**Conformance** (`tests/OpenUI.Lang.Core.Tests/Conformance/`, `CHANGELOG.md`, `.github/workflows/ci.yml`). Three suites: program, interactions, and char-by-char (`ConformanceTests.cs`). `FixtureDiscoveryTests` reads the area README tables and fails if any listed case never becomes a test. `CHANGELOG.md` for 1.0.0: "passes all 59 program cases and 12 interaction cases" at upstream `7df27bc`. CI runs `dotnet test`; I did not run it.

**Shortcuts and gaps.** Large: the whole repo is 44,752 lines with Blazor, MudBlazor and ASP.NET packages; the core alone is 14,655. It leans on .NET features (async session, `CompareInfo` collation, immutable collections).

**Ideas worth copying.**
- `tests/OpenUI.Lang.Core.Tests/Ecma/Data/*.json` (`number-to-string.json` 216 KB, `parse-float.json`, `string-to-number.json`, `math-round.json`, `locale-compare.json`): reference cases made by a script in `tools/ecma-reference/generate.ts` run on a real JavaScript engine. Each row is bits plus expected text. They can be reused by a Lua test as is. `engine-differences.json` records where two JS engines disagree.
- `OpenUILimits.cs`: every limit has a name, a default, and a doc comment naming the spec section; going over drops the smallest unit and reports `x-limit-exceeded`.
- `FixtureDiscoveryTests`: no case can silently go missing.
- Hostile test files (`Hostile/HostileInputTests.*.cs`): deep nesting, fuel, text budget, error flood, cancellation.
- `OpenUIWiringCheck`: an optional lint for programs that run but are not wired right. Not needed for v1.

## Which port is the best model for Lua, and why

1. **wenod is the closest fit.** Smallest full core, same shape as lang-core, no framework. The streaming idea (keep done statements, re-parse tail) is the one the spec describes in section 4. `js.rs` and `ordered.rs` solve the two problems Lua has most: JavaScript number and string semantics, and ordered JSON.
2. **dotnet is the best source for tests and hostile-input design**, and its streaming (new characters only, throttled re-parse) is better than wenod's whole-buffer `prepare`. It is too large and too .NET-specific to follow for structure.
3. **ideia4it is the best source for process**: module-to-reference table, fixture sync script, golden prompts, contract test against the real parser.
4. **voxell is the best source for honest status reporting** and limits, but it skips editing, serialization and validation rules, so it cannot show how those work.
5. **boxxxie should not be followed.** Native Zig core, fixtures not vendored, no CI, no LICENSE file.

## Lua-specific points the ports show

- Lua 5.1 has no regex. wenod uses `regex` only for fences and statement heads. Its `stream.rs` `scan` and `auto_close` are already hand-written byte loops and port directly.
- Lua numbers are doubles, which match JavaScript. `Number::toString` needs the shortest round-trip digits. Try `%.15g`, `%.16g`, `%.17g` and take the first that reads back equal. Test it with dotnet's `number-to-string.json`.
- Strings are bytes. wenod's `utf16_len` and `utf16_at` in `js.rs` show where UTF-16 length is needed.
- `@Sort` needs `localeCompare`. wenod uses ICU, voxell uses a hand-written approximation (`collate.rs`, 329 lines), dotnet uses `CompareInfo`. A Lua port will need an approximation like voxell's and must say so.
- JSON with key order: copy the idea of `ordered.rs`. Positional props depend on it.
- The four ports pin four different fixture commits (2d9a646, 8d9c4c3, 9d73d17, 7df27bc). Our repo should pin one and write it in an `UPSTREAM` file.

## What I could not check

- I did not run any test, so no pass count is tested. All counts come from README claims and test code.
- I did not read the full parser and evaluator logic of any port line by line; module descriptions come from file headers, names, and the parts quoted above.
- Whether boxxxie's Elixir parser modules are dead code is a reading of `lib/` by grep, not a proof.
- Unchecked: whether the spec text for `localeCompare` allows an approximation. One step to settle it: read `spec/language.md` section 3.4 and the `evaluation` fixtures that use `@Sort`.

## To verify

| Open point | Test that settles it |
| --- | --- |
| Which oracle wins when reference and spec differ (the five places voxell names) | Run the pinned fixtures against both readings and list the cases that differ. |
| Fences and statement heads can be hand-scanned without a regex | Write the scanner and run every fixture through it. |
| `%.15g` / `%.16g` / `%.17g` gives JavaScript's shortest round-trip digits | Run dotnet's `number-to-string.json` against it. |
| Where UTF-16 length is needed | Grep the fixtures for string length and index use. |
