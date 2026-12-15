-- Checks for card placement (adapters/eink/canvas/place.lua): a placed card
-- never overlaps a card (the gap respected); the target itself when free;
-- every anchor side; inside the view when there is room; the walled-in
-- fallback; deterministic results; free regions r1..r6 (§14) that overlap no
-- paint box, start on the screen when they can and take their size from the
-- free space between cards, not the screen (D20), and resolve when stale; a
-- place chosen earlier kept, narrowed or moved when cards came (P.keep);
-- push-down (D5) that moves only cards below and leaves no new overlap, and
-- its mirror pull-up (a fold closed) that moves them up, never into a card.
--
-- Usage: luajit tests/canvas_place.lua   or   lua tests/canvas_place.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local Sc = require("eink.canvas.scene")
local P = require("eink.canvas.place")
local G = require("eink.canvas.geom")

local S = L.suite("canvas_place")
local ok = S.ok
local GAP = P.CARD_GAP
local BL = { l = 9, t = 9, r = 15, b = 15 }

-- Whether a paint box clears every card by `gap` (except `skip`).
local function clear(scene, box, gap, skip)
  for _, c in ipairs(scene.cards) do
    if not (skip and skip[c.id]) and c.pb.w > 0 and c.pb.h > 0 and G.overlaps(box, c.pb, gap) then return false, c.id end
  end
  return true
end

local function paint_of(x, y, w, h, bl)
  bl = bl or BL
  return { x = x - bl.l, y = y - bl.t, w = w + bl.l + bl.r, h = h + bl.t + bl.b }
end

local function random_scene(r, n, spread)
  local scene = Sc.new()
  for i = 1, n do
    Sc.add(scene, { id = "c" .. i, x = r.int(-spread, spread), y = r.int(-spread, spread),
      w = r.int(320, 900), h = r.int(100, 900), bleed = BL, rot = r.f() < 0.15 and r.num(-10, 10) or 0 })
  end
  return scene
end

local VIEW = { x = 0, y = 0, w = 1264, h = 1600 }

do -- the target itself when it is free; the view centre without a place
  local scene = Sc.new()
  local x, y, how = P.place(scene, nil, { w = 400, h = 200, bleed = BL }, VIEW)
  local pb = paint_of(x, y, 400, 200)
  ok("empty canvas: the card is centred in the view",
    math.abs(pb.x + pb.w / 2 - 632) <= 1 and math.abs(pb.y + pb.h / 2 - 800) <= 1 and how == "free", x .. "," .. y)
  local ax, ay, how2 = P.place(scene, { x = 50, y = 70 }, { w = 400, h = 200, bleed = BL }, VIEW)
  ok("a free x, y is taken as is", ax == 50 and ay == 70 and how2 == "as_is")
end

do -- random scenes: never overlaps, deterministic, in the view when there is room
  local r = L.rng(301)
  local bad, det, inview, inview_n = 0, 0, 0, 0
  for trial = 1, 300 do
    local scene = random_scene(r, r.int(0, 40), r.pick({ 800, 2000, 5000 }))
    local w, h = r.int(320, 1000), r.int(100, 700)
    local spec
    local k = r.f()
    if k < 0.3 then spec = nil
    elseif k < 0.6 and #scene.cards > 0 then
      spec = { anchor = scene.cards[r.int(1, #scene.cards)].id, side = r.pick({ "below", "right", "left", "above", "diagonal" }) }
    else spec = { x = r.int(-3000, 3000), y = r.int(-3000, 3000) } end
    local x, y, how = P.place(scene, spec, { w = w, h = h, bleed = BL }, VIEW)
    local pb = paint_of(x, y, w, h)
    local good, who = clear(scene, pb, GAP)
    if not good then
      bad = bad + 1
      if bad < 4 then print("  trial " .. trial .. " overlaps " .. tostring(who) .. " (" .. tostring(how) .. ")") end
    end
    local x2, y2 = P.place(scene, spec, { w = w, h = h, bleed = BL }, VIEW)
    if x2 ~= x or y2 ~= y then det = det + 1 end
    if spec == nil then
      -- Room in the view: some free spot exists on a coarse grid inside it.
      local room = false
      for gx = VIEW.x, VIEW.x + VIEW.w - pb.w, 16 do
        for gy = VIEW.y, VIEW.y + VIEW.h - pb.h, 16 do
          if not room and clear(scene, { x = gx, y = gy, w = pb.w, h = pb.h }, GAP) then room = true end
        end
        if room then break end
      end
      if room then
        inview_n = inview_n + 1
        if not G.inside(pb, VIEW) then
          inview = inview + 1
          print("  trial " .. trial .. ": " .. #scene.cards .. " cards, card " .. w .. "x" .. h .. " at " .. x .. "," .. y)
        end
      end
    end
  end
  ok("300 random placements never overlap a card (gap kept)", bad == 0, bad)
  ok("the same input gives the same place", det == 0, det)
  ok("inside the view whenever a coarse search finds room (" .. inview_n .. " cases)", inview == 0, inview)
end

do -- every anchor side
  local scene = Sc.new()
  Sc.add(scene, { id = "a", x = 0, y = 0, w = 600, h = 400, bleed = BL })
  local apb = Sc.get(scene, "a").pb
  local card = { w = 300, h = 200, bleed = BL }
  local function pbox(side)
    local x, y, how = P.place(scene, { anchor = "a", side = side }, card, VIEW)
    return paint_of(x, y, 300, 200), how
  end
  local b, how = pbox("below")
  ok("below: under the anchor, gap away, left edges aligned", b.y == apb.y + apb.h + GAP and b.x == apb.x and how == "anchor", how)
  b = pbox("right")
  ok("right: beside it, tops aligned", b.x == apb.x + apb.w + GAP and b.y == apb.y)
  b = pbox("left")
  ok("left", b.x + b.w + GAP == apb.x and b.y == apb.y)
  b = pbox("above")
  ok("above", b.y + b.h + GAP == apb.y and b.x == apb.x)
  local nb = pbox("sideways")
  ok("an unknown side means below", nb.y == apb.y + apb.h + GAP)
  -- Something already on the right: the card goes to the nearest free spot instead.
  Sc.add(scene, { id = "blocker", x = apb.x + apb.w + GAP + 20, y = 0, w = 400, h = 400, bleed = BL })
  b = pbox("right")
  ok("a blocked side gives a free spot near it", clear(scene, b, GAP))
  ok("unknown anchor falls back to the view centre", select(3, P.place(scene, { anchor = "zz" }, card, VIEW)) ~= nil)
end

do -- walled in: right of everything
  local scene = Sc.new()
  Sc.add(scene, { id = "w", x = -1e6, y = -1e6, w = 2400, h = 20000, bleed = BL })
  -- A card too big for any spot the search tries near a tiny view is still placed clear.
  local x, y = P.place(scene, nil, { w = 2400, h = 600, bleed = BL }, { x = -1e6 + 100, y = -1e6 + 100, w = 200, h = 200 })
  ok("a card always gets a clear place", clear(scene, paint_of(x, y, 2400, 600), GAP))
  -- Force the walled-in branch with a scene of one huge box and inside = false + no near cards tried.
  local saved_out, saved_in = P.NEAR_OUTSIDE, P.NEAR_INSIDE
  P.NEAR_OUTSIDE, P.NEAR_INSIDE = 0, 0
  local wx, wy, how = P.free(scene, 500, 500, -1e6 + 1000, -1e6 + 1000, { gap = GAP })
  P.NEAR_OUTSIDE, P.NEAR_INSIDE = saved_out, saved_in
  local pb = Sc.get(scene, "w").pb
  ok("walled in: right of everything", how == "walled" and wx == pb.x + pb.w + GAP and wy == pb.y, how)
end

do -- regions (§14)
  local r = L.rng(302)
  local bad, det, outside, count, kinds = 0, 0, 0, 0, {}
  for trial = 1, 150 do
    local scene = random_scene(r, r.int(0, 25), r.pick({ 1500, 3000 }))
    Sc.add(scene, { id = "ink", x = r.int(100, 600), y = r.int(100, 900), w = r.int(320, 600), h = r.int(100, 400), bleed = BL })
    if r.f() < 0.3 then Sc.add(scene, { id = "ans", x = 900, y = 200, w = 300, h = 200, from = "ink", bleed = BL }) end
    local regs = P.regions(scene, "ink", VIEW, { bleed = BL })
    local again = P.regions(scene, "ink", VIEW, { bleed = BL })
    if #regs > P.MAX_REGIONS then bad = bad + 1 end
    for i, g in ipairs(regs) do
      count = count + 1
      kinds[g.kind] = (kinds[g.kind] or 0) + 1
      if g.id ~= "r" .. i then bad = bad + 1 end
      local good, who = clear(scene, g.box, GAP)
      if not good then
        bad = bad + 1
        if bad < 4 then print("  trial " .. trial .. " " .. g.id .. " " .. g.kind .. "/" .. g.side .. " overlaps " .. tostring(who)) end
      end
      -- D20: an in-view region's top left is on the screen, with enough of it there.
      if g.inview and not (g.box.x >= VIEW.x and g.box.y >= VIEW.y
        and g.box.x + P.START_VISIBLE.w + BL.l + BL.r <= VIEW.x + VIEW.w
        and g.box.y + P.REGION_MIN.lines * P.LINE_H + BL.t + BL.b <= VIEW.y + VIEW.h) then
        outside = outside + 1
      end
      if g.beyond ~= not G.inside(g.box, VIEW) then bad = bad + 1 end
      local min_w = g.kind == "margin" and P.MARGIN_MIN_W or P.REGION_MIN.w
      if g.width_px < min_w or g.lines < P.REGION_MIN.lines or g.width_px > P.REGION_MAX_W then bad = bad + 1 end
      local h = again[i]
      if not h or h.box.x ~= g.box.x or h.box.y ~= g.box.y or h.box.w ~= g.box.w or h.box.h ~= g.box.h then det = det + 1 end
      if i > 1 and regs[i - 1].inview == g.inview and regs[i - 1].box.w * regs[i - 1].box.h < g.box.w * g.box.h then bad = bad + 1 end
    end
  end
  ok("regions overlap no paint box, ids r1.., sizes in limits, sorted (" .. count .. " regions)", bad == 0, bad)
  ok("regions marked in view start on the screen (top left, START_VISIBLE of it)", outside == 0, outside)
  ok("regions are deterministic", det == 0, det)
  ok("all region kinds occur (side, margin, near)", kinds.side and kinds.margin and kinds.near,
    tostring(kinds.side) .. "/" .. tostring(kinds.margin) .. "/" .. tostring(kinds.near))
end

local function side_region(regs, side)
  for _, g in ipairs(regs) do if g.kind == "side" and g.side == side then return g end end
end

do -- D20: the size comes from the free space between cards, not from the screen
  local VW = { x = 0, y = 0, w = 1264, h = 1504 }
  -- Writing near the right edge of the screen: the region right of it keeps
  -- the full width (FIT_MAX) and reaches past the screen's edge.
  local scene = Sc.new()
  Sc.add(scene, { id = "ink", x = 300, y = 200, w = 600, h = 300, bleed = BL })
  local regs = P.regions(scene, "ink", VW, { bleed = BL, max_w = Sc.FIT_MAX })
  local right = side_region(regs, "right")
  ok("near the right edge: a right region in view", right and right.inview, right and right.box.x)
  ok("near the right edge: full width (FIT_MAX), not cut at the screen", right and right.width_px == Sc.FIT_MAX,
    right and right.width_px)
  ok("near the right edge: it reaches past the screen (beyond)", right and right.beyond == true
    and right.box.x + right.box.w > VW.x + VW.w)
  ok("near the right edge: its top left is on the screen", right and right.box.x < VW.x + VW.w and right.box.y >= VW.y)
  ok("near the right edge: choose takes it (beside the writing first)", P.choose(regs) == right)
  -- Writing near the bottom: the room below is not capped by the screen.
  local s2 = Sc.new()
  Sc.add(s2, { id = "ink", x = 100, y = 1100, w = 500, h = 150, bleed = BL })
  local below = side_region(P.regions(s2, "ink", VW, { bleed = BL }), "below")
  ok("near the bottom: a below region in view", below and below.inview)
  ok("near the bottom: its height goes past the screen (one screen of room)", below
    and below.box.y + below.box.h > VW.y + VW.h and below.box.h == VW.h, below and below.box.h)
  -- FIT_MIN only for real lack of space: a card 420 px right of the writing.
  local s3 = Sc.new()
  Sc.add(s3, { id = "ink", x = 100, y = 200, w = 400, h = 300, bleed = BL })
  local ink = Sc.get(s3, "ink")
  local wall_x = ink.pb.x + ink.pb.w + GAP + 420 + BL.l + BL.r + GAP + BL.l
  Sc.add(s3, { id = "wall", x = wall_x, y = 0, w = 400, h = 1200, bleed = BL })
  local r3 = side_region(P.regions(s3, "ink", VW, { bleed = BL, max_w = Sc.FIT_MAX }), "right")
  ok("a card beside it: the region is as wide as the space between the cards", r3 and r3.inview
    and r3.width_px == 420, r3 and r3.width_px)
  -- The same writing with nothing beside it but the screen's edge: still FIT_MAX.
  local s4 = Sc.new()
  Sc.add(s4, { id = "ink", x = 100, y = 200, w = 400, h = 300, bleed = BL })
  local narrow_view = { x = 0, y = 0, w = 1000, h = 1504 }
  local r4 = side_region(P.regions(s4, "ink", narrow_view, { bleed = BL, max_w = Sc.FIT_MAX }), "right")
  ok("only the screen's edge beside it: no shrinking (FIT_MAX)", r4 and r4.inview and r4.width_px == Sc.FIT_MAX,
    r4 and r4.width_px)
  -- The start must be on the screen: too little of the right side on screen.
  local s5 = Sc.new()
  Sc.add(s5, { id = "ink", x = 100, y = 200, w = 1000, h = 300, bleed = BL })
  local r5 = side_region(P.regions(s5, "ink", VW, { bleed = BL }), "right")
  ok("a side starting off the screen (less than START_VISIBLE on it) is not in view", r5 and not r5.inview)
  -- Writing whose top is above the screen: the right region starts at the screen's top.
  local s6 = Sc.new()
  Sc.add(s6, { id = "ink", x = 100, y = -400, w = 400, h = 900, bleed = BL })
  local r6 = side_region(P.regions(s6, "ink", VW, { bleed = BL }), "right")
  ok("writing above the screen's top: the right region starts at the top of the screen", r6 and r6.inview
    and r6.box.y == VW.y, r6 and r6.box.y)
  -- Left of the writing: its top left must be on the screen, so it ends at the screen's edge.
  local s7 = Sc.new()
  Sc.add(s7, { id = "ink", x = 700, y = 200, w = 400, h = 300, bleed = BL })
  local r7 = side_region(P.regions(s7, "ink", VW, { bleed = BL }), "left")
  ok("left of the writing: its top left on the screen", r7 and r7.inview and r7.box.x >= VW.x, r7 and r7.box.x)
end

do -- a place chosen earlier (the spinner's) is kept, narrowed, or moved (P.keep)
  local scene = Sc.new()
  Sc.add(scene, { id = "ink", x = 100, y = 100, w = 400, h = 300, bleed = BL })
  local card = { w = 800, h = 140, bleed = BL }
  local kx, ky = 600, 100
  local x, y, w, how = P.keep(scene, kx, ky, card)
  ok("keep: a free place stays as it was, at full width", how == "kept" and x == kx and y == ky and w == 800, how)
  -- A card came 500 px right of the place: same corner, narrower.
  Sc.add(scene, { id = "late", x = kx + 500 + GAP + BL.r + BL.l, y = 0, w = 300, h = 600, bleed = BL })
  x, y, w, how = P.keep(scene, kx, ky, card)
  ok("keep: a card near it: same corner, as wide as the free space", how == "narrowed" and x == kx and y == ky
    and w == 500, how .. " " .. tostring(w))
  ok("keep: the narrowed card clears every card", clear(scene, paint_of(x, y, w, 140), GAP))
  -- A card onto the place itself: the nearest free place, full width.
  Sc.add(scene, { id = "on", x = kx, y = ky, w = 300, h = 300, bleed = BL })
  x, y, w, how = P.keep(scene, kx, ky, card)
  ok("keep: a card on it: a free place nearby at full width", (how == "free" or how == "walled") and w == 800
    and clear(scene, paint_of(x, y, 800, 140), GAP), how)
end

do -- a stale region resolves to a free spot nearest its centre
  local scene = Sc.new()
  Sc.add(scene, { id = "ink", x = 100, y = 100, w = 500, h = 300, bleed = BL })
  local regs = P.regions(scene, "ink", VIEW, { bleed = BL })
  local below
  for _, g in ipairs(regs) do if g.side == "below" and g.kind == "side" then below = g end end
  ok("a below region exists on an empty canvas", below ~= nil)
  local x, y, how = P.resolve(scene, below, { w = 400, h = 200, bleed = BL })
  local pb = paint_of(x, y, 400, 200)
  ok("fresh region: the card goes to its top left", how == "region" and pb.x == below.box.x and pb.y == below.box.y)
  Sc.add(scene, { id = "late", x = below.box.x + 20, y = below.box.y + 20, w = 400, h = 200, bleed = BL })
  local x2, y2, how2 = P.resolve(scene, below, { w = 400, h = 200, bleed = BL })
  ok("stale region: a free spot instead", how2 ~= "region" and clear(scene, paint_of(x2, y2, 400, 200), GAP), how2)
  ok("place with a region spec resolves it", select(3, P.place(scene, { region = below }, { w = 400, h = 200, bleed = BL }, VIEW)) ~= nil)
  ok("regions of an unknown card: none", #P.regions(scene, "nope", VIEW) == 0)
end

do -- push-down (D5)
  local r = L.rng(303)
  local bad, above_moved, newover, far = 0, 0, 0, 0
  for _ = 1, 300 do
    local scene = Sc.new()
    Sc.add(scene, { id = "g", x = 0, y = 0, w = 600, h = 300, bleed = BL })
    for i = 1, r.int(0, 30) do
      Sc.add(scene, { id = "c" .. i, x = r.int(-1500, 1500), y = r.int(-800, 4000), w = r.int(320, 700), h = r.int(100, 600), bleed = BL })
    end
    local old_bottom = Sc.get(scene, "g").pb.y + Sc.get(scene, "g").pb.h
    -- Which pairs overlapped before.
    local before = {}
    for _, a in ipairs(scene.cards) do
      for _, b in ipairs(scene.cards) do
        if a ~= b and G.overlaps(a.pb, b.pb, 0) then before[a.id .. "|" .. b.id] = true end
      end
    end
    Sc.resize(scene, "g", 600, r.int(400, 2500))
    local plan = P.push_down(scene, "g", old_bottom)
    local moved = {}
    for _, m in ipairs(plan) do
      moved[m.id] = true
      local c = Sc.get(scene, m.id)
      if c.pb.y < old_bottom then above_moved = above_moved + 1 end
      if not (m.dy > 0) then bad = bad + 1 end
    end
    if #plan > P.PUSH_MAX then bad = bad + 1 end
    P.apply(scene, plan)
    local g = Sc.get(scene, "g")
    for _, a in ipairs(scene.cards) do
      -- No new overlap involving the grown card or a pushed card.
      if a.id == "g" or moved[a.id] then
        for _, b in ipairs(scene.cards) do
          if a ~= b and G.overlaps(a.pb, b.pb, 0) and not before[a.id .. "|" .. b.id] and not (a.id == "g" and b.pb.y < old_bottom) then
            newover = newover + 1
          end
        end
      end
      -- Cards below that share columns with g are at least the gap away.
      if a ~= g and a.pb.y >= old_bottom - 1 and a.pb.x < g.pb.x + g.pb.w and g.pb.x < a.pb.x + a.pb.w
        and a.pb.y < g.pb.y + g.pb.h + GAP and #plan < P.PUSH_MAX then
        far = far + 1
      end
    end
  end
  ok("push-down moves only cards below, by a positive amount", above_moved == 0 and bad == 0, above_moved .. "/" .. bad)
  ok("push-down makes no new overlap", newover == 0, newover)
  ok("cards below in the column end at least the gap below the grown card", far == 0, far)
  ok("push-down of an unknown card: nothing", #P.push_down(Sc.new(), "x", 0) == 0)
end

do -- pull-up (user, 15 Dec): a card that shrank (a fold closed) pulls the cards below it up
  local function scene_of(list)
    local scene = Sc.new()
    for _, c in ipairs(list) do Sc.add(scene, { id = c[1], x = c[2], y = c[3], w = c[4], h = c[5], bleed = BL }) end
    return scene
  end
  local function dy_of(plan, id)
    for _, m in ipairs(plan) do if m.id == id then return m.dy end end
    return nil
  end
  -- g shrinks by 300 px; b sits under it (tight), c under b, d beside g (another column).
  local scene = scene_of({ { "g", 0, 0, 600, 800 }, { "b", 0, 800 + GAP + 24, 600, 200 },
    { "c", 100, 800 + GAP + 24 + 200 + GAP + 24, 300, 100 }, { "d", 1000, 900, 400, 200 } })
  local g = Sc.get(scene, "g")
  local old = g.pb.y + g.pb.h
  Sc.resize(scene, "g", 600, 500)
  local plan = P.pull_up(scene, "g", old)
  ok("pull-up: the card under it comes up by the height lost", dy_of(plan, "b") == -300, tostring(dy_of(plan, "b")))
  ok("pull-up: a card under that one follows it", dy_of(plan, "c") == -300, tostring(dy_of(plan, "c")))
  ok("pull-up: a card in another column stays", dy_of(plan, "d") == nil)
  -- Push it back down: the same cards return to where they were.
  P.apply(scene, plan)
  local b_up = Sc.get(scene, "b").y
  local old2 = g.pb.y + g.pb.h
  Sc.resize(scene, "g", 600, 800)
  P.apply(scene, P.push_down(scene, "g", old2))
  ok("pull-up then push-down: a tight card is back where it was", Sc.get(scene, "b").y == 800 + GAP + 24
    and b_up == 800 + GAP + 24 - 300, tostring(Sc.get(scene, "b").y))

  -- Never into another card: a card that does not move stops the one below it.
  local s2 = scene_of({ { "g", 0, 0, 600, 800 }, { "w", 400, 700, 600, 200 }, { "b", 0, 1000, 600, 200 } })
  local g2 = Sc.get(s2, "g")
  local old3 = g2.pb.y + g2.pb.h
  Sc.resize(s2, "g", 600, 300)
  local p2 = P.pull_up(s2, "g", old3)
  local w = Sc.get(s2, "w")
  local bdy = dy_of(p2, "b")
  P.apply(s2, p2)
  local b = Sc.get(s2, "b")
  ok("pull-up: a card that stays stops the one below it at the gap", bdy ~= nil and bdy < 0
    and math.abs(b.pb.y - (w.pb.y + w.pb.h + GAP)) < 1e-6, tostring(bdy))
  ok("pull-up: the card in the way does not move", dy_of(p2, "w") == nil)

  -- Random scenes: only cards below move, only up, and no new overlap.
  local r = L.rng(7)
  local bad, newover = 0, 0
  for _ = 1, 40 do
    local s = random_scene(r, 30, 3000)
    Sc.add(s, { id = "g", x = r.int(-500, 500), y = r.int(-500, 500), w = 600, h = r.int(800, 2500), bleed = BL })
    local before = {}
    for _, a in ipairs(s.cards) do
      for _, o in ipairs(s.cards) do
        if a ~= o and G.overlaps(a.pb, o.pb, 0) then before[a.id .. "|" .. o.id] = true end
      end
    end
    local gg = Sc.get(s, "g")
    local ob = gg.pb.y + gg.pb.h
    Sc.resize(s, "g", 600, r.int(100, 700))
    local pl = P.pull_up(s, "g", ob)
    local moved = {}
    for _, m in ipairs(pl) do
      moved[m.id] = true
      if not (m.dy < 0) or Sc.get(s, m.id).pb.y < ob then bad = bad + 1 end
    end
    if #pl > P.PUSH_MAX then bad = bad + 1 end
    P.apply(s, pl)
    for _, a in ipairs(s.cards) do
      if moved[a.id] then
        for _, o in ipairs(s.cards) do
          if a ~= o and G.overlaps(a.pb, o.pb, 0) and not before[a.id .. "|" .. o.id] then newover = newover + 1 end
        end
      end
    end
  end
  ok("pull-up moves only cards below, and only up", bad == 0, bad)
  ok("pull-up makes no new overlap", newover == 0, newover)
  ok("pull-up of an unknown card, or one that grew: nothing", #P.pull_up(Sc.new(), "x", 0) == 0
    and #P.pull_up(scene, "g", -1e9) == 0)
end

do -- the region an answer goes to when the model names none (P5)
  local scene = Sc.new()
  Sc.add(scene, { id = "ink", x = 100, y = 100, w = 400, h = 200 })
  local regions = P.regions(scene, "ink", VIEW)
  local r = P.choose(regions)
  ok("choose: beside the writing when there is room in view", r and r.side == "right" and r.inview, r and r.side)
  local narrow = { { id = "r1", side = "below", inview = true, width_px = 900, kind = "side" },
    { id = "r2", side = "right", inview = true, width_px = 200, kind = "side" } }
  ok("choose: a side too narrow for a card is skipped", P.choose(narrow).id == "r1")
  local off = { { id = "r1", side = "right", inview = false, width_px = 900, kind = "side" } }
  ok("choose: out of view only: the first region", P.choose(off).id == "r1")
  ok("choose: none", P.choose({}) == nil and P.choose(nil) == nil and P.choose({ "x" }) == nil)
  ok("choose: a prefer order", P.choose(regions, { "below" }).side == "below")
end

do -- junk never raises
  local scene = Sc.new()
  Sc.add(scene, { id = "a", x = 0, y = 0, w = 400, h = 300 })
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      P.place(scene, j, j, j, j)
      P.place(scene, { anchor = j, side = j }, { w = j, h = j, bleed = j }, { x = j })
      P.place(scene, { x = j, y = j }, { w = 400, h = 200 }, VIEW)
      P.free(scene, j, j, j, j, j)
      P.regions(scene, "a", j, { gap = j, line_h = j, bleed = j, max_h = j })
      P.resolve(scene, { box = j, side = j }, j)
      P.keep(scene, j, j, j, j)
      P.regions(scene, "a", { x = 0, y = 0, w = 1264, h = 1504 }, { max_w = j, max_h = j })
      P.push_down(scene, "a", j, j)
      P.pull_up(scene, "a", j, j)
      P.apply(scene, { { id = "a", dy = j } })
      P.apply(scene, j)
      P.choose(j, j)
      P.choose({ j }, { j })
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk never raises", raised == 0, raised)
end

S.done()
