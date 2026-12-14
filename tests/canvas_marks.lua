-- Checks for Claude's marks on the user's handwriting (adapters/eink/canvas/marks.lua):
-- the openui-marks wire format, targets resolved against the ink map, the
-- geometry of every kind (inside its paint box, deterministic, never touching
-- the user's ink), notes placed in free space and never on the writing, ids,
-- removal (Claude's marks only), the eraser hit test, orphans, the page-file
-- round trip, the set-of-mark labels, and junk that never raises.
--
-- Usage: luajit tests/canvas_marks.lua   or   lua tests/canvas_marks.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
local marks = require("eink.canvas.marks")
local inkmap = require("eink.inkmap")
local S = require("eink.canvas.scene")
local G = require("eink.canvas.geom")
local openui = require("openui")

local T = L.suite("canvas_marks")
local ok = T.ok

-- Synthetic handwriting: a word is a few cursive zigzag strokes, 40 px tall.
local function word(x, y, w, letters)
  local strokes = {}
  local per = w / letters
  for i = 0, letters - 1 do
    local s = {}
    local x0 = x + i * per
    for k = 0, 6 do
      s[#s + 1] = { x = x0 + per * 0.8 * k / 6, y = y + ((k % 2 == 0) and 0 or 40), w = 3 }
    end
    strokes[#strokes + 1] = s
  end
  return strokes
end
local function page_ink()
  local ink = {}
  local function put(list) for _, s in ipairs(list) do ink[#ink + 1] = s end end
  put(word(30, 30, 120, 3))   -- w1 "Teh"
  put(word(220, 32, 120, 3))  -- w2 "cat"
  put(word(30, 150, 180, 4))  -- w3 "sits"  (line 2)
  put(word(280, 150, 90, 2))  -- w4 "on"
  return ink
end
local function deep(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for k, v in pairs(a) do if not deep(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end
local function copy(t)
  if type(t) ~= "table" then return t end
  local c = {}
  for k, v in pairs(t) do c[k] = copy(v) end
  return c
end

local ink = page_ink()
local map = inkmap.build(ink)
ok("the synthetic page has 4 words on 2 lines", #map.words == 4 and #map.lines == 2,
  #map.words .. " words, " .. #map.lines .. " lines")

-- The wire format --------------------------------------------------------------------------------

do
  local s = marks.parse_line('{"kind":"underline","target":"w1"}')
  ok("parse: underline", s and s.kind == "underline" and s.target[1] == "w1")
  s = marks.parse_line('{"kind":"wavy-underline","target":["w1","w2"]}')
  ok("parse: alias and a target list", s and s.kind == "wave" and #s.target == 2)
  s = marks.parse_line('  {"kind":"arrow","target":"w2","text":"The"}  ')
  ok("parse: an arrow is a note with text", s and s.kind == "note" and s.text == "The")
  s = marks.parse_line('{"kind":"note","target":"w2","text":"' .. string.rep("ab ", 50) .. '"}')
  ok("parse: a note is cut to 80 characters", s and #s.text <= 80 and s.cut == true, s and #s.text)
  s = marks.parse_line('{"kind":"note","target":"w2","text":"Olá, ação é ótimo ' .. string.rep("é", 90) .. '"}')
  local n = 0
  for _ in (s and s.text or ""):gmatch("[^\128-\191]") do n = n + 1 end
  ok("parse: a cut note stays whole UTF-8 characters", s and n <= 80 and n >= 79, n)
  local r, why = marks.parse_line('{"kind":"note","target":"w2"}')
  ok("parse: a note needs text", r == nil and why ~= nil)
  r, why = marks.parse_line('{"kind":"sparkle","target":"w2"}')
  ok("parse: unknown kind", r == nil and why:find("unknown kind") ~= nil, why)
  r, why = marks.parse_line("not json")
  ok("parse: not JSON", r == nil and why ~= nil)
  r, why = marks.parse_line("")
  ok("parse: a blank line is nothing", r == nil and why == nil)
  r, why = marks.parse_line("```openui-marks")
  ok("parse: a fence line is nothing", r == nil and why == nil)
  s = marks.parse_line('{"remove":["m2","m3"]}')
  ok("parse: remove", s and s.remove and #s.remove == 2)
  s = marks.parse_line('{"remove":"m2"}')
  ok("parse: remove one", s and s.remove and s.remove[1] == "m2")
  s = marks.parse_line('{"clear":true}')
  ok("parse: clear", s and s.clear == true)
  s = marks.parse_line('{"kind":"tick"}')
  ok("parse: no target means the whole card", s and s.target[1] == "card")
  r = marks.parse_line('{"kind":"tick","target":' .. string.rep("1", 3000) .. "}")
  ok("parse: a line past the byte limit is refused", r == nil)
  local specs, bad = marks.parse('{"kind":"circle","target":"w3"}\n\nbad\n{"kind":"box","target":"l2"}\n')
  ok("parse: many lines, bad ones reported with their number", #specs == 2 and #bad == 1 and bad[1].line == 3)
end

-- Targets ----------------------------------------------------------------------------------------

do
  local m = marks.resolve(marks.parse_line('{"kind":"underline","target":"w1"}'), map)
  ok("resolve: a word's box", m and m.box.x <= 30 and m.box.x + m.box.w >= 140 and #m.boxes == 1)
  m = marks.resolve(marks.parse_line('{"kind":"underline","target":"l1"}'), map)
  ok("resolve: a line is its words", m and m.box.x <= 30 and m.box.x + m.box.w >= 330 and #m.boxes == 1)
  m = marks.resolve(marks.parse_line('{"kind":"underline","target":"w2-w3"}'), map)
  ok("resolve: a run over two lines gives a box per line", m and #m.boxes == 2, m and #m.boxes)
  m = marks.resolve(marks.parse_line('{"kind":"strike","target":"w3..w2"}'), map)
  ok("resolve: a run written backwards", m and #m.boxes == 2)
  m = marks.resolve(marks.parse_line('{"kind":"box","target":"card"}'), map)
  ok("resolve: the whole card", m and m.box.y <= 30 and m.box.y + m.box.h >= 190)
  local r, why = marks.resolve(marks.parse_line('{"kind":"box","target":"w9"}'), map)
  ok("resolve: an unknown word", r == nil and why:find("w9") ~= nil, why)
  r, why = marks.resolve(marks.parse_line('{"kind":"box","target":"w1"}'), inkmap.build({}))
  ok("resolve: a card without writing", r == nil and why ~= nil)
  m = marks.resolve(marks.parse_line('{"kind":"caret","target":"w2","side":"after"}'), map)
  ok("resolve: caret side", m and m.side == "after")
  m = marks.resolve(marks.parse_line('{"kind":"bracket","target":"l2","side":"middle"}'), map)
  ok("resolve: a bad bracket side is left", m and m.side == "left")
end

-- Geometry of every kind --------------------------------------------------------------------------

local function points_inside(it)
  for _, op in ipairs(it.ops) do
    if op.op == "stroke" then
      for i = 1, #op.pts - 1, 2 do
        local x, y = op.pts[i], op.pts[i + 1]
        if x - 1 < it.x or x + 1 > it.x + it.w or y - 1 < it.y or y + 1 > it.y + it.h then return false end
      end
    end
  end
  return true
end

for _, kind in ipairs(marks.KINDS) do
  local before = copy(ink)
  local line = '{"kind":"' .. kind .. '","target":"w1-w2"' .. (kind == "note" and ',"text":"The cat"' or "") .. "}"
  local m = marks.resolve(marks.parse_line(line), map)
  local list = {}
  marks.add(list, m, "kobo-1")
  if kind == "note" then marks.place_note(m, { blocked = (function()
    local r = {}
    for _, W in ipairs(map.words) do r[#r + 1] = W.box end
    return r
  end)() }) end
  local it = marks.item(m)
  ok(kind .. ": drawn", it ~= nil and #it.ops > 0)
  if it then
    ok(kind .. ": every stroke point inside its paint box (nib included)", points_inside(it))
    local again = marks.item(m)
    ok(kind .. ": the same seed draws the same strokes", deep(it.ops, again.ops))
    local strokes = 0
    for _, op in ipairs(it.ops) do if op.op == "stroke" then strokes = strokes + 1 end end
    ok(kind .. ": strokes are Claude's thin black pen", (function()
      for _, op in ipairs(it.ops) do
        if op.op == "stroke" and (op.pen ~= marks.PEN or op.color ~= nil) then return false end
      end
      return true
    end)())
    if kind == "note" then
      local texts = 0
      for _, op in ipairs(it.ops) do if op.op == "text" then texts = texts + 1 end end
      ok("note: text and an arrow", texts >= 1 and strokes >= 3, texts .. " text, " .. strokes .. " strokes")
    end
  end
  ok(kind .. ": the user's ink is unchanged", deep(before, ink))
end

do
  local m = marks.resolve(marks.parse_line('{"kind":"underline","target":"w2-w3"}'), map)
  marks.add({}, m, "k")
  local it = marks.item(m)
  local n = 0
  for _, op in ipairs(it.ops) do if op.op == "stroke" then n = n + 1 end end
  ok("underline over two lines: one line under each", n == 2, n)
  -- The underline sits under the words, not on them.
  local low = true
  for _, op in ipairs(it.ops) do
    for i = 2, #op.pts, 2 do if op.pts[i] < 70 and op.pts[i] > 30 then low = false end end
  end
  ok("underline: below the writing", low)
end

-- Notes: free space, never on the writing -----------------------------------------------------------

do
  local scene = S.new()
  local c = S.add(scene, { id = "kobo-1", x = 1000, y = 2000, w = 400, h = 240, page = {} })
  S.add(scene, { id = "other", x = 1450, y = 2000, w = 300, h = 300, page = {} })
  local m = marks.resolve(marks.parse_line('{"kind":"note","target":"w2","text":"Did you mean the?"}'), map)
  marks.add({}, m, c.id)
  local blocked = {}
  for _, W in ipairs(map.words) do blocked[#blocked + 1] = W.box end
  marks.place_note(m, { scene = scene, card = c, blocked = blocked, line_height = 60,
    measure = function(s) return #s * 22 end, view = { x = 800, y = 1800, w = 1264, h = 1400 } })
  local n = m.note
  ok("note: placed", n and n.w > 0 and n.h > 0)
  local on_ink = false
  for _, s in ipairs(ink) do
    for _, p in ipairs(s) do
      if p.x >= n.x and p.x <= n.x + n.w and p.y >= n.y and p.y <= n.y + n.h then on_ink = true end
    end
  end
  ok("note: never on the user's writing", not on_ink)
  local nb = { x = n.x + c.x, y = n.y + c.y, w = n.w, h = n.h }
  ok("note: not on another card", not G.overlaps(nb, S.get(scene, "other").pb, 0))
  local it = marks.item(m)
  ok("note: inside its paint box", it and points_inside(it))
  -- The note is all within 80 characters.
  local all = table.concat(n.lines, " ")
  ok("note: the text kept", all == "Did you mean the?", all)
  -- Random scenes: the note never lands on any word of the card.
  local rng = L.rng(7)
  local bad = 0
  for _ = 1, 200 do
    local sc = S.new()
    local cc = S.add(sc, { id = "c", x = rng.int(-500, 500), y = rng.int(-500, 500), w = 420, h = 260, page = {} })
    for k = 1, rng.int(0, 6) do
      S.add(sc, { id = "o" .. k, x = cc.x + rng.int(-900, 900), y = cc.y + rng.int(-700, 700), w = rng.int(320, 700),
        h = rng.int(100, 500), page = {} })
    end
    local mm = marks.resolve(marks.parse_line('{"kind":"note","target":"w' .. rng.int(1, 4) .. '","text":"'
      .. string.rep("x", rng.int(1, 80)) .. '"}'), map)
    marks.add({}, mm, "c")
    marks.place_note(mm, { scene = sc, card = cc, blocked = blocked, line_height = 60,
      measure = function(s) return #s * 18 end })
    local nn = mm.note
    for _, b in ipairs(blocked) do
      if G.overlaps({ x = nn.x, y = nn.y, w = nn.w, h = nn.h }, b, 0) then bad = bad + 1 end
    end
  end
  ok("note: 200 random scenes, never over a word", bad == 0, bad)
end

-- The list: ids, limits, removal -------------------------------------------------------------------------

do
  local list = {}
  local a = marks.add(list, marks.resolve(marks.parse_line('{"kind":"tick","target":"w1"}'), map), "k")
  local b = marks.add(list, marks.resolve(marks.parse_line('{"kind":"cross","target":"w2"}'), map), "k")
  ok("ids m1, m2", a.id == "m1" and b.id == "m2")
  ok("each mark has its own seed", a.seed ~= b.seed)
  ok("remove one", marks.remove(list, { "m1" }) == 1 and #list == 1 and list[1].id == "m2")
  local c = marks.add(list, marks.resolve(marks.parse_line('{"kind":"box","target":"w3"}'), map), "k")
  ok("a removed id is not given again", c.id == "m3", c.id)
  list[#list + 1] = { id = "u1", kind = "box", box = { x = 0, y = 0, w = 1, h = 1 }, by = "user" }
  ok("remove all takes Claude's marks only", marks.remove(list, { "*" }) == 2 and #list == 1 and list[1].by == "user")
  local full = {}
  for _ = 1, marks.LIMITS.marks do marks.add(full, marks.resolve(marks.parse_line('{"kind":"tick","target":"w1"}'), map), "k") end
  local r, why = marks.add(full, marks.resolve(marks.parse_line('{"kind":"tick","target":"w1"}'), map), "k")
  ok("at most " .. marks.LIMITS.marks .. " marks", r == nil and why ~= nil and #full == marks.LIMITS.marks)
end

-- The eraser hit test, and orphans ------------------------------------------------------------------------

do
  local list = {}
  local u = marks.add(list, marks.resolve(marks.parse_line('{"kind":"underline","target":"w1"}'), map), "k")
  local it = marks.item(u)
  local px, py = it.ops[1].pts[1], it.ops[1].pts[2]
  local hit = marks.hit(list, px + 30, py)
  ok("hit: on the underline", #hit == 1 and hit[1] == u.id, #hit)
  ok("hit: far from it, nothing", #marks.hit(list, 300, 400) == 0)
  ok("hit: on the word above the underline, nothing", #marks.hit(list, 80, 40) == 0)
  local n = marks.add(list, marks.resolve(marks.parse_line('{"kind":"note","target":"w4","text":"ok"}'), map), "k")
  marks.place_note(n, {})
  local nh = marks.hit(list, n.note.x + 2, n.note.y + 2)
  ok("hit: on a note's text", #nh == 1 and nh[1] == n.id)
  -- The user rubs out w1 entirely: its mark is an orphan, the other mark is not.
  local kept = {}
  for _, W in ipairs(map.words) do
    if W.id ~= "w1" then for _, i in ipairs(W.strokes) do kept[#kept + 1] = ink[i] end end
  end
  local map2 = inkmap.build(kept, { prev = map })
  local orphans = marks.orphans(list, map2)
  ok("orphans: the mark of an erased word", #orphans == 1 and orphans[1] == u.id, table.concat(orphans, ","))
end

-- The page file ------------------------------------------------------------------------------------

do
  local list = {}
  for _, line in ipairs({ '{"kind":"underline","target":"w2-w3"}', '{"kind":"note","target":"w1","text":"Olá ação"}',
    '{"kind":"caret","target":"w4","side":"after"}', '{"kind":"bracket","target":"l2"}' }) do
    local m = marks.add(list, marks.resolve(marks.parse_line(line), map), "kobo-3")
    if m.kind == "note" then marks.place_note(m, {}) end
  end
  local text = openui.json.encode({ marks = marks.encode(list) })
  local back = marks.decode(openui.js.get(openui.json.decode(text), "marks"))
  ok("file: every mark comes back", #back == #list)
  local same = true
  for i, m in ipairs(list) do
    local a, b = marks.item(m), marks.item(back[i])
    if not (a and b and deep(a.ops, b.ops)) then same = false end
  end
  ok("file: marks read back draw the same strokes", same)
  ok("file: the next id continues", back.next == 4 and marks.add(back, marks.resolve(marks.parse_line('{"kind":"tick","target":"w1"}'), map), "kobo-3").id == "m5")
  local rep = marks.report(list)
  ok("report: id, kind, target and a box per mark", #rep == 4 and rep[1].id == "m1" and rep[1].box.w > 0)
  local fine = pcall(function()
    for _, v in ipairs(L.JUNK) do marks.decode(v) end
    marks.decode({ { id = "m1", kind = "box", box = { x = 0 / 0, y = 0, w = 1, h = 1 } }, { id = {}, kind = 1 } })
    marks.decode(openui.json.decode('[{"id":"m1","kind":"note","box":{"x":1,"y":1,"w":1,"h":1},"note":{"x":1}}]'))
  end)
  ok("file: junk never raises", fine)
end

-- Set-of-mark labels -----------------------------------------------------------------------------------

do
  local labels = marks.som_labels(map, { measure = function(s) return #s * 11 end, height = 22 })
  ok("labels: one per word", #labels == #map.words)
  local over = 0
  for _, lab in ipairs(labels) do
    for _, W in ipairs(map.words) do if G.overlaps(lab, W.box, 0) then over = over + 1 end end
  end
  ok("labels: never over the writing", over == 0, over)
  ok("labels: the map list for the bridge", #marks.map_list(map) == 4 and marks.map_list(map)[1].id == "w1")
end

-- Junk never raises ----------------------------------------------------------------------------------------

do
  local rng = L.rng(11)
  local pieces = { "{", "}", '"kind"', ":", '"underline"', ",", '"target"', '"w1"', "[", "]", "null", "1e999", '"note"',
    '"text"', '"remove"', "true", '"clear"', '"side"', '"left"', "\0", "é" }
  local fine = pcall(function()
    for _ = 1, 3000 do
      local t = {}
      for _ = 1, rng.int(0, 12) do t[#t + 1] = rng.pick(pieces) end
      local spec = marks.parse_line(table.concat(t))
      if spec and spec.kind then
        local m = marks.resolve(spec, map)
        if m then
          marks.add({}, m, "k")
          if m.kind == "note" then marks.place_note(m, {}) end
          marks.item(m)
        end
      end
    end
    for _, v in ipairs(L.JUNK) do
      marks.parse_line(v); marks.resolve(v, map); marks.resolve({ kind = "box", target = v }, map)
      marks.item(v); marks.hit(v, 1, 1); marks.hit({ v }, v, v); marks.som_labels(v); marks.orphans(v, v)
      marks.words(map, v); marks.place_note(v, v); marks.report({ v })
    end
  end)
  ok("junk lines, specs and lists never raise", fine)
end

T.done()
