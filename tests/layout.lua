-- The Clay layout (adapters/eink/layout.lua over eink.box and eink.clay),
-- plan §3.6:
--   * flex: OpenUI's Stack props direction, gap, align, justify and wrap
--     land where CSS flexbox puts them (a test library whose Stack has the
--     props of the official React Stack, Stack/index.tsx);
--   * content-sized cards (env.fit, D6), table cells that wrap (D5), long
--     words, empty containers, below pushes on whole pixels;
--   * the golden: the boxes of every fixture page and flex case, rounded to
--     1/16 px, hash to the value in tests/layout_golden.txt on every
--     runtime (LuaJIT, Lua 5.4, Lua 5.5; the Kobo build gives it too);
--   * streaming equals batch: each fixture pushed in pieces (every
--     statement, and every 7 characters) then finished lays out exactly as
--     the whole text;
--   * stable hands: a card laid out twice, or after an edit that adds a part
--     at its end, keeps every existing item's ops byte for byte (strokes,
--     per-word variation, phases).
--
-- Usage: luajit tests/layout.lua   or   lua tests/layout.lua
-- LAYOUT_GOLDEN_WRITE=1 prints the digest instead of checking it (to record
-- it after a change meant to move things, and only after the review, D7).

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
local TESTS = script_dir()
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local T = require("eink.tokens")
local layout = require("eink.layout")
local clay = require("eink.clay")

local pass, fail = 0, 0
local function ok(name, cond, detail)
  if cond then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

if not clay.available() then
  print("layout: the Clay module is not built for " .. _VERSION .. " (tools/clay/build.sh mac); skipped")
  os.exit(1)
end

-- A fixed fake measure: every character half its type size wide.
local function new_env(extra)
  local env = {
    x = 48, y = 120, width = 1168,
    text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  for k, v in pairs(extra or {}) do env[k] = v end
  return env
end

-- The fixture library with the official Stack's flex props added.
local lib_text = harness.read(harness.FIXTURES .. "/library.json")
local flex_text, n_sub = lib_text:gsub('"direction": { "type": "string", "enum": %["row", "column"%] }',
  '%0, "gap": { "type": "string" }, "align": { "type": "string" }, "justify": { "type": "string" }, '
    .. '"wrap": { "type": "boolean" }')
ok("the test library gets Stack's flex props", n_sub == 1)
local FLEX = assert(openui.library(assert(openui.json.decode(flex_text))))
local CHAT = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))

local function session(text, lib)
  local s = openui.session{ library = lib or FLEX }
  s:push(text)
  s:finish()
  return s
end

local function by_statement(s, page)
  local out = {}
  for id, n in pairs(s.nodes) do
    if n.statement then out[n.statement] = page.boxes[id] end
  end
  return out
end

local function build(text, extra, lib)
  local s = session(text, lib)
  local page = layout.build(s:root(), new_env(extra))
  return page, by_statement(s, page), s
end

-- Flex ----------------------------------------------------------------------------------------

local ROW3 = 'a = Tag("one")\nb = Tag("two")\nc = Tag("three")\n'
do
  local page, b = build('root = Stack([a, b, c], "row", "s", "start", "between")\n' .. ROW3)
  ok("between: no error card", page.error == nil, page.error)
  ok("between: first child at the left", b.a and b.a.x == 48, b.a and b.a.x)
  ok("between: last child flush right", b.c and math.abs((b.c.x + b.c.w) - (48 + 1168)) <= 1, b.c and (b.c.x + b.c.w))
  local g1, g2 = b.b.x - (b.a.x + b.a.w), b.c.x - (b.b.x + b.b.w)
  ok("between: equal gaps", math.abs(g1 - g2) <= 1, g1 .. " vs " .. g2)
end
do
  local _, b = build('root = Stack([a, b, c], "row", "s", "start", "center")\n' .. ROW3)
  local left, right = b.a.x - 48, (48 + 1168) - (b.c.x + b.c.w)
  ok("center: equal margins", math.abs(left - right) <= 1, left .. " vs " .. right)
  ok("center: gap s between", b.b.x - (b.a.x + b.a.w) == T.space.s, b.b.x - (b.a.x + b.a.w))
end
do
  local _, b = build('root = Stack([a, b, c], "row", "s", "start", "end")\n' .. ROW3)
  ok("end: last child flush right", math.abs((b.c.x + b.c.w) - (48 + 1168)) <= 1)
end
do
  local _, b = build('root = Stack([a, b, c], "row", "s", "start", "evenly")\n' .. ROW3)
  local m0, g1, g2, m1 = b.a.x - 48, b.b.x - (b.a.x + b.a.w), b.c.x - (b.b.x + b.b.w), (48 + 1168) - (b.c.x + b.c.w)
  ok("evenly: margins equal the gaps", math.abs(m0 - m1) <= 1 and math.abs(g1 - g2) <= 1 and math.abs(g1 - m0 - T.space.s) <= 2,
    table.concat({ m0, g1, g2, m1 }, " "))
end
do
  local _, b = build('root = Stack([a, b], "row", "m", "center")\na = Text("short")\nb = Text("' .. ("long words "):rep(30) .. '")\n')
  ok("row align center: the short child sits in the middle",
    math.abs((b.a.y + b.a.h / 2) - (b.b.y + b.b.h / 2)) <= 1, (b.a.y + b.a.h / 2) .. " vs " .. (b.b.y + b.b.h / 2))
  ok("row: the long child wraps inside the row", b.b.x + b.b.w <= 48 + 1168 + 1, b.b.x + b.b.w)
end
do
  local _, b = build('root = Stack([a, b], "column", "l", "center")\na = Tag("x")\nb = Tag("wider tag")\n')
  ok("column align center: centred", math.abs((b.a.x + b.a.w / 2) - (48 + 584)) <= 1, b.a.x + b.a.w / 2)
  ok("column gap l", b.b.y - (b.a.y + b.a.h) == T.space.l, b.b.y - (b.a.y + b.a.h))
end
do
  local tags = {}
  for i = 1, 14 do tags[i] = "t" .. i end
  local text = "root = Stack([" .. table.concat(tags, ", ") .. '], "row", "s", "start", "start", true)\n'
  for i = 1, 14 do text = text .. "t" .. i .. ' = Tag("tag number ' .. i .. '")\n' end
  local page, b = build(text)
  ok("wrap: no error card", page.error == nil, page.error)
  local rows, inside = {}, true
  for i = 1, 14 do
    local t = b["t" .. i]
    rows[t.y] = true
    if t.x < 48 or t.x + t.w > 48 + 1168 + 1 then inside = false end
  end
  local n = 0
  for _ in pairs(rows) do n = n + 1 end
  ok("wrap: several lines", n >= 2, n)
  ok("wrap: every child inside the row", inside)
  ok("wrap: in order", b.t2.y > b.t1.y or b.t2.x > b.t1.x)
end
do
  local page = build('root = Stack([], "row")\n')
  ok("empty Stack: no error", page.error == nil, page.error)
  local p2 = build('root = Stack([a])\na = Text("' .. ("x"):rep(600) .. '")\n')
  ok("a 600-letter word: no error card", p2.error == nil, p2.error)
  -- A word wider than the line is broken (CSS overflow-wrap: anywhere), so
  -- it neither widens its column nor makes the other texts wrap at its width.
  local long = 'root = Stack([a, b])\na = Text("' .. ("x"):rep(600) .. '", "heading")\nb = Text("'
    .. ("short words "):rep(30) .. '")\n'
  local hs = {}
  for _, width in ipairs({ 1168, 200 }) do
    local page = build(long, { width = width })
    local widest = 0
    for _, it in ipairs(page.items) do widest = math.max(widest, it.w) end
    ok("a long word at width " .. width .. ": nothing wider than the page", widest <= width + 1, widest)
    hs[width] = page.bottom
  end
  ok("a long word: a narrower page is taller", hs[200] > hs[1168], hs[200] .. " vs " .. hs[1168])
end

-- Content-sized cards (D6) and table cells (D5) ---------------------------------------------------

do
  local p = build('root = Stack([a])\na = Text("Hi")\n', { fit = { min = 320, max = 800 }, width = 800 })
  ok("fit: a short card takes the min width", p.width == 320, p.width)
  local p2 = build('root = Stack([a])\na = Text("' .. ("many words "):rep(40) .. '")\n', { fit = { min = 320, max = 800 }, width = 800 })
  ok("fit: a long card takes the max width", p2.width == 800, p2.width)
end
do
  local long = ("a long cell that has to wrap onto lines "):rep(3)
  local page, b = build('root = Stack([t])\nt = Table([Col("Name", ["' .. long .. '", "b"]), Col("Km", [5, 8])])\n')
  local tb = b.t
  ok("table: laid out", tb ~= nil and page.error == nil, page.error)
  local lines, outside = 0, false
  local lh = math.floor(T.type.data.size * 1.3)
  local ys = {}
  for _, it in ipairs(page.items) do
    for _, op in ipairs(it.ops) do
      if op.op == "text" then
        if op.text:find("wrap", 1, true) or op.text:find("cell", 1, true) then
          lines = lines + 1
          ys[#ys + 1] = op.y
        end
        local w = #op.text * T.type[op.role].size * 0.5
        if op.x < tb.x or op.x + w > tb.x + tb.w + 1 then outside = true end
      end
    end
  end
  ok("table: a long cell wraps onto several lines", lines >= 3, lines)
  table.sort(ys)
  local even = true
  for i = 2, #ys do
    if ys[i] - ys[i - 1] < lh - 1 then even = false end
  end
  ok("table: wrapped lines are a line height apart", even)
  ok("table: no text outside the table", not outside)
end

-- Below on whole pixels ----------------------------------------------------------------------------

do
  local s = session('root = Card([a])\na = TextContent("Answer")\n', CHAT)
  local page = layout.build(s:root(), new_env({ below = { [s:root().id] = 421.2 } }))
  ok("below: starts on the pixel at or under the line", page.boxes[s:root().id].y == 422, page.boxes[s:root().id].y)
end

-- The golden -------------------------------------------------------------------------------------

local MOD = 2147483647
local h = 7
local function line(s)
  for i = 1, #s do h = (h * 31 + s:byte(i)) % MOD end
  h = (h * 31 + 10) % MOD
end
local function q(v) return string.format("%d", math.floor(v * 16 + 0.5)) end
local function hash_page(label, page)
  line("== " .. label .. " " .. q(page.bottom) .. " " .. q(page.width or 0) .. " " .. tostring(page.error))
  for _, it in ipairs(page.items) do
    line(tostring(it.id) .. " " .. q(it.x) .. " " .. q(it.y) .. " " .. q(it.w) .. " " .. q(it.h))
    for _, op in ipairs(it.ops) do
      if op.op == "text" then line("  " .. op.text .. " " .. q(op.x) .. " " .. q(op.y)) end
    end
  end
end

local PAGES = {
  { "trip", harness.lib }, { "hotels", harness.lib },
  { "cafe/1-try", CHAT }, { "cafe/2-compare", CHAT }, { "cafe/3-practice", CHAT }, { "cafe/4-review", CHAT },
  { "gallery/1-text", CHAT }, { "gallery/2-forms", CHAT }, { "gallery/3-data", CHAT },
  { "gallery/4-more-forms", CHAT }, { "gallery/5-lists", CHAT }, { "gallery/6-charts", CHAT },
  { "gallery/7-shares", CHAT }, { "gallery/8-images", CHAT },
}
local texts = {}
for _, p in ipairs(PAGES) do
  local text = harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. p[1] .. ".oui")
  texts[p[1]] = text
  for _, scale in ipairs({ 1, 0.6 }) do
    local s = session(text, p[2])
    hash_page(p[1] .. " " .. scale, layout.build(s:root(), new_env({ scale = scale, card = p[1] })))
  end
end
for _, j in ipairs({ "start", "center", "end", "between", "around", "evenly" }) do
  for _, a in ipairs({ "start", "center", "end", "stretch" }) do
    for _, wrap in ipairs({ "false", "true" }) do
      local text = 'root = Stack([x, c, y], "row", "m", "' .. a .. '", "' .. j .. '", ' .. wrap .. ')\n'
        .. 'x = Tag("one")\ny = Text("' .. ("two words "):rep(9) .. '")\n'
        .. 'c = Card("Card", [Text("inside")])\n'
      local s = session(text)
      hash_page(j .. "/" .. a .. "/" .. wrap, layout.build(s:root(), new_env()))
    end
  end
end
local digest = h
if os.getenv("LAYOUT_GOLDEN_WRITE") == "1" then
  print("layout golden digest: " .. digest)
else
  local want
  for l in io.lines(TESTS .. "/layout_golden.txt") do want = want or tonumber(l:match("^(%d+)$")) end
  ok("box golden as recorded (the same on every runtime)", digest == want, tostring(digest) .. " vs recorded " .. tostring(want))
end

-- Streaming equals batch -----------------------------------------------------------------------------

local function same(a, b)
  if #a.items ~= #b.items or a.bottom ~= b.bottom then return false, "items or bottom" end
  for i, x in ipairs(a.items) do
    local y = b.items[i]
    -- Node ids depend on the order the parser met the names, so they may
    -- differ; the items must not.
    if x.seedkey ~= y.seedkey or x.x ~= y.x or x.y ~= y.y or x.w ~= y.w or x.h ~= y.h or #x.ops ~= #y.ops then
      return false, "item " .. tostring(x.id)
    end
  end
  return true
end
for _, p in ipairs(PAGES) do
  local text = texts[p[1]]
  local whole = layout.build(session(text, p[2]):root(), new_env({ card = p[1] }))
  local cuts = {}
  for i = 1, #text do
    if text:sub(i, i) == "\n" or i % 7 == 0 then cuts[#cuts + 1] = i end
  end
  local s = openui.session{ library = p[2] }
  local at = 0
  for _, c in ipairs(cuts) do
    s:push(text:sub(at + 1, c))
    at = c
  end
  s:push(text:sub(at + 1))
  s:finish()
  local good, why = same(whole, layout.build(s:root(), new_env({ card = p[1] })))
  ok(p[1] .. ": streamed in pieces equals batch", good, why)
end

-- Stable hands -----------------------------------------------------------------------------------------

local function dump_ops(item)
  local out = {}
  for _, op in ipairs(item.ops) do
    local parts = { op.op, tostring(op.phase), tostring(op.text), tostring(op.font) }
    for _, v in ipairs(op.pts or {}) do parts[#parts + 1] = string.format("%.6f", v) end
    for _, w in ipairs(op.words or {}) do
      parts[#parts + 1] = w.text .. "@" .. w.x .. "/" .. w.dy .. "/" .. w.scale
    end
    out[#out + 1] = table.concat(parts, ",")
  end
  return table.concat(out, ";")
end
do
  local base = 'root = Card([a, b])\na = TextContent("Hello there, this is the first answer, with words to vary")\n'
    .. 'b = Callout("info", "Note", "Something to know")\n'
  local env = new_env({ card = "kobo-7" })
  local p1 = layout.build(session(base, CHAT):root(), env)
  local p2 = layout.build(session(base, CHAT):root(), env)
  local more = openui.merge(base, 'root = Card([a, b, c])\nc = TextContent("One more part")')
  local p3 = layout.build(session(more, CHAT):root(), env)
  local function index(p)
    local t = {}
    for _, it in ipairs(p.items) do t[tostring(it.id)] = dump_ops(it) end
    return t
  end
  local i1, i2, i3 = index(p1), index(p2), index(p3)
  local twice, edit = true, true
  for id, d in pairs(i1) do
    if i2[id] ~= d then twice = false end
    if id ~= "1" and i3[id] ~= d then edit = false end
  end
  ok("stable: the same card twice gives the same ops", twice)
  ok("stable: an added part keeps the others' ops", edit)
  local words = 0
  for _, it in ipairs(p1.items) do
    for _, op in ipairs(it.ops) do
      if op.words then words = words + #op.words end
    end
  end
  ok("handwritten lines carry their words", words > 5, words)
end

-- Hands: body text in the card's hand, headings always in Caveat (user
-- decision, 14 Dec 2026), unvaried, so the drawn underline fits them.
do
  local B = require("eink.box")
  local text = 'root = Card([head, body])\nhead = CardHeader("Speak early", "Portuguese")\n'
    .. 'body = TextContent("Say every new word three times, aloud.")'
  local seen = {}
  for i = 1, 40 do
    local card = "kobo-" .. i
    local hand = B.hand_of(card)
    seen[hand] = true
    local page = layout.build(session(text, CHAT):root(), new_env({ card = card }))
    local good = true
    for _, it in ipairs(page.items) do
      for _, op in ipairs(it.ops) do
        if op.op == "text" and op.role == "heading" and (op.font ~= T.heading_hand or op.words ~= nil) then good = false end
        if op.op == "text" and op.role == "prose" and (op.font ~= hand or op.words == nil) then good = false end
      end
    end
    if not good then
      ok("hands on card " .. card, false, hand)
      break
    end
  end
  ok("hands: every heading in " .. T.heading_hand .. ", unvaried; body text in the card's hand, varied", true)
  ok("hands: every card writes in Caveat (user decision, 14 Dec 2026)", seen.caveat and next(seen, "caveat") == nil
    and next(seen) == "caveat")
end

print(string.format("layout: %d passed, %d failed  (%s)", pass, fail, _VERSION .. (jit and (" / " .. jit.version) or "")))
if fail > 0 then os.exit(1) end
