-- Unit checks for choices the fixtures do not cover: the spec-versus-reference
-- decisions listed in core/PROVENANCE.md, JavaScript number rules, and
-- hostile input (the core must never raise).
--
-- Usage: luajit tests/unit.lua   or   lua tests/unit.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
package.path = L.TESTS .. "/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local js, json = openui.js, openui.json

local S = L.suite("unit")
local ok = S.ok

local function record(text)
  local rec = harness.canonical(openui.parse(text, harness.lib))
  rec.tree = nil
  return rec
end

local function root_json(text) return json.encode(js.get(record(text), "root")) end

local function streamed_equals_batch(text)
  local batch = record(text)
  for k = 0, #text do
    local s = openui.stream(harness.lib)
    s:push(text:sub(1, k))
    s:push(text:sub(k + 1))
    local rec = harness.canonical(s:finish())
    if #harness.compare_strict(batch, rec) > 0 then return false, k end
  end
  return true
end

-- Spec 1.4 rule 3: a newline right after a ternary's `:` continues the statement.
do
  local text = '$f = false\nroot = Stack([Text(x)])\nx = $f ? "a" :\n  "b"'
  ok("ternary newline after colon", root_json(text) ==
    '{"type":"Stack","props":{"children":[{"type":"Text","props":{"text":"b"}}]}}', root_json(text))
  ok("ternary newline after colon streams", streamed_equals_batch(text))
end

-- Spec 2.4 and 4 rule 7: at stream end the final redefinition wins, even when
-- it needed implicit closing; streaming equals the batch parse.
do
  local text = 'root = Stack([t])\nt = Text("a")\nt = Text("b"'
  ok("final redefinition wins", root_json(text) ==
    '{"type":"Stack","props":{"children":[{"type":"Text","props":{"text":"b"}}]}}', root_json(text))
  ok("final redefinition streams", streamed_equals_batch(text))
  local s = openui.stream(harness.lib)
  local mid = s:push(text)
  local mid_rec = harness.canonical(mid)
  ok("pending does not overwrite completed while streaming",
    json.encode(js.get(mid_rec, "root")):find('"a"', 1, true) ~= nil)
end

-- Spec 2.3: an unresolved reference in an array of a computed expression is left out.
do
  local text = 'root = Stack([Metric("n", @Count([a, b]))])\na = 1'
  ok("unresolved left out of computed array", root_json(text) ==
    '{"type":"Stack","props":{"children":[{"type":"Metric","props":{"label":"n","value":1}}]}}',
    root_json(text))
end

-- Spec 2.1: Query as an object value is a computed expression: null, no error.
do
  local rec = record('root = Stack([Col("x", [{a: Query("t", {}, {})}])])')
  ok("query as object value", #js.get(rec, "errors") == 0 and
    json.encode(js.get(rec, "root")):find('"data":[{"a":null}]', 1, true) ~= nil,
    json.encode(js.get(rec, "root")) .. json.encode(js.get(rec, "errors")))
end

-- Spec 3.5: a nested @Each with the same variable shadows the outer one.
do
  local text = 'root = Stack([Col("x", @Each([1, 2], "t", @Each([5], "t", t)))])'
  local got = root_json(text)
  ok("nested @Each shadows", got:find('"data":[[5],[5]]', 1, true) ~= nil, got)
end

-- Spec 7: a query statement is never removed by the edit merge.
do
  local merged = openui.merge('root = Stack([a])\na = Text("A")\nq = Query("t", {}, {})\nb = Text("B")',
    'root = Stack([a])')
  ok("merge keeps queries", merged:find("q = Query", 1, true) ~= nil, merged)
  ok("merge removes orphans", merged:find("b = Text", 1, true) == nil, merged)
end

-- JavaScript numbers (ECMA-262 Number::toString, ToNumber).
do
  local cases = { { 0.1 + 0.2, "0.30000000000000004" }, { 1e21, "1e+21" }, { 1e-7, "1e-7" },
    { 123e-20, "1.23e-18" }, { -0.0, "0" }, { 0.000001, "0.000001" }, { 2 ^ 53, "9007199254740992" },
    { 1 / 3, "0.3333333333333333" }, { -1.5, "-1.5" }, { 5e-324, "5e-324" } }
  for _, c in ipairs(cases) do
    ok("number_to_string " .. c[2], js.number_to_string(c[1]) == c[2], js.number_to_string(c[1]))
  end
  local nums = { { " 12 ", 12 }, { "0x1F", 31 }, { "", 0 }, { "1e3", 1000 }, { ".5", 0.5 },
    { "-Infinity", -math.huge } }
  for _, c in ipairs(nums) do
    ok("string_to_number " .. c[1], js.string_to_number(c[1]) == c[2])
  end
  for _, bad in ipairs({ "abc", "1_000", "0x", "-0x10", "1e", "inf", "nan", "0x1p4" }) do
    local v = js.string_to_number(bad)
    ok("string_to_number rejects " .. bad, v ~= v)
  end
  ok("parse_float prefix", js.parse_float("12abc") == 12)
  ok("loose 0 == ''", js.loose_equal(0, ""))
  ok("loose null ~= 0", not js.loose_equal(js.null, 0))
  ok("loose [1] == 1", js.loose_equal(js.array({ 1 }), 1))
end

-- Hostile input: nothing raises, limits are reported.
do
  local inputs = {
    "root = Stack(" .. string.rep("[", 5000),
    "root = " .. string.rep("-", 5000) .. "1",
    "root = " .. string.rep("(", 3000) .. "1" .. string.rep(")", 3000),
    "\0\1\2\255\254 root = = = ((( \"\\u12",
    "root = Stack([" .. string.rep("Text(\"x\"), ", 2000) .. "])",
    "a = b\nb = c\nc = a\nroot = Stack([a])",
    "root = Stack([Col(\"x\", @Each(" .. "[" .. string.rep("1,", 3000) .. "1], \"t\", t))])",
    "```openui\n```\n```\n" .. string.rep("```x\n", 100),
    "root = Stack([Text('" .. string.rep("\\", 999) .. "')])",
    "root = 1e999 + -1e999 * \"x\" % 0",
  }
  local chain = { "root = Stack([s0])" }
  for i = 0, 1500 do chain[#chain + 1] = "s" .. i .. " = Stack([s" .. (i + 1) .. "])" end
  inputs[#inputs + 1] = table.concat(chain, "\n")
  for i, text in ipairs(inputs) do
    local okp, prog = pcall(openui.parse, text, harness.lib)
    ok("hostile " .. i .. " parse does not raise", okp, tostring(prog))
    if okp then
      local oke, err = pcall(openui.evaluate, prog, { functions = harness.functions })
      ok("hostile " .. i .. " evaluate does not raise", oke, tostring(err))
    end
  end
  local deep = openui.parse("root = Stack(" .. string.rep("[", 5000), harness.lib)
  local limited = false
  for _, e in ipairs(deep.errors) do if e.code == "x-limit-exceeded" then limited = true end end
  ok("deep nesting reports x-limit-exceeded", limited)
end

do -- js.is_finite: JavaScript's Number.isFinite
  ok("is_finite: numbers", js.is_finite(0) and js.is_finite(-1.5) and js.is_finite(1e308))
  ok("is_finite: not NaN or infinity", not js.is_finite(0 / 0) and not js.is_finite(1 / 0) and not js.is_finite(-1 / 0))
  ok("is_finite: not other types", not js.is_finite("1") and not js.is_finite(nil) and not js.is_finite(true)
    and not js.is_finite({}))
end

S.done()
