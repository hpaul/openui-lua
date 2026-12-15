-- Checks for removing cards (adapters/eink/canvas/remove.lua) and putting
-- carried cards down off other cards (adapters/eink/canvas/place.lua
-- unstack): deleting writing takes its answers (D15, answers of answers
-- too), deleting an answer keeps the writing; the question for 0, 1 and n
-- answers; the delete mark's tap target (HIT px, on the corner, clamped
-- into the view, on ROW px rows); the eraser decisions (Claude's card only
-- when the stroke took no ink but went over its items; emptied writing asks
-- only when it has answers); a drop over a card moves the carried cards as
-- one to a free place, a drop on free canvas stays.
--
-- Usage: luajit tests/canvas_remove.lua   or   lua tests/canvas_remove.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local Sc = require("eink.canvas.scene")
local P = require("eink.canvas.place")
local G = require("eink.canvas.geom")
local RM = require("eink.canvas.remove")

local S = L.suite("canvas_remove")
local ok = S.ok

local function join(t) return table.concat(t, ",") end

do -- plan: what goes together
  local sc = Sc.new()
  Sc.add(sc, { id = "w", x = 0, y = 0, w = 300, h = 200 })
  Sc.add(sc, { id = "a1", x = 400, y = 0, w = 300, h = 200, from = "w" })
  Sc.add(sc, { id = "a2", x = 400, y = 300, w = 300, h = 200, from = "a1" })
  Sc.add(sc, { id = "x", x = 0, y = 600, w = 300, h = 200 })
  ok("writing: it and its answers, answers of answers too", join(RM.plan(sc, "w")) == "w,a1,a2", join(RM.plan(sc, "w")))
  ok("an answer: it and its follow-up, the writing stays", join(RM.plan(sc, "a1")) == "a1,a2")
  ok("a lone card: only it", join(RM.plan(sc, "x")) == "x")
  ok("a card not there: nothing", #RM.plan(sc, "nope") == 0 and #RM.plan(nil, "w") == 0 and #RM.plan(sc, nil) == 0)
end

do -- plan of several cards (Claude's remove_cards): merged, the asked ones first
  local sc = Sc.new()
  Sc.add(sc, { id = "w", x = 0, y = 0, w = 300, h = 200 })
  Sc.add(sc, { id = "a1", x = 400, y = 0, w = 300, h = 200, from = "w" })
  Sc.add(sc, { id = "a2", x = 400, y = 300, w = 300, h = 200, from = "a1" })
  Sc.add(sc, { id = "a3", x = 0, y = 300, w = 300, h = 200, from = "w" })
  local all, asked = RM.plan(sc, { "a1", "a3", "nope", "a1" })
  ok("a list: every card's plan, merged once, asked ones first", join(all) == "a1,a3,a2" and asked == 2,
    join(all) .. " " .. tostring(asked))
  local one, n = RM.plan(sc, "w")
  ok("one id: as before, one asked", join(one) == "w,a1,a3,a2" and n == 1)
  ok("nothing there: none asked", select(2, RM.plan(sc, { "nope" })) == 0 and select(2, RM.plan(nil, "w")) == 0)
end

do -- which cards Claude may delete (user, 14 Dec: only its own answers)
  local sc = Sc.new()
  Sc.add(sc, { id = "w", x = 0, y = 0, w = 300, h = 200 })
  Sc.add(sc, { id = "a1", x = 400, y = 0, w = 300, h = 200, from = "w" })
  Sc.add(sc, { id = "a2", x = 400, y = 300, w = 300, h = 200, from = "a1" })
  Sc.add(sc, { id = "b", x = 0, y = 300, w = 300, h = 200, from = "w" })
  Sc.add(sc, { id = "inked", x = 0, y = 600, w = 300, h = 200, from = "w" })
  Sc.add(sc, { id = "pg", x = 400, y = 600, w = 300, h = 200 })
  local wrote = function(c) return c.id == "inked" or c.id == "a2" end
  local p = RM.claude(sc, { "b", "w", "inked", "a1", "pg", "gone", "b", 7 }, wrote)
  local why = {}
  for _, r in ipairs(p.refused) do why[r.id] = r.why end
  ok("only its own answers that nobody wrote on", join(p.asked) == "b", join(p.asked))
  ok("the user's writing: refused", why.w == RM.REFUSE.writing)
  ok("a page that answers nothing: refused", why.pg == RM.REFUSE.writing)
  ok("an answer the user wrote on: refused", why.inked == RM.REFUSE.wrote)
  ok("an answer whose follow-up the user wrote on: refused (it would go too)", why.a1 == RM.REFUSE.wrote_answer)
  ok("a card not there: refused", why.gone == RM.REFUSE.gone)
  ok("each id once; a non-string is skipped", #p.refused == 5, #p.refused)
  ok("bad input: nothing asked, nothing raised", #RM.claude(nil, { "b" }).asked == 0 and #RM.claude(sc, nil).asked == 0
    and RM.claude(sc, { "b" }, "junk").asked[1] == "b")
end

do -- the question
  ok("several cards: plural, the answers that go along counted",
    RM.question(1, 3) == "Delete these 4 cards?" and RM.question(0, 2) == string.format(RM.ASK_CARDS, 2), RM.question(1, 3))
  ok("one card asked: as the delete mark's", RM.question(0, 1) == RM.ASK and RM.question(2, 1) == RM.question(2))
  ok("no answers", RM.question(0) == RM.ASK and RM.ASK == "Delete this card?")
  ok("one answer", RM.question(1) == RM.ASK_ANSWER)
  ok("three answers", RM.question(3) == "Delete this card and its 3 answers?", RM.question(3))
  ok("bad input: the plain question", RM.question(nil) == RM.ASK and RM.question(0 / 0) == RM.ASK)
end

do -- the delete mark's tap target
  local view = { x = 0, y = 48, w = 1264, h = 1584 }
  local n, row = RM.T.HIT, RM.T.ROW
  local r = RM.cross_rect({ x = 100, y = 300, w = 400, h = 200 }, view)
  ok("HIT px square", r and r.w == n and r.h == n)
  ok("on the top-right corner (within a row)", r and math.abs(r.x + n / 2 - 500) <= row and math.abs(r.y + n / 2 - 300) <= row,
    r and (r.x .. "," .. r.y))
  ok("on the rows", r and (r.x - view.x) % row == 0 and (r.y - view.y) % row == 0)
  local off = RM.cross_rect({ x = 1000, y = 20, w = 600, h = 200 }, view)
  ok("a corner off screen: clamped into the view", off and G.inside(off, view), off and (off.x .. "," .. off.y))
  ok("a point in it hits (geom contains)", r and G.contains(r, r.x + 1, r.y + n - 1) and not G.contains(r, r.x + n, r.y))
  ok("a view smaller than HIT: none", RM.cross_rect({ x = 0, y = 0, w = 10, h = 10 }, { x = 0, y = 0, w = 40, h = 40 }) == nil)
  ok("bad rects: none", RM.cross_rect(nil, view) == nil and RM.cross_rect({ x = 0 / 0, y = 0, w = 1, h = 1 }, view) == nil)
  local p = RM.cross_at(700, 400, view)
  ok("cross_at: centred on the point (within a row), on the rows", p and math.abs(p.x + n / 2 - 700) <= row
    and math.abs(p.y + n / 2 - 400) <= row and (p.y - view.y) % row == 0)
  local q = RM.cross_at(1300, 10, view)
  ok("cross_at: a point off screen: clamped into the view", q and G.inside(q, view))
  ok("cross_at: bad points: none", RM.cross_at(0 / 0, 1, view) == nil and RM.cross_at(1, nil, view) == nil)
end

do -- the eraser
  local items = { { x = 20, y = 20, w = 200, h = 40 }, { x = 20, y = 80, w = 200, h = 40 } }
  ok("a path over an item touches", RM.touches({ { x = 5, y = 5 }, { x = 100, y = 30 } }, items, 0))
  ok("a path beside the items does not", not RM.touches({ { x = 300, y = 30 }, { x = 100, y = 70 } }, items, 0))
  ok("within tol it does", RM.touches({ { x = 225, y = 30 } }, items, 8))
  ok("bad points and rects are skipped", not RM.touches({ { x = 0 / 0, y = 30 }, 7 }, { false, { x = 1 } }, 4))
  ok("Claude's card, no ink taken, over its items: ask", RM.erase{ content = true, erased = 0, touched = true } == "ask")
  ok("Claude's card, the user's ink taken: no ask (rubbed out at once)",
    RM.erase{ content = true, erased = 2, touched = true } == nil)
  ok("Claude's card, beside its items: no ask", RM.erase{ content = true, erased = 0, touched = false } == nil)
  ok("writing (no content): never asks here", RM.erase{ content = false, erased = 0, touched = true } == nil)
  ok("emptied writing with an answer: ask", RM.emptied(1) == "ask")
  ok("emptied writing without answers: removed at once, as before", RM.emptied(0) == "remove" and RM.emptied(nil) == "remove")
end

do -- unstack: a drop over a card
  local sc = Sc.new()
  Sc.add(sc, { id = "base", x = 0, y = 0, w = 400, h = 300 })
  Sc.add(sc, { id = "c", x = 100, y = 100, w = 300, h = 200 })
  Sc.add(sc, { id = "ans", x = 450, y = 100, w = 300, h = 200, from = "c" })
  local dx, dy, how = P.unstack(sc, { "c", "ans" }, { view = { x = -2000, y = -2000, w = 4000, h = 4000 } })
  ok("overlapping: moved", (dx ~= 0 or dy ~= 0) and how ~= "clear", dx .. "," .. dy .. " " .. tostring(how))
  Sc.shift(sc, { "c", "ans" }, dx, dy)
  local c, a, b = Sc.get(sc, "c"), Sc.get(sc, "ans"), Sc.get(sc, "base")
  ok("then off the card it covered", not G.overlaps(c.pb, b.pb, 0) and not G.overlaps(a.pb, b.pb, 0))
  ok("the answer moved with it (D15)", a.x - c.x == 350 and a.y == c.y)
  local dx2, dy2, how2 = P.unstack(sc, { "c", "ans" }, {})
  ok("on free canvas: stays", dx2 == 0 and dy2 == 0 and how2 == "clear")
  ok("bad input: stays", select(3, P.unstack(nil, { "c" })) == "clear" and select(3, P.unstack(sc, { "nope" })) == "clear")
end

do -- put_down: the one group move (a drop, an agent's move_card): shift, unstack, raise
  local sc = Sc.new()
  Sc.add(sc, { id = "c", x = 2000, y = 0, w = 300, h = 200 })
  Sc.add(sc, { id = "ans", x = 2350, y = 0, w = 300, h = 200, from = "c" })
  Sc.add(sc, { id = "base", x = 0, y = 0, w = 400, h = 300 })
  local nx, ny, how = P.put_down(sc, { "c", "ans" }, -1900, 100, { view = { x = -2000, y = -2000, w = 6000, h = 6000 } })
  local c, a, b = Sc.get(sc, "c"), Sc.get(sc, "ans"), Sc.get(sc, "base")
  ok("put_down: moved by dx, dy, then off the card it covered", how ~= "clear" and (nx ~= 0 or ny ~= 0)
    and c.x == 100 + nx and c.y == 100 + ny and not G.overlaps(c.pb, b.pb, 0), tostring(how))
  ok("put_down: the answer keeps its place beside it", a.x - c.x == 350 and a.y == c.y)
  ok("put_down: raised above the rest, in their order", Sc.z(sc, "c") == 2 and Sc.z(sc, "ans") == 3)
  local x0 = Sc.get(sc, "c").x
  local zx, zy, zhow = P.put_down(sc, { "c", "ans" }, 0, 0, {})
  ok("put_down on free canvas: no nudge", zx == 0 and zy == 0 and zhow == "clear" and Sc.get(sc, "c").x == x0)
  local good = true
  for _, j in ipairs(L.JUNK) do
    good = good and pcall(P.put_down, sc, { j }, j, j, j) and pcall(P.put_down, sc, j, j, j, j) and pcall(P.put_down, nil, j, j, j, j)
  end
  ok("put_down: junk never raises", good)
end

S.done()
