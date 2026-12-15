--[[
Where new cards go: free places, anchors and sides, free regions for
answers, and the push-down plan when an answer grows.

  local P = require("eink.canvas.place")
  P.free(scene, pw, ph, cx, cy, opts)      -- top left of a free paint box pw x ph
                                           -- nearest to centre (cx, cy)
  P.place(scene, spec, card, view, opts)   -- layout top left x, y for a new card,
                                           -- and how it was found
  P.regions(scene, ink_id, view, opts)     -- up to MAX_REGIONS free regions r1..r6
                                           -- around card ink_id (§14, D20)
  P.resolve(scene, region, card, opts)     -- layout top left for a card going into
                                           -- a region from an earlier ask
  P.keep(scene, x, y, card, opts)          -- a place chosen earlier (the spinner's),
                                           -- checked again against the cards now
  P.choose(regions, prefer)                -- the region an answer goes to when the
                                           -- model names none (phase P5)
  P.push_down(scene, id, old_bottom, opts) -- { { id =, dy = }, ... }: the moves that
                                           -- keep cards below a grown card clear
  P.pull_up(scene, id, old_bottom, opts)   -- the same, dy < 0: the cards below a card
                                           -- that shrank follow it up (a fold closed)
  P.apply(scene, plan)                     -- carry out a push-down or pull-up plan:
                                           -- n moved, their ids, the area they covered
  P.unstack(scene, ids, opts)              -- dx, dy that move cards just put down
                                           -- off the cards they overlap
  P.put_down(scene, ids, dx, dy, opts)     -- a group move (a drop, an agent's
                                           -- move_card): shift by dx, dy, unstack,
                                           -- raise; returns the nudge and how

All boxes are paint boxes (plan §17), in canvas units. `card` is the new
card's size: { w =, h =, bleed = { l, t, r, b } } (layout size and bleed); its
paint box is placed, and the layout top left returned.

`spec` (plan §6.2, §14):
  nil                       the view's centre, inside the view when there is room
  { anchor = id, side = s } on side s ("below", "right", "left", "above") of
                            card id, CARD_GAP away; "below" when s is unknown
  { x =, y = }              that layout top left, moved to the nearest free
                            place when it overlaps
  { region = r }            a region table from P.regions (see P.resolve)

The free-place search is adapted from Ink Away ink/board/model.lua
Model:freePlace (MIT, see NOTICE.md): it tries the target, the view's
corners, and the places touching the sides of the cards nearest the target,
and keeps the free one nearest the target; walled in, it goes right of
everything. The result is deterministic: the same scene and input give the
same place.

Pure Lua: no globals, no host calls; nothing raises on bad input.
]]

local G = require("eink.canvas.geom")
local I = require("eink.canvas.index")
local S = require("eink.canvas.scene")
local bleed = require("eink.bleed")
local T = require("eink.tokens")

local P = {}

local floor, ceil, max, min, huge = math.floor, math.ceil, math.max, math.min, math.huge

P.CARD_GAP = bleed.CARD_GAP
P.NEAR_INSIDE = 40      -- nearest cards whose sides are tried, inside the view
P.NEAR_OUTSIDE = 160    -- the same, anywhere
P.SLIDE_MAX = 60        -- cards in the view whose edges the fallback scan uses
P.LINE_H = floor(T.type.prose.size * 1.3 + 0.5) -- px: one line of answer prose
P.REGION_MIN = { w = 360, lines = 2 }  -- the smallest region offered
P.REGION_MAX_W = 1168                  -- px: the widest region (a full-width card)
P.MARGIN_MIN_W = 280                   -- px: the narrowest margin region
-- D20: a region is "in view" when its top left is on the screen with at
-- least this much of it on the screen too (layout px and lines of prose):
-- enough to see the answer begin. Its size is not cut at the screen edge.
P.START_VISIBLE = { w = 240, lines = 2 }
P.MAX_REGIONS = 6
P.NEAR_CARDS = 2                       -- related cards whose free side is offered
P.PUSH_MAX = 50                        -- cards one push-down may move
P.SIDES = { "below", "right", "left", "above" }

local function num(v) return G.num(v) end

local function card_size(card)
  card = type(card) == "table" and card or {}
  local bl = card.bleed
  if type(bl) ~= "table" then bl = bleed.card(600, 400) end
  local b = { l = num(bl.l) or 0, t = num(bl.t) or 0, r = num(bl.r) or 0, b = num(bl.b) or 0 }
  local w = max(0, num(card.w) or S.FIT_MIN)
  local h = max(0, num(card.h) or P.LINE_H * 2)
  return w, h, b
end

-- Whether a paint box at (x, y) of pw x ph is `gap` clear of every card
-- (except those in `skip`) and of the boxes in `also`.
local function clear_at(scene, x, y, pw, ph, gap, skip, also, buf)
  local q = { x = x - gap, y = y - gap, w = pw + 2 * gap, h = ph + 2 * gap }
  local ids = I.query(scene.index, q, buf)
  for _, id in ipairs(ids) do
    if not (skip and skip[id]) then
      local r = I.get(scene.index, id)
      if r.w > 0 and r.h > 0 then return false end
    end
  end
  if also then
    for _, b in ipairs(also) do
      if G.overlaps({ x = x, y = y, w = pw, h = ph }, b, gap) then return false end
    end
  end
  return true
end
P.clear_at = clear_at

--- The top left of the free paint box pw x ph nearest to centre (cx, cy),
--- `opts.gap` (CARD_GAP) from every card, inside `opts.view` when there is
--- room in it (unless opts.inside == false). opts.skip: ids to ignore;
--- opts.also: more boxes to keep clear of. Returns x, y and "free" or
--- "walled".
function P.free(scene, pw, ph, cx, cy, opts)
  opts = type(opts) == "table" and opts or {}
  pw, ph = max(0, num(pw) or 0), max(0, num(ph) or 0)
  cx, cy = num(cx) or 0, num(cy) or 0
  local gap = num(opts.gap) or P.CARD_GAP
  local view = G.check(opts.view)
  local skip, also = opts.skip, opts.also
  local buf = {}

  -- The boxes worth trying beside, nearest to the target first.
  local near = {}
  for _, card in ipairs(scene.cards) do
    if not (skip and skip[card.id]) then
      local b = card.pb
      local dx = max(0, max(b.x - cx, cx - b.x - b.w))
      local dy = max(0, max(b.y - cy, cy - b.y - b.h))
      near[#near + 1] = { b = b, d = dx * dx + dy * dy, z = #near + 1 }
    end
  end
  if type(also) == "table" then
    for _, b in ipairs(also) do
      local dx = max(0, max(b.x - cx, cx - b.x - b.w))
      local dy = max(0, max(b.y - cy, cy - b.y - b.h))
      near[#near + 1] = { b = b, d = dx * dx + dy * dy, z = #near + 1 }
    end
  end
  table.sort(near, function(p, q)
    if p.d ~= q.d then return p.d < q.d end
    return p.z < q.z
  end)

  local function look(inside)
    local bx, by, bd = nil, nil, huge
    local function try(x, y)
      x, y = floor(x + 0.5), floor(y + 0.5)
      if inside and (x < view.x or y < view.y or x + pw > view.x + view.w or y + ph > view.y + view.h) then return end
      local dx, dy = x + pw / 2 - cx, y + ph / 2 - cy
      local d = dx * dx + dy * dy
      if d < bd and clear_at(scene, x, y, pw, ph, gap, skip, also, buf) then bx, by, bd = x, y, d end
    end
    try(cx - pw / 2, cy - ph / 2)
    if inside then
      local vx1, vy1 = view.x + view.w, view.y + view.h
      try(view.x, view.y); try(vx1 - pw, view.y); try(view.x, vy1 - ph); try(vx1 - pw, vy1 - ph)
    end
    for i = 1, min(#near, inside and P.NEAR_INSIDE or P.NEAR_OUTSIDE) do
      local b = near[i].b
      local xs = { b.x, b.x + b.w - pw, cx - pw / 2 }
      local ys = { b.y, b.y + b.h - ph, cy - ph / 2 }
      for k = 1, 3 do
        try(xs[k], b.y + b.h + gap); try(xs[k], b.y - gap - ph)
        try(b.x + b.w + gap, ys[k]); try(b.x - gap - pw, ys[k])
      end
      if bx and near[i].d > bd * 4 then break end
    end
    if inside and not bx then
      -- Not found by the side search: try every corner a free box can be
      -- slid into (up and left until a card or the view edge stops it, or
      -- down and right). That set holds a free place whenever the view has
      -- one, so "inside the view when there is room" holds.
      local vx1, vy1 = view.x + view.w, view.y + view.h
      local xs, ys = { view.x, vx1 - pw }, { view.y, vy1 - ph }
      local cards = I.query(scene.index, view)
      table.sort(cards, function(a, b) return tostring(a) < tostring(b) end)
      for k = 1, min(#cards, P.SLIDE_MAX) do
        local b = I.get(scene.index, cards[k])
        xs[#xs + 1] = b.x + b.w + gap
        xs[#xs + 1] = b.x - gap - pw
        ys[#ys + 1] = b.y + b.h + gap
        ys[#ys + 1] = b.y - gap - ph
      end
      if also then
        for _, b in ipairs(also) do
          xs[#xs + 1] = b.x + b.w + gap
          xs[#xs + 1] = b.x - gap - pw
          ys[#ys + 1] = b.y + b.h + gap
          ys[#ys + 1] = b.y - gap - ph
        end
      end
      for _, x in ipairs(xs) do
        for _, y in ipairs(ys) do try(x, y) end
      end
    end
    return bx, by
  end

  local x, y
  if view and opts.inside ~= false then x, y = look(true) end
  if not x then x, y = look(false) end
  if x then return x, y, "free" end
  -- Walled in: right of everything.
  local b = S.bounds(scene)
  if type(also) == "table" then
    for _, a in ipairs(also) do b = G.union(b, a) end
  end
  if not b then return floor(cx - pw / 2 + 0.5), floor(cy - ph / 2 + 0.5), "free" end
  return floor(b.x + b.w + gap + 0.5), floor(b.y + 0.5), "walled"
end

-- The target centre on side `side` of paint box ab, for a paint box pw x ph.
local function side_target(ab, side, pw, ph, gap)
  if side == "right" then return ab.x + ab.w + gap + pw / 2, ab.y + ph / 2 end
  if side == "left" then return ab.x - gap - pw / 2, ab.y + ph / 2 end
  if side == "above" then return ab.x + pw / 2, ab.y - gap - ph / 2 end
  return ab.x + pw / 2, ab.y + ab.h + gap + ph / 2
end

--- The layout top left for a new card (see the header). Returns x, y and
--- how: "free", "as_is", "anchor", "region" or "walled".
function P.place(scene, spec, card, view, opts)
  opts = type(opts) == "table" and opts or {}
  local w, h, bl = card_size(card)
  local pw, ph = w + bl.l + bl.r, h + bl.t + bl.b
  local gap = num(opts.gap) or P.CARD_GAP
  view = G.check(view)
  local fo = { gap = gap, view = view, skip = opts.skip, also = opts.also }
  local function out(px, py, how)
    return px + bl.l, py + bl.t, how
  end
  if type(spec) == "table" and type(spec.region) == "table" then
    return P.resolve(scene, spec.region, card, opts)
  end
  if type(spec) == "table" and spec.anchor ~= nil then
    local a = S.get(scene, spec.anchor) or S.get(scene, tostring(spec.anchor))
    if a then
      local side = spec.side
      local okside = false
      for _, s in ipairs(P.SIDES) do if s == side then okside = true end end
      if not okside then side = "below" end
      local cx, cy = side_target(a.pb, side, pw, ph, gap)
      fo.inside = false
      local x, y, how = P.free(scene, pw, ph, cx, cy, fo)
      if how == "free" and x == floor(cx - pw / 2 + 0.5) and y == floor(cy - ph / 2 + 0.5) then how = "anchor" end
      return out(x, y, how)
    end
  end
  if type(spec) == "table" and num(spec.x) and num(spec.y) then
    local px, py = floor(num(spec.x) - bl.l + 0.5), floor(num(spec.y) - bl.t + 0.5)
    if clear_at(scene, px, py, pw, ph, gap, opts.skip, opts.also, {}) then return out(px, py, "as_is") end
    fo.inside = false
    return out(P.free(scene, pw, ph, px + pw / 2, py + ph / 2, fo))
  end
  -- No place given: the view's centre.
  local cx, cy = 0, 0
  if view then cx, cy = view.x + view.w / 2, view.y + view.h / 2 end
  return out(P.free(scene, pw, ph, cx, cy, fo))
end

-- The largest free rect grown from a fixed corner: width first (from
-- min_w to max_w), then height (from min_h to max_h). `dir_x`: 1 grows
-- right from x0, -1 grows left from x0; `dir_y` the same downward / upward.
-- `bounds` (optional) caps the growth. Returns a rect or nil.
local function grow(scene, x0, y0, dir_x, dir_y, min_w, max_w, min_h, max_h, gap, skip, bounds)
  local buf = {}
  local function rect(w, h)
    local x = dir_x > 0 and x0 or x0 - w
    local y = dir_y > 0 and y0 or y0 - h
    return x, y, w, h
  end
  if bounds then
    local room_w = dir_x > 0 and (bounds.x + bounds.w - x0) or (x0 - bounds.x)
    local room_h = dir_y > 0 and (bounds.y + bounds.h - y0) or (y0 - bounds.y)
    max_w, max_h = min(max_w, floor(room_w)), min(max_h, floor(room_h))
    local x, y, w, h = rect(min_w, min_h)
    if not G.inside({ x = x, y = y, w = w, h = h }, bounds) then return nil end
  end
  if max_w < min_w or max_h < min_h then return nil end
  local function free(w, h)
    local x, y = rect(w, h)
    return clear_at(scene, x, y, w, h, gap, skip, nil, buf)
  end
  if not free(min_w, min_h) then return nil end
  local lo, hi = min_w, max_w          -- the widest free width
  while lo < hi do
    local mid = floor((lo + hi + 1) / 2)
    if free(mid, min_h) then lo = mid else hi = mid - 1 end
  end
  local w = lo
  lo, hi = min_h, max_h                -- then the tallest free height
  while lo < hi do
    local mid = floor((lo + hi + 1) / 2)
    if free(w, mid) then lo = mid else hi = mid - 1 end
  end
  local x, y = rect(w, lo)
  return { x = x, y = y, w = w, h = lo }
end

-- A region on `side` of paint box ab (D20). When the view is given and the
-- region's top left can be on the screen (with vis_w x min_h of it there),
-- it grows from there: right and down as far as the other cards allow
-- (max_w, max_h), past the screen's edge; left and up only to the screen's
-- edge, so that its top left stays on the screen. A side of ab that starts
-- above or left of the screen starts at the screen's edge instead (still
-- beside ab). Else it grows from ab's side wherever that is, and is not in
-- view. Returns the rect and whether it is in view.
local function probe(scene, ab, side, view, gap, skip, min_w, max_w, min_h, max_h, vis_w)
  local x0, y0, dx, dy
  if side == "below" then x0, y0, dx, dy = ab.x, ab.y + ab.h + gap, 1, 1
  elseif side == "right" then x0, y0, dx, dy = ab.x + ab.w + gap, ab.y, 1, 1
  elseif side == "left" then x0, y0, dx, dy = ab.x - gap, ab.y, -1, 1
  else x0, y0, dx, dy = ab.x, ab.y - gap, 1, -1 end
  x0, y0 = floor(x0 + 0.5), floor(y0 + 0.5)
  if view then
    local vx1, vy1 = view.x + view.w, view.y + view.h
    local sx0, sy0 = x0, y0
    if (side == "below" or side == "above") and sx0 < view.x and ab.x + ab.w > view.x then sx0 = ceil(view.x) end
    if (side == "right" or side == "left") and sy0 < view.y and ab.y + ab.h > view.y then sy0 = ceil(view.y) end
    -- The top left of the smallest region, and what must be on the screen.
    local sx = dx > 0 and sx0 or sx0 - min_w
    local sy = dy > 0 and sy0 or sy0 - min_h
    if sx >= view.x and sy >= view.y and sx + vis_w <= vx1 and sy + min_h <= vy1 then
      local mw, mh = max_w, max_h
      if dx < 0 then mw = min(mw, floor(sx0 - view.x)) end
      if dy < 0 then mh = min(mh, floor(sy0 - view.y)) end
      local r = grow(scene, sx0, sy0, dx, dy, min_w, mw, min_h, mh, gap, skip, nil)
      if r then return r, true end
    end
  end
  return grow(scene, x0, y0, dx, dy, min_w, max_w, min_h, max_h, gap, skip, nil), false
end

--- Up to MAX_REGIONS free regions for an answer to card `ink_id` (plan §14,
--- D20): one per side of its paint box, a narrower margin strip beside it
--- when cards leave no full side region there, and the free side of the
--- NEAR_CARDS nearest other cards. Each region:
---   { id = "r1", kind = "side"|"margin"|"near", side =, box = paint box,
---     width_px = layout width a card there may have, lines =, near = id,
---     inview = its top left is on the screen (see probe),
---     beyond = it reaches past the screen's edge }
--- in view first, then by area, largest first. The size is measured
--- against the other cards, not the screen (D20). opts: gap, line_h, bleed
--- (of the answer card), max_w (layout px, default REGION_MAX_W), max_h
--- (paint px, default the view's height: one screen of room, measured from
--- the region's start), skip (ids to ignore).
function P.regions(scene, ink_id, view, opts)
  opts = type(opts) == "table" and opts or {}
  local ink = S.get(scene, ink_id)
  if not ink then return {} end
  view = G.check(view)
  local gap = num(opts.gap) or P.CARD_GAP
  local line_h = max(1, num(opts.line_h) or P.LINE_H)
  local bl = type(opts.bleed) == "table" and opts.bleed or bleed.card(600, 400)
  local bw = (num(bl.l) or 0) + (num(bl.r) or 0)
  local bh = (num(bl.t) or 0) + (num(bl.b) or 0)
  local min_w = P.REGION_MIN.w + bw
  local min_h = P.REGION_MIN.lines * line_h + bh
  local max_w = max(P.REGION_MIN.w, num(opts.max_w) or P.REGION_MAX_W) + bw
  local max_h = max(min_h, floor(num(opts.max_h) or (view and view.h) or 1680))
  local vis_w = P.START_VISIBLE.w + bw
  local skip = opts.skip
  local found = {}
  local function add(kind, side, r, inview, near)
    if not r then return end
    for _, f in ipairs(found) do
      local b = f.box
      if b.x == r.x and b.y == r.y and b.w == r.w and b.h == r.h then return end
    end
    found[#found + 1] = {
      kind = kind, side = side, box = r, near = near, inview = inview,
      beyond = view ~= nil and not G.inside(r, view),
      width_px = r.w - bw, lines = floor((r.h - bh) / line_h), order = #found + 1,
    }
  end
  local ab = ink.pb
  for _, side in ipairs(P.SIDES) do
    local r, inview = probe(scene, ab, side, view, gap, skip, min_w, max_w, min_h, max_h, vis_w)
    add("side", side, r, inview)
  end
  -- The margin: a narrower strip beside the writing, when cards leave no
  -- full side region in view there (its width, too, is measured against the
  -- cards only).
  if view then
    for _, side in ipairs({ "right", "left" }) do
      local has = false
      for _, f in ipairs(found) do if f.side == side and f.kind == "side" and f.inview then has = true end end
      if not has then
        local mw = P.MARGIN_MIN_W + bw
        local r, inview = probe(scene, ab, side, view, gap, skip, mw, max_w, min_h, max_h, min(vis_w, mw))
        if r and inview then add("margin", side, r, true) end
      end
    end
  end
  -- Near related cards: the free side of the nearest other cards.
  local others = {}
  for _, c in ipairs(scene.cards) do
    if c.id ~= ink.id and c.from ~= ink.id and not (skip and skip[c.id]) then
      others[#others + 1] = { c = c, d = G.distance(c.pb, ab), z = #others + 1 }
    end
  end
  table.sort(others, function(p, q)
    if p.d ~= q.d then return p.d < q.d end
    return p.z < q.z
  end)
  for i = 1, min(P.NEAR_CARDS, #others) do
    local c = others[i].c
    for _, side in ipairs(P.SIDES) do
      local r, inview = probe(scene, c.pb, side, view, gap, skip, min_w, max_w, min_h, max_h, vis_w)
      if r then
        add("near", side, r, inview, c.id)
        break
      end
    end
  end
  table.sort(found, function(p, q)
    if p.inview ~= q.inview then return p.inview end
    local pa, qa = p.box.w * p.box.h, q.box.w * q.box.h
    if pa ~= qa then return pa > qa end
    return p.order < q.order
  end)
  local out = {}
  for i = 1, min(P.MAX_REGIONS, #found) do
    local f = found[i]
    out[i] = {
      id = "r" .. i, kind = f.kind, side = f.side, near = f.near, inview = f.inview, beyond = f.beyond,
      box = f.box, width_px = f.width_px, lines = f.lines,
    }
  end
  return out
end

--- The layout top left for a card going into `region` (a table from
--- P.regions, perhaps from an earlier ask). The card's width is the region's
--- width_px unless card.w is smaller. If the canvas changed so that the box
--- now overlaps a card, the nearest free place to the region's centre.
--- Returns x, y and "region", "free" or "walled".
function P.resolve(scene, region, card, opts)
  opts = type(opts) == "table" and opts or {}
  local w, h, bl = card_size(card)
  local box = type(region) == "table" and G.check(region.box) or nil
  local gap = num(opts.gap) or P.CARD_GAP
  local pw, ph = w + bl.l + bl.r, h + bl.t + bl.b
  if not box then
    local x, y, how = P.free(scene, pw, ph, 0, 0, { gap = gap, skip = opts.skip })
    return x + bl.l, y + bl.t, how
  end
  pw = min(pw, box.w)
  local px, py = box.x, box.y
  if region.side == "left" then px = box.x + box.w - pw end
  if region.side == "above" then py = box.y + box.h - ph end
  if clear_at(scene, px, py, pw, ph, gap, opts.skip, nil, {}) then return px + bl.l, py + bl.t, "region" end
  local x, y, how = P.free(scene, pw, ph, box.x + box.w / 2, box.y + box.h / 2,
    { gap = gap, skip = opts.skip, inside = false })
  return x + bl.l, y + bl.t, how
end

--- A card's place chosen earlier (the place its spinner showed while the ask
--- waited), checked again against the cards now: layout top left x, y of a
--- card { w =, h =, bleed = } (w: the widest it may be). Returns x, y, the
--- layout width it may have there, and how:
---   "kept"      the place is still free at width w;
---   "narrowed"  a card came near: still this place, at the widest free
---               width down to opts.min_w (default FIT_MIN);
---   "free"      a card came onto it: the free place nearest to it (P.free,
---               anywhere: the user may have panned since), width w;
---   "walled"    as "free", walled in.
--- opts: gap, skip, min_w (layout px).
function P.keep(scene, x, y, card, opts)
  opts = type(opts) == "table" and opts or {}
  local w, h, bl = card_size(card)
  local gap = num(opts.gap) or P.CARD_GAP
  x, y = num(x) or 0, num(y) or 0
  local px, py = floor(x - bl.l + 0.5), floor(y - bl.t + 0.5)
  local pw, ph = w + bl.l + bl.r, h + bl.t + bl.b
  if clear_at(scene, px, py, pw, ph, gap, opts.skip, nil, {}) then return px + bl.l, py + bl.t, w, "kept" end
  local min_w = min(w, max(0, num(opts.min_w) or S.FIT_MIN))
  local r = grow(scene, px, py, 1, 1, min_w + bl.l + bl.r, pw, ph, ph, gap, opts.skip, nil)
  if r then return px + bl.l, py + bl.t, r.w - bl.l - bl.r, "narrowed" end
  local fx, fy, how = P.free(scene, pw, ph, px + pw / 2, py + ph / 2, { gap = gap, skip = opts.skip, inside = false })
  return fx + bl.l, fy + bl.t, w, how
end

--- The push-down plan (D5) after card `id` grew: cards entirely below its old
--- paint-box bottom `old_bottom` that it (or a card it pushes) now overlaps,
--- or comes nearer than `gap` to, move down just enough, nearest first,
--- PUSH_MAX at most. Cards that do not share columns with a moving card stay.
--- Returns { { id =, dy = }, ... }; nothing is moved (see P.apply).
function P.push_down(scene, id, old_bottom, opts)
  opts = type(opts) == "table" and opts or {}
  local grown = S.get(scene, id)
  old_bottom = num(old_bottom)
  if not grown or not old_bottom then return {} end
  local gap = num(opts.gap) or P.CARD_GAP
  local movers = { G.copy(grown.pb) }
  local cands = {}
  for z, c in ipairs(scene.cards) do
    if c.id ~= id and c.pb.y >= old_bottom then cands[#cands + 1] = { c = c, z = z } end
  end
  table.sort(cands, function(p, q)
    if p.c.pb.y ~= q.c.pb.y then return p.c.pb.y < q.c.pb.y end
    return p.z < q.z
  end)
  local plan = {}
  for _, e in ipairs(cands) do
    if #plan >= P.PUSH_MAX then break end
    local b = e.c.pb
    local need = -huge
    for _, m in ipairs(movers) do
      if m.x < b.x + b.w and b.x < m.x + m.w then need = max(need, m.y + m.h + gap) end
    end
    if b.y < need then
      local dy = need - b.y
      plan[#plan + 1] = { id = e.c.id, dy = dy }
      movers[#movers + 1] = { x = b.x, y = b.y + dy, w = b.w, h = b.h }
    end
  end
  return plan
end

--- The pull-up plan after card `id` shrank (a fold closed, user 15 Dec), the
--- mirror of push_down: cards entirely below its old paint-box bottom
--- `old_bottom` that share columns with it, or with a card that moves up,
--- move up by the height it lost, nearest first, PUSH_MAX at most; but
--- never nearer than `gap` to a card above them, in their columns, that
--- stays (or to the new place of one that moves), so a card never moves
--- into another. Returns { { id =, dy = }, ... } with dy < 0; nothing is
--- moved (see P.apply).
function P.pull_up(scene, id, old_bottom, opts)
  opts = type(opts) == "table" and opts or {}
  local shrunk = S.get(scene, id)
  old_bottom = num(old_bottom)
  if not shrunk or not old_bottom then return {} end
  local lost = old_bottom - (shrunk.pb.y + shrunk.pb.h)
  if not (lost > 0) then return {} end
  local gap = num(opts.gap) or P.CARD_GAP
  local function shares(a, b) return a.x < b.x + b.w and b.x < a.x + a.w end
  local movers = { { box = G.copy(shrunk.pb), lift = lost } }
  local moved = { [id] = true }
  local cands = {}
  for z, c in ipairs(scene.cards) do
    if c.id ~= id and c.pb.y >= old_bottom then cands[#cands + 1] = { c = c, z = z } end
  end
  table.sort(cands, function(p, q)
    if p.c.pb.y ~= q.c.pb.y then return p.c.pb.y < q.c.pb.y end
    return p.z < q.z
  end)
  local plan = {}
  for _, e in ipairs(cands) do
    if #plan >= P.PUSH_MAX then break end
    local b = e.c.pb
    local lift = 0
    for _, m in ipairs(movers) do
      if m.lift > lift and shares(m.box, b) then lift = m.lift end
    end
    if lift > 0 then
      -- The highest it may go: the gap under every card above it in its columns.
      local top = b.y - lift
      local sweep = { x = b.x, y = top - gap, w = b.w, h = b.y - top + gap }
      for _, o in ipairs(S.query(scene, sweep)) do
        local ob = o.pb
        if not moved[o.id] and o ~= e.c and ob.y < b.y and shares(ob, b) then top = max(top, ob.y + ob.h + gap) end
      end
      for _, m in ipairs(movers) do
        if m.box.y < b.y and shares(m.box, b) then top = max(top, m.box.y + m.box.h + gap) end
      end
      local dy = top - b.y
      if dy < 0 then
        plan[#plan + 1] = { id = e.c.id, dy = dy }
        moved[e.c.id] = true
        movers[#movers + 1] = { box = { x = b.x, y = b.y + dy, w = b.w, h = b.h }, lift = -dy }
      end
    end
  end
  return plan
end

--- The region for an answer when the model names none (phase P5; P6 lets
--- the model pick by id): the first region in view on a side in `prefer`
--- order (default PREFER: beside the writing first) that is at least
--- FIT_MIN wide, else the first region (P.regions puts in-view and larger
--- regions first), else nil.
P.PREFER = { "right", "below", "left", "above" }
function P.choose(regions, prefer)
  if type(regions) ~= "table" or #regions == 0 then return nil end
  prefer = type(prefer) == "table" and prefer or P.PREFER
  for _, side in ipairs(prefer) do
    for _, r in ipairs(regions) do
      if type(r) == "table" and r.inview and r.kind ~= "near" and r.side == side
        and (num(r.width_px) or 0) >= S.FIT_MIN then
        return r
      end
    end
  end
  return type(regions[1]) == "table" and regions[1] or nil
end

--- Carries out a push-down or pull-up plan. Returns how many cards moved,
--- their ids, and the area their paint boxes covered before and after (nil
--- when none moved), for one refresh.
function P.apply(scene, plan)
  local n, ids, area = 0, {}, nil
  if type(plan) ~= "table" then return 0, ids, nil end
  for _, m in ipairs(plan) do
    local c = type(m) == "table" and S.get(scene, m.id)
    if c and num(m.dy) then
      local before = G.copy(c.pb)
      if S.move(scene, c.id, c.x, c.y + m.dy) then
        n = n + 1
        ids[n] = c.id
        area = G.union(G.union(area, before), c.pb)
      end
    end
  end
  return n, ids, area
end

--- Cards `ids` were just put down together (a carried card and its answers,
--- D15): when one of them overlaps a card that is not among them, the shift
--- dx, dy (whole units) that moves them as one to the free place nearest
--- their own centre (P.free, `opts.gap`, inside `opts.view` when there is
--- room); else 0, 0. Returns dx, dy and "clear", "free" or "walled".
function P.unstack(scene, ids, opts)
  opts = type(opts) == "table" and opts or {}
  if type(scene) ~= "table" or type(ids) ~= "table" then return 0, 0, "clear" end
  local skip, u = {}, nil
  for _, id in ipairs(ids) do
    local c = S.get(scene, id)
    if c then
      skip[id] = true
      u = G.union(u, c.pb)
    end
  end
  if not u then return 0, 0, "clear" end
  local hit = false
  for _, id in ipairs(ids) do
    local c = S.get(scene, id)
    if c and not hit then
      for _, o in ipairs(S.query(scene, c.pb)) do
        if not skip[o.id] and G.overlaps(c.pb, o.pb, 0) then
          hit = true
          break
        end
      end
    end
  end
  if not hit then return 0, 0, "clear" end
  local x, y, how = P.free(scene, u.w, u.h, u.x + u.w / 2, u.y + u.h / 2,
    { skip = skip, view = opts.view, gap = opts.gap })
  return floor(x - u.x + 0.5), floor(y - u.y + 0.5), how
end

--- Cards `ids` (a card and its answers, D15) are put down as one: moved by
--- dx, dy (whole units), then off any card they cover (P.unstack with
--- opts.view, opts.gap), and raised above every other card in their order.
--- The one group move of the canvas: the user's drop and an agent's
--- move_card. Returns the unstack nudge nx, ny and how ("clear", "free",
--- "walled"); the host saves and forgets the cards' answer regions.
function P.put_down(scene, ids, dx, dy, opts)
  if type(scene) ~= "table" or type(ids) ~= "table" then return 0, 0, "clear" end
  dx, dy = num(dx) or 0, num(dy) or 0
  if dx ~= 0 or dy ~= 0 then S.shift(scene, ids, dx, dy) end
  local nx, ny, how = P.unstack(scene, ids, opts)
  if nx ~= 0 or ny ~= 0 then S.shift(scene, ids, nx, ny) end
  for _, id in ipairs(ids) do S.raise(scene, id) end
  return nx, ny, how
end

return P
