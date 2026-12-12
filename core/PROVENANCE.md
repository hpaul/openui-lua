# Provenance of the Lua core

The core in `core/openui/` is a Lua port of OpenUI Lang 1.0 as written in `spec/language.md` and `spec/prompt.md` of github.com/thesysdev/openui, checked against the conformance fixtures pinned in `tests/fixtures/openui-1.0` (commit `d347e54`, see its `UPSTREAM` file). The reference implementation is `packages/lang-core` at the same commit (version 1.3.0). The Rust port github.com/wenod/openui-lang was the model for the module split, the JavaScript-rules module and the test design. No code from either repository was copied or run; the Lua code was written from reading them.

This file lists every deliberate difference from the reference, with its reason. Where the spec and the reference code disagree, the spec wins, because Appendix B says the prose and the fixtures define conformance, and the fixtures were written from the prose.

## Module map

| Lua module | Spec sections | Reference file(s) |
| --- | --- | --- |
| `js.lua` | 3.1, 3.2, 3.4 (JavaScript rules) | `parser/builtins.ts` `toNumber`, JavaScript built-ins |
| `json.lua` | prompt.md 2 (key order) | `JSON.parse`, `JSON.stringify` |
| `errors.lua` | 8.1-8.3, limits | `parser/validation.ts` messages, `parser/types.ts` |
| `lexer.lua` | 1.2, 1.3 | `parser/lexer.ts`, `stripFences`/`stripComments` in `parser/parser.ts` |
| `parser.lua` | 1.4-1.6, 2.1, 4 rule 2 | `parser/statements.ts`, `parser/expressions.ts`, `parser/ast.ts` |
| `builtins.lua` | 1.3 reserved names, 3.4, 6.3 | `parser/builtins.ts` |
| `library.lua` | prompt.md 2, 8.2, 8.4 | `compileSchema` in `parser/parser.ts`, `parser/validation.ts` |
| `program.lua` | 2.2-2.4, 5.1, 6.1, 8.4 | `buildResult` in `parser/parser.ts`, `parser/materialize.ts` |
| `evaluate.lua` | 3, 5.1, 5.2, 6.3 | `runtime/evaluator.ts`, `runtime/evaluate-tree.ts`, `runtime/evaluate-prop.ts` |
| `stream.lua` | 4 | `createStreamParser` in `parser/parser.ts` |
| `edit.lua` | 7 | `parser/merge.ts` |
| `serialize.lua` | 9.2 | `parser/serialize.ts` |
| `state.lua` | 5.1, 5.3, 5.4 | `runtime/store.ts`, `utils/validation.ts`, form state in react-lang `hooks/useOpenUIState.ts` |
| `session.lua` | 4, 5.1-5.3, 6.1-6.4, 8 | `runtime/renderer/actions.ts`, `runtime/queryManager.ts`, `runtime/state-field.ts`; node identity from the Swift renderer's `NodeTree.swift` (see `docs/research/native-renderers.md`) |
| `regex.lua` | 5.4 `pattern` | JavaScript `RegExp` |

## Where the spec and the reference disagree, and what the core does

1. **Newline right after a ternary's `:`** (spec 1.4 rule 3). The spec keeps the statement open while a branch is still empty; the reference ends it at `x = a ? b :` followed by a newline. The core follows the spec: after a depth-0 `:` that closes a ternary, newlines continue the statement until the next character. The batch parser, the stream and the edit merge use the same scanner.
2. **Final redefinition at stream end** (spec 2.4 and 4 rule 7). The reference never lets a pending statement that needed implicit closing replace a completed one, even at stream end, so its stream can differ from its batch parse. The core applies rule 3 only while streaming; at `finish()` the final redefinition wins, and the stream equals the batch parse (tested in `tests/unit.lua`).
3. **Unresolved reference in an array inside a computed expression** (spec 2.3). The reference keeps a `null` there (`@Count([a, b])` is 2 with `b` unresolved). The core leaves it out, so the count is 1.
4. **`Query(...)` as an object value in a value position** (spec 2.1 says an object value is a computed expression). The reference reports `inline-reserved`. The core gives null with no error, as the spec says.
5. **Edit-merge removal and queries** (spec 7). The reference removes every non-`$` statement `root` does not reach, queries included. The core removes only value statements that are orphans, so query and mutation statements stay, and reachability also starts at state, query and mutation statements.
6. **`url` rule** (spec 5.4). The reference uses `new URL()`, which accepts `mailto:x`. The core requires a scheme and a host (`scheme://host`), as the spec says.
7. **Raw newline in a double-quoted string** (spec 1.3, 1.4). The reference decodes with `JSON.parse`, which rejects raw control characters, and then keeps the whole string undecoded. The core decodes the escapes and keeps raw characters. An unknown escape keeps its backslash; a cut-off `\u` keeps its raw text.
8. **Dangling exponent `1e`** (implementation-defined). Same as the reference: the token is NaN, and NaN prints as `null` in JSON.
9. **Nested `@Each` with the same variable** (spec 3.5 says the inner one shadows). The reference substitutes the outer element into the inner template too. The core stops at an inner `@Each` that binds the same name.
10. **Member access on a component instance or action** (spec 3.1: "member access gives null"). The reference reads the JavaScript object's own fields. The core gives null.

## Other differences, with reasons

- **Batch parse is a stream of one chunk.** The reference batch parser closes the whole text first, then splits tokens. The core finds statement ends with one character scanner, splits each finished range with the token splitter, and closes only the open tail, for batch and stream alike. This makes "streaming equals parsing" hold by construction. The results differ from the reference only for mismatched brackets in a finished statement, where the reference adds closers at the very end of the text.
- **Statement id of errors in state defaults.** The reference tags them with the entry statement; the core tags them with the state declaration itself, so the error names the statement that has the mistake.
- **`unresolved` has no duplicates.** The reference may list a name twice; the fixtures compare it as a set.
- **Empty input** gives `incomplete: false` (the reference says `true`), since nothing was left open. Text that yields no statements at stream end reports `parse-failed` (spec 8.2); the reference leaves that code to its renderer.
- **Limits.** Nesting depth (200), reference-chain depth (400), evaluation steps (1,000,000), `@Each` items (10,000), errors per parse (500), and a regex step budget (200,000). Going over drops the rest and reports `x-limit-exceeded`, a non-spec code with an `x-` prefix. The reference has no such limits. Reason: the core must never raise or hang on model output (CLAUDE.md).
- **`parse-exception`.** Every public entry point runs under `pcall`; an internal failure returns a program with one fatal `parse-exception` error instead of raising.
- **Error objects** carry `hint` (the signature, for `missing-required` and `null-required`), as spec 8.3 describes; the reference puts the signature in `message`. Message texts differ; no test compares them.
- **Legacy action objects** in `Action([...])`: only `{type: "continue_conversation"}` and `{type: "open_url"}` objects become steps. The reference turns any object with a `type` into a step and then filters custom ones. Spec 6.3 does not describe these objects.
- **Strings.** `.length` of a string gives its UTF-16 length, as in JavaScript (the spec is silent). Indexing a string gives null (the reference returns a character). Lone surrogates in `\u` escapes become U+FFFD, because Lua strings are UTF-8.
- **`localeCompare`** (spec 3.4) is an approximation of the Unicode root collation for Latin text: base letters first (case and accents ignored), then accents, then lower case before upper case; punctuation before digits before letters; other scripts by code point. Lua has no ICU. Non-Latin text may sort differently from a browser.
- **Numbers.** Lua 5.3+ integers are converted to floats everywhere, so arithmetic matches JavaScript doubles. `Number::toString` uses the shortest `%.Ne` digits that read back, laid out by the ECMAScript rules.
- **Regular expressions** for `pattern`: a small backtracking matcher (`regex.lua`) covering what spec 5.4 requires. Backreferences and lookbehind fail to compile, and the rule then passes, as the reference does for a pattern `RegExp` rejects. A pattern that runs out of steps also passes.
- **Serializer** writes actions back as action calls and bindings as `$name`; the reference writes their internal objects. Reason: the output must parse back (spec 9.2).
- **Component ids** (`componentId`, used by the reference's data-source view) are not produced; no spec section requires them.
- **Not yet in the core**: the single-file bundle, and validation of components inside computed expressions (spec 8.4 says invalid components in arrays are left out there too; the reference does not check them either).

## The session (milestone 2)

The reference spreads the runtime over React hooks; the core puts it in one session object with no drawing. Differences, with reasons:

- **Changesets instead of re-rendering.** The reference re-renders React components. The session returns `{ added, removed, changed }` per call, with long-lived nodes keyed by parent, statement name (or prop and index path) and type, and a content-equality gate. Reason: an e-ink host must know exactly which regions to refresh.
- **Per-statement read sets.** A node from a statement records the state keys, form keys and query results it reads; a write evaluates again only those nodes. The reference re-evaluates the whole tree and lets React skip equal props. Same results, less work on weak devices.
- **Field values unwrap only real form fields.** The reference's `unwrapFieldValue` reads `.value` of any object, so `$x = {value: 3}` reads as 3. The core unwraps only `{ value, componentType }`, the shape a field writes (spec 5.3), so a `$variable` holds what the program put in it (spec 5.1).
- **Store equality is deep.** The reference compares with `Object.is` plus a shallow object check. The core compares canonical signatures (`js.signature`), so writing an equal array or object is not a change.
- **Press while streaming is ignored.** The reference blocks actions only for framed bundles; the official Swift renderer disables controls while streaming. The core follows Swift, since a half-written action may still change.
- **Tools are Lua functions** `function(args, done)`, synchronous (return the result) or asynchronous (call `done(err, result)`). MCP clients are not supported. A missing tool fails with `tool-not-found` and a hint listing the tools, as in the reference.
- **Refresh intervals** (`Query(..., refreshSeconds)`) are not run by the core, which has no timers. A host runs `s:refetch(name)` on its own timer.
- **Fetch state** (`__openui_loading`, `__openui_refetching`, `__openui_errors`) is not exposed. Expressions cannot read these keys anyway (spec 6.1).
- **A second `@Run` of a loading mutation** fails and stops the rest of that action, like any failed mutation (spec 6.2 says it is rejected; it does not say what follows).
- **Forms and fields are configured.** The reference learns them from its React components (a `FormNameContext` provider, `useStateField`). The core cannot see the host's components, so the session takes `forms` (default `{ Form = "name" }`) and `fields` (default: every component with a `$binding` prop and a `name` prop, with its componentType as its lower-case name, which gives `"input"` for the test library's `Input`).
- **Validation does not block actions.** The reference's `triggerAction` does not validate either; the session offers `s:validate(form)` so a host can check before it presses.
- **`on_state`** is called once per batch, after user and action writes only (not for defaults), as the reference does with `initializingRef`.

## Test runner notes (level 2)

- `tests/interactions.lua` replays `interactions.json` through the session: `s:press(id)` for a click, `s:write(id, text)` for typing, with tools that return the fixture results synchronously and record their calls. It compares events on the keys each expected event lists, the state key by key, and the tool calls with consecutive duplicates counted once, as the reference runner does.

## Test runner notes

- `tests/harness.lua` supplies `@Upper` as the fixtures README asks. It upper-cases ASCII only (`string.upper`); JavaScript `toUpperCase` also maps other letters.
- The conformance runner fails when a case folder is missing from its area README, when a listed case has no folder, or when a case cannot be run.
