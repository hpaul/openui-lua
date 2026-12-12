# Reference implementation study: `@openuidev/lang-core`

Source: github.com/thesysdev/openui, shallow clone at commit `d347e54` (2026-12-11). `packages/lang-core/package.json` says version 1.3.0. `spec/language.md` says "1.1" in its header; the fixtures are `spec/fixtures/1.0`.

All paths below are relative to the repo root unless they start with `src/`, which means `packages/lang-core/src/`. Nothing was run. Everything here comes from reading code and spec. Claims about JavaScript behaviour (for example what `JSON.parse` rejects) come from my own knowledge of ECMAScript, not from a repo file.

Section map: 1 modules, 2 streaming, 3 evaluation traps, 4 conformance recipe, 5 pointer to the Lua module plan, 6 Lua 5.1 problems, 7 places where code and spec disagree, 8 what I could not check.

---

## 1. Module map (approximate line counts)

Core pipeline, all in `src/`:

| File | Lines | Job |
| --- | --- | --- |
| `parser/tokens.ts` | 54 | Token enum `T`. |
| `parser/lexer.ts` | 386 | `tokenize(src)`: one pass, never fails, skips unknown characters. Also skips `//` and `#` comments. |
| `parser/statements.ts` | 147 | `autoClose` (implicit closing) and `split` (token stream to statements at depth-0 newlines, with the ternary rule). |
| `parser/expressions.ts` | 335 | Pratt expression parser. Produces the AST. Never fails. |
| `parser/ast.ts` | 224 | AST node kinds, `walkAST`, `literalValue`, `toLiteralAST`, the `Statement` union. |
| `parser/parser.ts` | 852 | `stripFences`, `stripComments`, `preprocess`, batch `parse`, `createStreamParser`, `buildResult` (entry, orphans, errors), `compileSchema`. |
| `parser/materialize.ts` | 454 | Hoisting. Resolves references, maps positional args to props, runs validation, makes `ElementNode`s. |
| `parser/validation.ts` | 414 | Schema checks, error codes, messages, the "invalid value" rule. |
| `parser/builtins.ts` | 379 | `@Count` ... `@Each`, the action steps, `toNumber`. |
| `parser/types.ts` | 321 | Types: `ParseResult`, `ElementNode`, `OpenUIError`, `ActionPlan`. |
| `parser/merge.ts` | 134 | `mergeStatements` (edit mode). |
| `parser/serialize.ts` | 294 | `jsonToOpenUI` (tree back to text). Needed by one fixture only. |
| `parser/prompt.ts` | 794 | System prompt generator. Mostly fixed text blocks. |
| `parser/validate-library.ts` | 182 | Checks a library definition (reserved names and so on). |
| `parser/data-sources.ts` | 251 | Finds which queries feed which props. Not needed for conformance. |
| `runtime/evaluator.ts` | 596 | `evaluate(ast, ctx)`: operators, member access, calls, action plans, `@Each`. |
| `runtime/evaluate-tree.ts` + `evaluate-prop.ts` | 110 + 127 | Walks a materialized tree and evaluates every prop (`evaluateRoot`). |
| `runtime/store.ts` | 117 | State store with "pristine" tracking. |
| `utils/validation.ts` | 168 | Form-field validation rules (`required`, `email`, ...). |
| `runtime/queryManager.ts` | 670 | Query and mutation lifecycle. Level 2 only. |
| `runtime/renderer/*` | about 1,300 | Action runner, form state, error emission. Level 2 only. |
| `message.ts` | 133 | The `]]>openui:` marker protocol (spec `prompt.md` section 7). |
| `library.ts`, `signature.ts`, `extend.ts`, `functions.ts` | 407, 261, 304, ~60 | Zod-based library builder. Zod-specific; skip in a Lua port, read JSON LibrarySpec instead. |

Total non-test `parser/` is about 5,400 lines. The parts a Lua port really needs (lexer, split, expressions, parser, materialize, validation, builtins, evaluator, evaluate-tree, merge) are about 3,700 lines of TypeScript.

Top-level entry points the conformance runner uses (`src/index.ts`): `createParser`, `createStreamingParser`, `evaluate`, `evaluateRoot`, `createStore`, `mergeStatements`, `jsonToOpenUI`, `validate`, `parseStructuredRules`.

---

## 2. The streaming algorithm

**Short answer.** The reference does not keep incremental parser state beyond a list of completed statements. On every chunk it re-runs the text preparation (fences, comments) over the whole buffer, re-scans only the unfinished tail for statement ends, parses only new statements, and then rebuilds the whole tree from scratch. Source: `src/parser/parser.ts` lines 555-746 (`createStreamParser`).

State kept between chunks (lines 556-565):

- `buf`: all raw text so far.
- `cleaned`: `preprocess(buf)`, the text after fence extraction, comment stripping and trimming.
- `completedEnd`: an offset into `cleaned`. Everything before it is finished statements.
- `completedStmtMap`: name to parsed `Statement` for the finished statements. A JS `Map`, so a redefined name keeps its first position in iteration order (this matters for entry choice, see section 3).
- `completedCount`.

Steps for `push(chunk, complete)` (lines 732-735 call `currentResult`, lines 654-721):

1. `buf += chunk`.
2. **Re-prepare.** `next = preprocess(buf)` (lines 512-514: `stripComments(stripFences(buf.trim())).trim()`). This is O(total text) on every chunk. It is not incremental.
3. **Reconcile** (`refreshCleaned`, lines 584-592). If `next` does not start with `cleaned.slice(0, completedEnd)`, throw away `completedEnd`, the map and the count. A fence opener arriving late causes this (fixture `streaming/005-fence-arrives-late`). Then `cleaned = next`.
4. **Find newly completed statements** (`scanNewCompleted`, lines 594-652). Scan `cleaned` from `completedEnd` one character at a time. Keep `depth` (any of `([{` up, any of `)]}` down, floor 0), `ternaryDepth`, string state (`"` or `'`, backslash escapes) and an `esc` flag. Inside strings nothing counts.
   - `?` at depth 0 raises `ternaryDepth`. `:` at depth 0 with `ternaryDepth > 0` lowers it.
   - A `\n` at `depth <= 0 && ternaryDepth <= 0` ends a statement, unless the next non-whitespace character (spaces, tabs, `\r`, `\n` skipped) exists and is `?`, or is `:` while `ternaryDepth > 0`. If the next non-whitespace character has not arrived yet (end of buffer), the code falls through and **does** end the statement. See section 7, item 1 for why this is odd.
   - When a statement ends: `addStmt(cleaned.slice(stmtStart, i).trim())` (tokenize, `split`, `parseExpression`, `classifyStatement`, store in the map by name, so a later duplicate replaces the earlier one). Then `completedEnd = i + 1`.
   - Return the start of the pending tail.
5. **Pending tail.** `pendingText = cleaned.slice(pendingStart).trim()`.
   - Empty: build a result from the completed map with `incomplete = false`. If nothing completed yet, return an empty result (`root: null`, `incomplete: true`, line 34-48).
   - Non-empty: `autoClose(pendingText)` (`src/parser/statements.ts` lines 21-62). It scans with a bracket stack. A closing bracket that does not match the top of the stack is ignored (lines 45-47). If a string is open it appends `\` first when the text ended on a backslash, then the matching quote. Then it appends closers for the open brackets in reverse order. It returns `wasIncomplete = inString || stack.length > 0`.
6. **Parse the tail.** `split(tokenize(closed))`, then for each tail statement:
   - If `completedStmtMap.has(s.id) && wasIncomplete`, skip it (lines 694). This is spec 4 rule 3, "pending does not overwrite completed".
   - Otherwise parse it, add it to a **copy** of the completed map (`allStmtMap`), and remember it in `pendingStmts`.
7. **Partial `$name` guard** (lines 700-708). Unless `complete` is true, if the raw buffer ends in `$\w+` and that name is not already seen in full earlier in the pending text, that name is not auto-declared as state for the pending statements. This stops `$d` of a growing `$dishes` from creating a bogus state key.
8. **Rebuild** with `buildResult(allStmtMap, ..., wasIncomplete, ...)` (lines 302-400). This re-materializes the whole tree: pick entry, materialize from the entry, extract state/query/mutation, compute errors, orphans, `unresolved`. The per-pass memo in `materialize.ts` keeps this from going exponential on shared references (lines 56-89).
9. **Host ends the stream.** `getResult(true)` or `push(chunk, true)`. The `complete` flag is used in exactly one place: the partial `$name` guard of step 7. It does not force pending statements to count as "completed", and it does not change `wasIncomplete`. A pending tail that needs no closing (for example `root = Stack([t])` with no final newline) parses as a normal statement and replaces an earlier one of the same name. A pending tail that does need closing never replaces an earlier same-name statement, even at stream end (see section 7, item 2).

The `set(fullText)` method (lines 736-743) diffs against `buf`, pushes the delta, and resets if the text was replaced instead of appended.

**Errors during streaming.** The parser always pushes `no-root` into `meta.errors` (line 367-379 comment: "Streaming consumers drop parser errors until the stream ends"). The host is the one that hides errors until the end. Two checks use `ctx.partial` (set from `wasIncomplete`): enum membership (`validation.ts` line 353) and required keys of object-shaped values (`validation.ts` line 274). Scalar type checks always run.

**Batch parse** (`parse`, lines 523-541): `preprocess`, one `autoClose` over the whole text, `split(tokenize(...))`, classify each, a `Map` by name (later wins, original position kept), `buildResult`. "Streaming equals batch" (spec section 4 last paragraph) holds because both use the same `split` rules. The conformance runner checks both (section 4 below).

**What to copy for Lua.** The simplest correct design is: keep the buffer, redo `preprocess` each chunk, keep the watermark plus completed list, parse the tail, rebuild. That is O(n) per chunk and O(n squared) over the stream, same as the reference.

---

## 3. Evaluation and parsing rules that are easy to get wrong

Spec section numbers refer to `spec/language.md`. Code refs are in `src/`.

**Text preparation (spec 1.2, code `parser/parser.ts` 406-514).**
1. `stripFences` is a line-based state machine, not a regex over the whole text. `FENCE_LINE = /^[ \t]*```[ \t]*([\w.+-]*)[ \t]*(.*?)[ \t]*\r?$/` captures a tag and the rest of the line. Details: a fence line while a double-quoted string is open is not a fence (`scan.open`); a fence line that contains a second "```" in its rest is inline code; the block tagged `openui-js` is dropped; code on the opener line (` ```openui root = Stack([ `) is kept; an unterminated block runs to the end. Strings are tracked only for `"` (function `scanCode`, lines 419-429), and only on statement lines when outside a block. Fixture `grammar/003` tests "```" inside a string inside a fence.
2. After scanning: if any block `startsProgram` (its first non-comment line matches `STATEMENT_START = /^\s*\$?[A-Za-z_]\w*\s*=(?!=)/`), the result is all blocks joined with `\n`. Else if any text outside blocks matches `STATEMENT_START`, the result is the outside text. Else blocks joined (or outside text if every block is blank).
3. `stripComments` (lines 478-509) tracks string state **across lines** (`inStr` lives outside the per-line map), handles both quote kinds, and cuts at `//` or `#`. The lexer also skips comments (`lexer.ts` 174-178), so comment handling exists twice. Strings are lexed first so `"#"` is safe.
4. `.trim()` before and after.

**Lexer (spec 1.3, `parser/lexer.ts`).**
- Single `&` and `|` lex as `&&` and `||` (lines 122-144).
- `-` is a number sign only if a digit follows **and** the previous token is not a value. Value tokens: number, string, identifier, PascalCase name, `)`, `]`, true/false/null, `$name`, `@name` (lines 258-282). `}` is not a value token. So `[1 -2]` is one element, the subtraction `1 - 2`. Fixture `grammar/006` (verified in `expected.json`): `[1 -2, 3, 4 - 1, -5]` gives `[-1, 3, 3, -5]`.
- Numbers: digits, optional `.digits` (dot only if a digit follows), optional exponent where `e` or `E` is always consumed even without digits (lines 296-301). Value is `+src.slice(...)`, so `1e` becomes NaN (spec calls this implementation-defined, 1.6 last paragraph).
- Double-quoted strings: find the closing quote skipping `\x` pairs, then `JSON.parse` the raw text; if unclosed, append `"` first; on any exception, strip the outer quotes and keep the raw text (lines 195-224). Consequence (my reading of JSON.parse rules, not run): a raw newline or tab inside a double-quoted string makes `JSON.parse` throw, so the fallback keeps the text with escapes **undecoded** (`\n` stays as backslash-n). A bad escape like `\q` does the same. Spec 1.3 only promises "any other escaped character is kept as is" for single-quoted strings.
- Single-quoted strings decode only `\'`, `\\`, `\n`, `\t`; any other `\x` becomes `x` (lines 227-255).
- Identifier classes: first char `A-Z` gives `Type`, otherwise `Ident` (line 354). `true`, `false`, `null` are keywords. `$name` and `@name` need a letter or `_` after the sigil, else the sigil is skipped.
- Any other character (including `;` and emoji bytes) is skipped (line 381).

**Statements (spec 1.4, `statements.ts` `split`, lines 75-147).** Statement = `Ident|Type|StateVar` then `=` (`T.Equals`, not `==`). A line that does not start that way is skipped to the next newline. Expression tokens collect until a newline at `depth <= 0 && ternaryDepth <= 0` with no continuation. Duplicate names: the `Map` keeps the first position and the last value.

**Expressions (spec 1.5, `expressions.ts`).**
- Pratt precedences: ternary 1, `||` 2, `&&` 3, `==`/`!=` 4, comparisons 5, `+ -` 6, `* / %` 7, unary 8, member and index 9. Binary operators call `parseExpr(prec)`, so they are left-associative. Unary `!` and `-` parse their operand at precedence 8, so `-a.b` is `-(a.b)` and `!!x` works.
- Ternary: `then = parseExpr(0)`, optional `:`, `else = parseExpr(0)` (right-associative).
- Commas are optional (a comma is eaten only if present). Missing `:` or closing bracket is tolerated.
- An uppercase name followed by `(` is a call unless it is a built-in name (`Count`, `Set`, `Run`, ...) and not `Action` (line 133). So `Count(x)` parses as the reference `Count`, then `(x)` is left over (ignored; spec 1.6 says trailing tokens are implementation-defined). `@name(` is always a call; `call.fn = true` when the name is not a built-in or action step.
- `$x = expr` inside an expression is an `Assign` node.
- Member field accepts `Ident`, `Type`, `Str`, `Num` (as `String(v)`), `StateVar` (drops `$`), else `"?"`. Number tokens after a dot: `m.0.1` lexes as `m` `.` `0.1`, so the field is `"0.1"`. Object keys use the same rule.
- Unknown token in operand position: skip it, return `Null`.

**Classification (spec 2.1, `parser.ts` 131-156).** Order: whole right side is `Query(...)` then query; `Mutation(...)` then mutation; left side is a `$name` then state declaration; else value. `$x = Query(...)` is a query statement, and `$x` in expressions reads the store, not the result.

**Entry (spec 2.2, `parser.ts` 253-282, 311-379).**
- `root` in the map wins. Else first value statement (in map iteration order) whose expression is a component call to the library `root` name. "Component call" = `Comp` node that is not `@fn`, not a built-in, not `Query`/`Mutation` (line 256-258).
- If the entry materializes to an `ElementNode`, that is `root`. If it materializes to an AST that contains a component call (ternary over components), it becomes `rootExpression` and is evaluated later by `evaluateRoot`. If neither and the expression does not chase through `Ref`s to a component call, push `no-root` (not-component, fatal). If fallback entry: push `no-root` with `severity: "warning"` (non-fatal).
- Error objects for `no-root` get `statementId` = the entry id, or `root` when there is no entry (the code sets `ctx.currentStatementId = entry?.id`; with no entry it is `undefined`, and the runner treats a missing `statementId` in `errors` as "matches any").

**References and hoisting (spec 2.3, `materialize.ts` 61-89).**
- Hoisting is done at parse time, not at evaluation time. A `Ref` is replaced by a materialized copy of the target statement. `visited` set detects cycles; the ref that closes the cycle is unresolved. A missing name goes into `unres` (a list, may hold duplicates; the runner compares it as a set).
- Two modes: `value` (direct component arg, array element, state default, object value inside a value-position object) and `expr` (operands, ternary branches, call args of built-ins and functions). Value mode produces `ElementNode`s and validates. Expr mode keeps AST. Memo key is `mode:name`. A result that met an unresolved or cyclic reference is not memoized.
- A reference to a `Query`/`Mutation` statement becomes `RuntimeRef`, resolved at evaluation.
- `unreached` set: starts as all value statements except the entry; `resolveRef` deletes names as it reaches them. Because state defaults and query args are materialized with the same context (`extractStatements`), a statement used only in a query's args is reached. Whatever remains is `orphaned`, but only when there is an entry.
- Unresolved ref in value mode: `null`. As an array element in value mode it is dropped when the element node is `Comp` or `Ref` and the value is `null` (lines 324-335). A literal `null` element is kept. Note the consequence: `x = null` then `[x]` also drops `x`, because the element is a `Ref` and the value is null (my reading; no fixture).
- Orphan statements are never materialized, so errors inside them are not reported.

**Positional args to props and validation (spec 8.2, 8.4, `materialize.ts` 343-443, `validation.ts`).**
- Props map by position in the schema `properties` key order. Extra args: `excess-args`, dropped. For each mapped arg: `validateSchemaValue`. If invalid, `resolveInvalidValue(required, default)`: default if there is one; else INVALID for required (drops the component) or `undefined` for optional (prop removed).
- After the loop, required props that are missing or `null`: use the default if any; else push `missing-required` (prop absent) or `null-required` (prop present but null) and drop the component (return null). Path is `/propName`.
- `validateSchemaValue` dispatch: null passes; AST nodes pass (dynamic, checked later); an `ElementNode` gets a position check only; `$ref`/`anyOf`/`oneOf`/`allOf` schemas pass unless every option is a `$ref` to a component, in which case any data value is `type-mismatch` (so a bare string in `children` fails); `type: object` and `type: array` recurse; scalars check `type` or `enum`/`const`. Enums are skipped while `partial`.
- Array items that fail are pruned. Object `required` keys are checked only when not partial.
- A bare value where an array is required is `type-mismatch` (spec 8.4 first bullet), via `validateArrayValue`.
- Unknown component in value mode: `unknown-component`, returns null (dropped). In expr mode: error, but the `Comp` stays in the tree (renders nothing).
- Call args for library functions/actions use `mapCallArgs` (lines 115-155): literal args only are checked at parse time. A custom action with any new error becomes an empty `Action([])`. A function with an invalid required arg becomes `Null`.
- Error object fields: `code`, `component`, `path`, `message`, `statementId`, optional `severity` (`validation.ts` 174-189). `hint` is not produced by the parser's `pushValidationIssue` at all (message text embeds the signature instead). The conformance runner never compares `message` or `hint`.

**Operators (spec 3.1-3.2, `evaluator.ts` 186-243, `builtins.ts` 25-33).**
- `toNumber`: number as is; string: `Number(s)` then NaN becomes 0; boolean 1 or 0; everything else 0. So `"5"*2` is 10, `"abc"*2` is 0, `null+1` is 1, `true+1` is 2, `-"3"` is -3.
- `+`: if either side is a JS `string`, join `String(left ?? "") + String(right ?? "")`. Else `toNumber(a)+toNumber(b)`. Note `1 + 2 + "x"` is `"3x"` and `"a" + 1` is `"a1"`. Arrays and objects: `String([1,2])` is `"1,2"`, `String({})` is `"[object Object]"` (guess that no fixture hits this).
- `/` and `%`: if `toNumber(right) === 0` the result is 0. `%` is JS remainder (sign of the dividend), not Lua's floored `%`.
- `==` and `!=` are JS loose equality (IsLooselyEqual): `5 == "5"` true, `"" == 0` true, `null == 0` false, `null == undefined` true. `null == false` is false.
- `>`, `<`, `>=`, `<=`: both through `toNumber`. So `"a" > "B"` compares 0 > 0.
- `&&` and `||` return the deciding operand and short-circuit.
- Truthiness: JS ToBoolean. `""`, `0`, `null`, `false`, NaN are falsy; `"0"`, `[]`, `{}` are truthy. Lua treats 0 and "" as truthy, so a custom `truthy()` is needed.
- Unary `-` is `-toNumber(x)` and can give `-0` (output through JSON gives `0`).

**Member and index (spec 3.3, `evaluator.ts` 251-272).** Member on null gives null. On array: `.length` gives the count, else pluck `item?.[field] ?? null` (so a field missing from an element gives null; note `??` also maps an existing `null` to null). On object: `obj[field]` (undefined becomes JSON-absent; the summary maps it to null). Member on a string or number reads a JS property (for example `"abc".length` is 3): guess that no fixture covers it; spec says "component instances give null". Index: null object or index gives null; arrays use `obj[toNumber(idx)]` (so `a["1"]` works and `a[1.5]` is undefined); objects use `obj[String(idx)]`.

**Built-ins (spec 3.4, `builtins.ts` 51-213).** Argument names in code differ from the spec table: `@Sum`/`@Avg`/`@Min`/`@Max` take a param called `numbers`; `@Round` takes `number, decimals`. These only matter for positional mapping, which is by order. Behaviours: `@Count` non-array 0; `@First`/`@Last` null; `@Round` is `Math.round(n*10^d)/10^d` (JS rounds half toward +infinity, so `-2.5` rounds to `-2`; Lua `floor(x+0.5)` matches this); `@Round/@Abs/@Floor/@Ceil` map over arrays recursively; `@Filter` uses JS `==` on the raw field value for `==`/`!=`, numeric compare for the four orderings, `contains` is `String(v ?? "").includes(String(value ?? ""))`; `@Sort` is stable (`Array.prototype.sort` is stable since ES2019), numeric compare when both sides are numbers or non-empty strings where `Number()` is not NaN, else `localeCompare`.

**`@Each` (spec 3.5, `evaluator.ts` 481-596).** No fixture covers it (the fixtures README says so). The code substitutes the loop variable into the template AST as a literal **before** evaluating (`substituteRef`), so action steps created inside capture the element. Materialization treats the loop variable as scoped (`materializeLazyBuiltin`, `materialize.ts` 182-200) so `t` does not count as unresolved. `varName` may be a string literal or a bare reference. Fewer than 3 args or a non-array gives `[]`.

**State (spec 5.1, `parser.ts` 99-125, 168-251).**
- State defaults are materialized, then `stateDefault()` evaluates any AST in them once with only built-in functions and the states declared above. Library function or action calls in a default give null (check is `onlyBuiltinFunctions`).
- After all statements: every `$name` referenced anywhere (state init, value statements, query/mutation args) that was not declared is added with `null`. In the conformance output `state` includes these (`$u: null` in `evaluation/005`).
- The runner's store: `store.initialize(result.stateDeclarations, {})`, reads with `store.get(name) ?? null`.

**Reactive props (spec 5.2).** A `$name` passed directly as a prop value to a *bindable* prop evaluates to `{__reactive: "assign", target: "$name"}`; the summary prints it `{"$binding": "$name"}`. Any other prop gets the current state value. Bindable means: the component's signature in `library.json` prints `name: $binding<...>` (the schema has no marker; spec `prompt.md` 2.3). Only a **bare** `$name` counts: `$a + ""` is a normal value (`evaluate-prop.ts` 43-56 and `evaluator.ts` 137-155).

**Actions (spec 6.3, `evaluator.ts` 111-132, 436-474, `builtins.ts` 279-329).**
- Every `@Set/@Reset/@Run/@ToAssistant/@OpenUrl` call, and `Action([...])`, evaluates to an `ActionPlan` `{ steps: [...] }`. A single action is a plan of one step.
- `Action([...])` evaluates its first argument as a list and flattens plans; non-plan items are dropped (`flattenPlans`). A plain list `[@Set(...), @ToAssistant(...)]` is not wrapped: it stays a list of plans (fixture `actions/011`).
- `@Set($var, value)`: first arg must be a `StateRef` and there must be 2 args, else an empty plan. `valueAST` stays unevaluated until the action runs. `@Reset(...)` keeps only the `StateRef` args and returns an empty plan if none. `@Run(ref)`: the arg must resolve to a `RuntimeRef` (a query or mutation), else empty plan. `@ToAssistant(message, context?)`: `message` is `String(message ?? "")`, `context ?? undefined`. `@OpenUrl(url)`.
- Custom actions (`library.json` `schema.actions`): args are named by `params` key order, explicit `null` for an optional param is dropped, a missing required arg gives an empty plan with no error, any validation error gives an empty plan.
- Custom functions: required arg null gives null (no error); `checkValue` against `params`; result checked against `returns`; exceptions give null and a runtime error.

**Errors raised at evaluation time (`evaluate-tree.ts` 40-77).** Per-prop `try/catch`: on a throw the prop keeps its raw value and a `runtime-error` is added. `evaluateRoot` adds `no-root` with `source: "runtime"` and `statementId: "root"` when a `rootExpression` does not give a component. The runner appends these to the parser errors.

**Edit merge (spec 7, `parser/merge.ts`).**
- Both texts are tokenized and split with the same `split()`; each statement's raw text is `input.slice(stmt.start, stmt.end).trimEnd()` where `start` is the identifier's offset and `end` is the offset of the terminating newline token (or end of text). The patch goes through `stripFences` first; the existing program does not.
- Merge: `order` is a list of names in first-seen order, `merged` maps name to raw text. A patch statement replaces the text but keeps the old position; a new name is appended. A patch statement whose expression is the `Null` node deletes the name (state declarations too). Duplicate names inside one text: last text wins, first position kept.
- GC: if there is no `root` statement, nothing is removed. Else BFS from `root` over `Ref` and `RuntimeRef` names found in each statement's AST. All names starting with `$` are always kept. Everything else unreached is dropped. Output is the surviving raw texts joined by `\n`.
- Runner `statements`: `merged.split("\n").flatMap(l => /^(\$?\w+)\s*=(?!=)/.exec(l)?.[1] ?? [])`. Lines inside a multi-line statement that start with `name =` at column 0 would be counted too (guess: fixtures do not have this).

---

## 4. The conformance runner's exact recipe

File: `src/__tests__/conformance.test.ts` (282 lines). Fixtures: `spec/fixtures/1.0/` (59 cases). The folder README `spec/fixtures/1.0/README.md` is the contract.

**Case counts** (folders counted with `find`): actions 10, editing 5, entry 7, errors 12, evaluation 9, grammar 7, state 5, streaming 4. Total 59. Files per case: `input.oui` or `chunks.json`, `expected.json`, plus `patch.oui` (editing), `interactions.json` (actions and some state), `validation.json` (one case: `state/005-validation-rules`). Counts of cases with `interactions.json`: not counted; the area READMEs mark them "(+ interactions)".

**Loading** (lines 30-87).
1. `library.json` has keys `id, version, root, schema, components, functions, actions`. `schema` has `properties` (component names, 12), `$defs` (12 components plus `ActionExpression`, `OpenUrl`, `CopyToClipboard`), `functions` (`Upper`), `actions` (`CopyToClipboard`). `root` is `"Stack"`.
2. Positional order = key order of each `$defs[Name].properties`, and of `schema.functions[N].params.properties` and `schema.actions[N].params.properties`. **The JSON decoder must preserve object key order.**
3. Bindable props: for each component, the regex `/(\w+)\??: \$binding</g` over `components[Name].signature`. In this library: `Input.value` and `Select.value`.
4. The one custom function is implemented by the runner: `Upper({text}) = String(text ?? "").toUpperCase()`. `CopyToClipboard` has no implementation; it is only an event name.
5. The parser is built with `createParser(schema, spec.root)` (batch) or `createStreamingParser(schema, spec.root)`.

**Per case** (`runProgram`, lines 217-237):
- `chunks.json` present: push every chunk with `complete = (i == last)`, then take `parser.getResult(true)`. Check it (prefix "streamed"). Also batch-parse `chunks.join("")` and check it (prefix "batch"). Both must pass.
- `patch.oui` present: `merged = mergeStatements(input, patch)`, `statements` = the regex above, then parse `merged` as a normal program.
- Else: batch parse of `input.oui`.
- `validation.json` present: for each `{rules, value, valid}`: `error = validate(value, parseStructuredRules(rules))`; pass when `(error === undefined) === valid`. Messages are never compared.
- Case ids that contain `-roundtrip-` also run `jsonToOpenUI(tree, library)`, parse the text again, and expect the same `root` summary.

**Evaluate** (`evaluateResult`, lines 96-125):
1. `store = createStore(); store.initialize(result.stateDeclarations, {})`.
2. Context: `getState(name) = store.get(name) ?? null`. `resolveRef(name)`: if `name` is a query statement, `evaluate(defaultsAST)` (or null); else if a mutation statement, `{status:"idle", data:null, error:null}`; else null. `functions` = schema functions plus the runner's `fn`. `actions` = `schema.actions`.
3. `tree = evaluateRoot(result, {ctx, library, store, errors: runtimeErrors})`.
4. Output record:

| Key | Value |
| --- | --- |
| `root` | `summarize(tree)`; `null` when `tree` is null |
| `errors` | `[...result.meta.errors (each tagged source "parser"), ...runtimeErrors]` mapped to `{code, statementId}` |
| `errorObjects` | the same list, full objects; only listed keys compared |
| `unresolved` | `result.meta.unresolved` |
| `orphans` | `result.meta.orphaned` |
| `incomplete` | `result.meta.incomplete` |
| `state` | `json(result.stateDeclarations)` |
| `statements` | only for editing cases |

**`summarize`** (lines 62-83) turns an evaluated tree into plain JSON:
- `null` or non-object: `v ?? null` (undefined becomes null).
- Array: map `summarize` over elements. Nulls stay in arrays.
- Object with `type === "element"`: `{ type: typeName, props: {...} }` where each prop is summarized and **props whose summary is null are dropped**.
- Object with `steps` array: `{ actions: steps.map(summarizeAction) }`.
- Object with `__reactive === "assign"`: `{ "$binding": target }`.
- Any other object: map `summarize` over every value (null values are kept inside plain objects).
- `summarizeAction`: `continue_conversation` gives `{action:"ToAssistant", args:[message]}` plus `context` only when `context != null`; `open_url` gives `["OpenUrl", [url]]`; `set` gives `["Set", [target, evaluate(valueAST) ?? null]]` (evaluated with the stream-end state); `reset` gives `["Reset", targets]`; `run` gives `["Run", [statementId]]`; a custom action gives `{action: name, args: <params keys in schema order>.map(k => summarize(params[k]))}`.

**Comparison** (lines 127-188):
- `root`, `incomplete`, `state`, `statements`: deep equality after a JSON round trip on both sides (`json()` makes `-0` into `0`, drops `undefined`, turns NaN and Infinity into `null`). Key order does not matter (`isDeepStrictEqual`).
- `errors`: same length, and each expected entry claims one actual entry that agrees on all keys the expected entry lists (`a[k] ?? null`). Entries with more keys claim first. This is a multiset match, so duplicates count.
- `unresolved`, `orphans`: compared as sets (dedupe, sort, equal).
- `errorObjects`: claims-matching only (no length check).
- `state`, `statements`, `errorObjects` are checked only when the key exists in `expected.json`; the other five keys are always checked.

**Level 2** (`interactions.json`): separate runner in `packages/react-lang/src/__tests__/conformance.interactions.test.tsx` and a headless one in `src/runtime/renderer/__tests__/conformance.interactions.test.ts` (220 lines). I did not read them in detail. A pure-Lua port can stop at level 1 (README table says so).

---

## 5. Lua module plan

The module plan lives in `CLAUDE.md` (code standards) and in `core/` itself, not here.

---

## 6. Awkward things in Lua 5.1 and how to handle them

1. **Regex.** The reference uses regexes in `STATEMENT_START`, `FENCE_LINE`, `openerCode`, the comment-header regex in `startsProgram`, `RETRY`/`MARKER` in `message.ts`, the `$\w+$` tail check, and user data (the `pattern` rule, `email`). Lua patterns have no alternation and no `(...)?`. For the internal ones, replace them with small hand scanners: `STATEMENT_START` is "optional spaces, optional `$`, letter or `_`, word characters, optional spaces, `=`, next char is not `=`". `FENCE_LINE` is "spaces/tabs, three backticks, spaces, tag chars `[%w_.+-]*`, spaces, rest". Use `string.find(s, "^[ \t]*```")` then manual scanning. Lua `%w` is locale-dependent; use explicit `[A-Za-z0-9_]` sets. `\w` in JS is ASCII-only, which matches. For `email`, the regex `^[^\s@]+@[^\s@]+\.[^\s@]+$` can be coded by hand: no whitespace, exactly the first `@` splits local and domain with no other `@`, and the domain has a `.` that is neither first nor last... careful: `[^\s@]+\.[^\s@]+` needs at least one char before and after some dot, and backtracking allows the last dot. Equivalent test: domain has no `@` and no whitespace, and contains a `.` at index `i` with `1 < i < #domain`. For `pattern`, the spec (section 5.4) limits patterns to "character classes, quantifiers, anchors, groups, and alternation", so a ~300-line backtracking matcher is the honest answer. Fixture needs only `^[A-Z]{2}\d{3}$`. A smaller option (guess): translate a restricted subset to Lua patterns and return "skip" when a pattern uses alternation or groups. That is not spec-conformant for alternation.
2. **Unicode.** Lua strings are bytes. The reference counts UTF-16 code units (`value.length` for `minLength`/`maxLength`; `.length` of strings is not exposed to programs, only array `.length`). Decide: count UTF-8 code points for `minLength` (differs from JS only for characters outside the BMP, where JS counts 2). `\uXXXX` in double-quoted strings must be decoded to UTF-8 by hand, including surrogate pairs (`😀`). The lexer works on bytes safely because every syntax character is ASCII and UTF-8 continuation bytes are all >= 0x80, so they never collide; unknown bytes are skipped one at a time in the reference (`i++`, line 381), but identifiers and strings only contain ASCII delimiters, so a byte-wise skip of the bytes of a non-ASCII character outside strings is equivalent. `toUpperCase` (the `Upper` test function) needs only ASCII for the fixtures (guess: check `evaluation/010` and `errors/014`; they use `"hi"` and `"x"`). `localeCompare` is the hard one (below).
3. **Number to string.** JS `Number::toString` gives the shortest digits that round-trip, integers without `.0`, exponent form at `>= 1e21` and `< 1e-6`. `string.format("%.14g")` (Lua 5.1 default for `tostring`) is not shortest (`0.1+0.2` prints `0.3`, JS prints `0.30000000000000004`). Handle: for integers with `abs < 2^53` use `string.format("%d")` via `%.0f`; otherwise try `%.15g`, `%.16g`, `%.17g` and take the first that `tonumber`s back to the same double; then reformat the digits and exponent to the JS layout. Used for `"a" + 1`, `String(idx)` for object index, and `@Filter contains`. Negative zero prints `0` in JS; Lua prints `-0`; special-case it. `inf` and `nan` print as `Infinity` and `NaN`; `nan` should not appear (toNumber maps NaN to 0), except through the dangling-exponent literal `1e`.
4. **String to number.** ECMAScript `Number("...")` trims JS whitespace, accepts `""` as 0, decimal with optional sign, `.5`, `5.`, exponent, `Infinity` with optional sign, and `0x`/`0o`/`0b` prefixes (unsigned only); rejects `"1_000"`, `"1 2"`, `"0x"`, and `"-0x10"`. Lua's `tonumber` accepts different things (for example hex with sign handling differs, so its exact accepted set must be tested, see "To verify"). Write `to_number_js` by pattern matching and call `tonumber` only on strings that already match the decimal grammar.
5. **`parseFloat`** (the `numeric`, `min`, `max` rules): longest valid decimal prefix after trimming leading whitespace; `"12abc"` gives 12. Hand-write.
6. **`localeCompare`.** Spec 3.4 says "the runtime's locale collation (ECMAScript `localeCompare` with no arguments)". Fixture `evaluation/008` expects `["b","B","a","é","Z"]` sorts to `["a","b","B","é","Z"]`. That is ICU-style ordering: compare letters ignoring case and accents first, then accents, then lower case before upper case. A Lua port needs an approximation of this order. Other scripts and punctuation will not match ICU, so document the limit. Sorting must be stable: `table.sort` is **not** stable; use a merge sort or decorate with the index.
7. **JSON key order.** The decoder must record the key order of every object, at least `library.json`'s `properties`, `params.properties`, `anyOf` lists, and `functions`/`actions`. A decoder that returns plain tables loses it. Expected-output comparison can be order-insensitive (the reference uses `isDeepStrictEqual`). Keys of runtime `Obj` values do not need ordered storage for conformance, but `Obj` has duplicate-key "last wins" semantics: keep a list for source order and a map for lookup. A JS quirk (guess that no fixture hits it): `Object.keys` orders integer-like keys first in ascending order.
8. **Null versus absent.** The rule is in `CLAUDE.md` (`null` is an explicit sentinel, not `nil`). JSON output of `summarize` needs `[1,null,3]` arrays and objects with a key whose value is null (for example `{"k": null}` in the Sort fixture's expected output). Use the sentinel for null and decode `expected.json` with the same sentinel so equality is plain recursive comparison.
9. **Recursion depth and speed.** The Pratt parser and materializer recurse per nesting level. LuaJIT's C stack limit is not a concern at LLM-sized programs. Reference complexity per chunk is O(text) plus the tree rebuild. Same is fine in Lua for programs of a few KB.
10. **Integer-versus-float distinctions** do not exist in Lua 5.1 (all doubles), which matches JS. `%` differs: Lua `a % b` takes the sign of the divisor; JS takes the sign of the dividend. Use `math.fmod(a, b)` (C `fmod`, sign of dividend). Division by zero must be intercepted before it happens.
11. **`os`/`io` use.** The runner needs to list directories; Lua has no `lsdir`. Either shell out (`io.popen("ls")`, only for the test runner) or have a generated manifest file. The library itself needs neither.

---

## 7. Places where the code and the spec seem to disagree

These are from reading. None were run. For each one, no fixture settles it, so a port that follows the spec would still pass all 59 cases; a port that follows the code would too. Decide and write it down.

1. **Newline after a ternary `:`.** Spec 1.4 rule 3: "A newline while either branch is still empty continues the statement." Code: `ternaryDepth` goes back to 0 at the `:` (`statements.ts` 132, `parser.ts` 624), so `x = a ? b :\n c` appears to end the statement after `:`, and the line `c` is skipped. No fixture has a line ending in `?` or `:` (I grepped all `input.oui`, `chunks.json`, `patch.oui`). A line that *starts* with `?` or `:` works.
2. **Redefinition at stream end.** Spec 2.4 and 4.7: at stream end, a final redefinition of an earlier name wins even if it needed implicit closing. Code: a pending statement that needs implicit closing is skipped whenever its name is already completed (`parser.ts` line 694), and `complete` is not consulted there. A final redefinition without a trailing newline and without unclosed brackets does win.
3. **Unresolved reference inside an array in a computed expression.** Spec 2.3: left out, so `@Count([a, b])` with `b` unresolved is 1. Code: `materializeExprInternal` for `Arr` keeps a `Ph` node (`materialize.ts` 243-244), and `evaluate` of `Ph` is `null`, so the array keeps a `null` and the count would be 2. Only value-position arrays drop them (`materialize.ts` 324-335). `evaluation/010` uses `@Count([1, 2])` only.
4. **Object values.** Spec 2.1 lists "an object value" as a computed expression, where `Query(...)` gives null with no error. Code: `materializeValue` for `Obj` recurses in value mode, so a `Query(...)` inside an object literal that sits in a value position gets `inline-reserved` (`materialize.ts` 336-340, 351-355).
5. **Edit-merge GC and queries.** Spec 7: reachability is "the same as for orphans", and queries are never orphans. Code `gcUnreachable` walks only from `root` and deletes any non-`$` statement it does not reach, including a `Query` statement that no value refers to (`merge.ts` 42-83).
6. **`url` rule.** Spec 5.4: absolute URL "with a scheme and a host". Code: `new URL(value)`, which also accepts `mailto:x` and `data:...` (no host). Fixtures only test `https://openui.com/x` (valid) and `openui.com` (invalid).
7. **Raw newline in a double-quoted string.** Spec 1.4 rule 2 allows raw newlines in strings. Code decodes via `JSON.parse`, which rejects raw control characters, so such a string falls back to raw text and keeps escapes undecoded (see section 3, Lexer). A port using a hand decoder would decode them. Fixture `grammar/004` (verified) has a multi-line string with no escapes in it, so it does not settle this.
8. **Dangling exponent `1e`.** Token value is NaN. `toNumber(NaN)` returns NaN (the `typeof === "number"` branch), so NaN can reach output as `null`. Spec marks this implementation-defined.

---

## 8. What I could not check

- I did not run anything (instructed). Every behaviour claim is from reading source or fixtures.
- Fixture `root` outputs for most cases were not read one by one; I read the area READMEs (case tables) and about ten cases in full.
- `src/runtime/queryManager.ts`, `runtime/renderer/runtime.ts` and the two interaction runners were not read in depth. Level 2 conformance (clicks, typing, tool results, events) needs a second pass.
- `parser/data-sources.ts`, `validate-library.ts`, `extend.ts`, telemetry and `cloud*.ts` were skipped as not relevant to a port.
- The exact text of `spec/prompt.md` sections 6 and 7 (conversation, edit mode, stored message markers) was only skimmed by heading.
- `parser/prompt.ts` lines 200-515 (query, mutation, action, filters, streaming, edit/inline mode, tool sections) were not read; the assembly order (lines 621-728) and the first 200 lines were.

**One step that would settle the biggest open risk.** Section 7 items 1 to 4 are the places where a faithful port could diverge from the reference. Running the reference's own tests on those four inputs (a ternary with a trailing `:`, a late redefinition with open brackets, `@Count([a, b])` with `b` unresolved, and `{a: Query("t", {}, {})}` in a prop) would settle which behaviour the reference really has. That needs `pnpm install` and a test run, which I did not do.

## To verify

| Open point | Test that settles it |
| --- | --- |
| Which strings LuaJIT's and Lua 5.4's `tonumber` accept (`inf`, `nan`, hex floats, `0x1p4`) | Run `tonumber` on each string under `luajit` and `lua` and compare with the ECMAScript list in section 6, item 4. |
| A small Latin base-letter table plus accent and case tie-breaks reproduces `evaluation/008` | Implement it and run the `@Sort` fixtures. |
