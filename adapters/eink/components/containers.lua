--[[
Components of the e-ink layout that place other components: Stack, Card,
SectionBlock, Accordion, Tabs and Carousel.

Stack and Card honour OpenUI's flex props (direction, gap, align, justify,
wrap; the official library, Stack/index.tsx and Card/index.tsx) through
Clay (adapters/eink/box.lua). Where a prop is missing, the defaults keep the
look the e-ink adapter had: a column of a Stack is `m` apart, a row `s`,
the content of a Card `s`; children stretch across. Children of a row take
their content's width (CSS flex: 0 1 auto), Cards in a row share the room
(flex: 1). Differences from CSS are listed in adapters/eink/PROVENANCE.md.

Each component is { declare, paint, intrinsic }; see adapters/eink/box.lua.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")
local B = require("eink.box")
local bleed = require("eink.bleed")

local str, filled, seed, strokes = D.str, D.filled, D.seed, D.strokes
local text_line, text_ops, ring = D.text_line, D.text_ops, D.ring
local max, floor = math.max, math.floor

local H = {}

local CROSS_ROW = { start = "top", center = "center", ["end"] = "bottom" }
local CROSS_COL = { start = "left", center = "center", ["end"] = "right" }

--- The flex settings of a Stack or Card: { dir, gap, ax, ay, justify, wrap,
--- cw, chh } for Decl:children. `default_gap`: the token used when the
--- node has no gap.
local function flex(c, node, default_gap)
  local props = node.props
  local row = props.direction == "row"
  local gap = default_gap
  local g = B.GAP[str(props.gap) or ""]
  if g == false then gap = 0 elseif g then gap = c.sp[g] end
  local align = str(props.align) or "stretch"
  local justify = str(props.justify)
  local wrap = row and props.wrap == true
  if wrap and justify == "between" then justify = nil end
  local o = { dir = row and "row" or "col", gap = gap, justify = justify, wrap = wrap, row_gap = gap }
  if row then
    o.ay = CROSS_ROW[align]
    o.cw = { "fit" }
    if align == "stretch" or not o.ay then o.chh = { "grow" } end
  else
    o.ax = CROSS_COL[align]
    o.cw = o.ax and { "fit" } or { "grow" }
  end
  return o
end

local function flex_intrinsic(c, node, list, gap_default)
  local row = node.props.direction == "row"
  local o = flex(c, node, gap_default)
  local w, n = 0, 0
  for _, ch in ipairs(list) do
    local cw = c:intrinsic(ch)
    if row then w = w + cw else w = max(w, cw) end
    n = n + 1
  end
  if row then w = w + max(0, n - 1) * o.gap end
  return w
end

H.Stack = {
  declare = function(c, node, key)
    local o = flex(c, node, node.props.direction == "row" and c.sp.s or c.sp.m)
    o.name, o.always = node.id, true
    o.w, o.h = c:w(), c:h()
    if c.row and o.dir == "row" then o.w = { "grow" } end
    return c:list(node, key, "children", o)
  end,
  -- A Stack draws nothing: no item of its own.
  paint = function(p, node, key) p:list(node, key) end,
  intrinsic = function(c, node)
    return flex_intrinsic(c, node, node.children, node.props.direction == "row" and c.sp.s or c.sp.m)
  end,
}

--- The padding of a card: the spacing token, and at least the frame's
--- bleed, so content never touches the frame (plan §17).
local function card_pad(sp)
  local fb = bleed.of("frame", { pen = T.pen.medium })
  return max(sp.s, fb.l, fb.t, fb.r, fb.b)
end

H.Card = {
  declare = function(c, node, key)
    -- Cards share a row's room (CSS flex: 1) and stretch across a column.
    local w = c.row and (c.share and { "fixed", c.share } or { "grow" }) or c:fill_w()
    if not node.parent then
      -- The answer's outer card is the page itself: no frame, no padding.
      local o = flex(c, node, c.sp.m)
      o.name, o.always, o.w, o.h = node.id, true, w, c:h()
      c:list(node, key, "children", o)
      return true
    end
    local pad = card_pad(c.sp)
    c:open(node.id, { dir = "col", pad = pad, w = w, h = c:h() })
    local title = filled(node.props.title)
    if title then
      c:text(node.id .. ":title", title, "label", true)
      c:space(c.sp.xs)
    end
    local o = flex(c, node, c.sp.s)
    o.name, o.always, o.w = node.id .. ":in", true, { "grow" }
    if c:h() then o.h = { "grow" } end
    c:within(c:w(), c:h(), (c.avail or c.env.width) - 2 * pad, function() c:list(node, key, "children", o) end)
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local item = p:add(node, b.x, b.y, b.w, b.h)
    if not node.parent then
      p:list(node, key)
      return
    end
    text_ops(item.ops, p:lines(node.id .. ":title"), "label", true)
    p:list(node, key)
    local s = seed(key, "frame")
    strokes(item.ops, hand.sketch(b.x, b.y, b.w, b.h, T.radius.m, T.style("frame"), s), T.pen.medium, s)
  end,
  intrinsic = function(c, node)
    local inner = flex_intrinsic(c, node, node.children, c.sp.s)
    if not node.parent then return inner end
    return 2 * card_pad(c.sp) + max(inner, c:text_width(filled(node.props.title), "label", true))
  end,
}

--- What the host keeps for the component drawn under `key`
--- (env.selected[key], from its "page" taps): a whole number from `lo` to
--- `n`, else `default` (a value from the host's store is not trusted).
local function kept(env, key, lo, n, default)
  local v = env.selected and env.selected[key]
  if type(v) ~= "number" or v ~= floor(v) or v < lo or v > n then return default end
  return v
end

--- The page the host keeps for a Tabs or Carousel (1 by default).
local function selected(env, key, n) return kept(env, key, 1, n, 1) end

--- Whether item i (of n) of the folding component under `key` is open
--- (user, 15 Dec; the reference renderers): an Accordion opens one item at
--- a time, the first by default (env.selected[key]: the open item, 0 for
--- none); a foldable SectionBlock opens each section on its own, the first
--- by default (env.selected[key .. "." .. i]: 1 open, 0 closed). Also the
--- key and page of the item's "page" tap; none when it never folds (a
--- SectionBlock with isFoldable false).
local function fold_of(env, node, key, kind, i, n)
  if kind == "AccordionItem" then
    local open = kept(env, key, 0, n, 1) == i
    return open, key, open and 0 or i
  end
  if node.props.isFoldable == false then return true end
  local k = key .. "." .. i
  local open = kept(env, k, 0, 1, i == 1 and 1 or 0) == 1
  return open, k, open and 0 or 1
end

--- Sections that fold: each title gets a small hand chevron, pointing down
--- when the section is open and right when it is closed; an open section's
--- content lines up under the title, a closed one shows its title only; a
--- fine pen rule separates the sections. The title row is a "page" tap
--- (an item "fold:<key>:<i>" with no ink) that opens or closes it.
local function sections(kind)
  local function chevron_w(c, l) return l * 0.42 + c.sp.s end
  local function count(node)
    local n = 0
    for _, sec in ipairs(node.children) do
      if sec.type == kind then n = n + 1 end
    end
    return n
  end
  return {
    declare = function(c, node, key)
      local l = c:lh("label")
      local n, k = count(node), 0
      c:open(node.id, { dir = "col", gap = c.sp.s, w = c:fill_w(), h = c:h() })
      local first = true
      for i, sec in ipairs(node.children) do
        if sec.type == kind then
          k = k + 1
          if not first then c:leaf(node.id .. ":rule" .. i, { w = { "grow" }, h = { "fixed", 0 } }) end
          first = false
          c:open(sec.id, { dir = "row", w = { "grow" } })
          c:space(chevron_w(c, l), true)
          c:open(nil, { dir = "col", gap = c.sp.xs, pad = { 0, 0, 0, c.sp.xs }, w = { "grow" } })
          c:text(sec.id .. ":title", str(sec.props.trigger) or "", "label", true)
          if fold_of(c.env, node, key, kind, k, n) then
            c:within({ "grow" }, nil, c.avail, function()
              for j, ch in ipairs(sec.children) do c:node(ch, key .. "." .. i .. "." .. j) end
            end)
          end
          c:close()
          c:close()
        end
      end
      c:close()
      return true
    end,
    paint = function(p, node, key)
      local b = p:box(node.id)
      if not b then return end
      local item = p:add(node, b.x, b.y, b.w, b.h)
      local l = p:lh("label")
      local cw = l * 0.42
      local n, k = count(node), 0
      for i, sec in ipairs(node.children) do
        local sb = p:box(sec.id)
        if sec.type == kind then k = k + 1 end
        if sec.type == kind and sb then
          local rb = p:box(node.id .. ":rule" .. i)
          if rb then
            local s = seed(key, "between", i)
            strokes(item.ops, hand.line(b.x, rb.y, b.x + b.w, rb.y, T.style("rule"), s), T.pen.fine, s)
          end
          local open, fkey, target = fold_of(p.env, node, key, kind, k, n)
          local sec_item = p:add(sec, sb.x, sb.y, sb.w, sb.h)
          local my = sb.y + l * 0.42
          local st = T.style("mark")
          local s1, s2 = seed(key, "chev1", i), seed(key, "chev2", i)
          if open then
            strokes(sec_item.ops, hand.line(b.x, my, b.x + cw / 2, my + cw * 0.55, st, s1), T.pen.medium, s1)
            strokes(sec_item.ops, hand.line(b.x + cw / 2, my + cw * 0.55, b.x + cw, my, st, s2), T.pen.medium, s2)
          else
            -- The open chevron turned a quarter: its tip to the right, at the open one's middle.
            local cy, x0, x1 = my + cw * 0.275, b.x + cw * 0.225, b.x + cw * 0.775
            strokes(sec_item.ops, hand.line(x0, cy - cw / 2, x1, cy, st, s1), T.pen.medium, s1)
            strokes(sec_item.ops, hand.line(x1, cy, x0, cy + cw / 2, st, s2), T.pen.medium, s2)
          end
          local lines = p:lines(sec.id .. ":title")
          text_ops(sec_item.ops, lines, "label", true)
          if fkey then
            local last = lines[#lines]
            local bottom = max(sb.y + l, last and (last.y + last.h) or sb.y)
            local tap = p:add({ id = "fold:" .. key .. ":" .. k }, b.x, sb.y, b.w, bottom - sb.y, {}, "page")
            tap.key, tap.page = fkey, target
          end
          if open then
            for j, ch in ipairs(sec.children) do p:node(ch, key .. "." .. i .. "." .. j) end
          end
        end
      end
    end,
    intrinsic = function(c, node)
      local m = 0
      for _, sec in ipairs(node.children) do
        if sec.type == kind then
          m = max(m, c:text_width(str(sec.props.trigger), "label", true))
          for _, ch in ipairs(sec.children) do m = max(m, c:intrinsic(ch)) end
        end
      end
      return chevron_w(c, c:lh("label")) + m
    end,
  }
end

H.SectionBlock = sections("SectionItem")
H.Accordion = sections("AccordionItem")

local function tabs_of(node)
  local tabs = {}
  for _, ch in ipairs(node.children) do
    if ch.type == "TabItem" then tabs[#tabs + 1] = ch end
  end
  return tabs
end

local function tab_name(tab, i) return str(tab.props.trigger) or str(tab.props.value) or str(i) end

--- Tabs: the tab names in a row (wrapping), the open one circled; only its
--- content is drawn. Tapping a name opens it (the host keeps which one is open).
H.Tabs = {
  declare = function(c, node, key)
    local tabs = tabs_of(node)
    if #tabs == 0 then return false end
    local sel = selected(c.env, key, #tabs)
    local pad, xs = c.sp.s, c.sp.xs
    c:open(node.id, { dir = "col", gap = c.sp.s, w = c:fill_w(), h = c:h() })
    local avail = c:width_of(node.id, c.avail)
    local widths = {}
    for i, tab in ipairs(tabs) do widths[i] = c:text_width(tab_name(tab, i), "label", i == sel) + 2 * pad end
    c:open(nil, { dir = "col", gap = c.sp.xs, w = { "grow" } })
    for _, r in ipairs(B.wrap_rows(widths, avail, c.sp.s)) do
      c:open(nil, { dir = "row", gap = c.sp.s })
      for _, i in ipairs(r) do
        local name = "tab:" .. key .. ":" .. i
        c:open(name, { dir = "row", pad = { pad, xs, pad, xs }, w = { "fit" } })
        c:text(name .. ":t", tab_name(tabs[i], i), "label", i == sel, { w = { "fit" }, wrap = "none" })
        c:close()
      end
      c:close()
    end
    c:close()
    c:within({ "grow" }, nil, c.avail, function()
      for j, ch in ipairs(tabs[sel].children) do c:node(ch, key .. "." .. sel .. "." .. j) end
    end)
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local tabs = tabs_of(node)
    local sel = selected(p.env, key, #tabs)
    p:add(node, b.x, b.y, b.w, b.h)
    local pad, xs = p.sp.s, p.sp.xs
    local l = p:lh("label")
    for i, tab in ipairs(tabs) do
      local name = "tab:" .. key .. ":" .. i
      local tb = p:box(name)
      if tb then
        local ops = {}
        text_ops(ops, p:lines(name .. ":t"), "label", i == sel)
        if i == sel then
          local tw = p.env.text_width(tab_name(tab, i), "label", true)
          ring(ops, tb.x + pad + tw / 2, tb.y + xs + l / 2, tw / 2 + pad, l / 2 + xs, seed(key, "tab", i))
        end
        local tap = p:add({ id = name }, tb.x, tb.y, tb.w, tb.h, ops, "page")
        tap.key, tap.page = key, i
      end
    end
    for j, ch in ipairs(tabs[sel].children) do p:node(ch, key .. "." .. sel .. "." .. j) end
  end,
  intrinsic = function(c, node)
    local w, m = 0, 0
    for i, tab in ipairs(tabs_of(node)) do
      w = w + c:text_width(tab_name(tab, i), "label", true) + 2 * c.sp.s + (i > 1 and c.sp.s or 0)
      for _, ch in ipairs(tab.children) do m = max(m, c:intrinsic(ch)) end
    end
    return max(w, m)
  end,
}

local function slides_of(node)
  local slides = {}
  if js.is_array(node.props.children) then
    for _, slide in ipairs(node.props.children) do
      if js.is_array(slide) then slides[#slides + 1] = slide end
    end
  end
  return slides
end

--- Carousel: one slide at a time in a hand frame, with "1 / 3" and two
--- hand arrows to turn slides (the host keeps which slide shows).
H.Carousel = {
  declare = function(c, node, key)
    local slides = slides_of(node)
    if #slides == 0 then return false end
    local sel = selected(c.env, key, #slides)
    local pad = card_pad(c.sp)
    c:open(node.id, { dir = "col", pad = pad, gap = c.sp.s, w = c:fill_w(), h = c:h() })
    c:within({ "grow" }, nil, (c.avail or c.env.width) - 2 * pad, function()
      for j, ch in ipairs(slides[sel]) do c:node(ch, key .. "." .. sel .. "." .. j) end
    end)
    c:leaf(node.id .. ":n", { w = { "grow" }, h = { "fixed", c:lh("label") } })
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local slides = slides_of(node)
    local sel = selected(p.env, key, #slides)
    local item = p:add(node, b.x, b.y, b.w, b.h)
    for j, ch in ipairs(slides[sel]) do p:node(ch, key .. "." .. sel .. "." .. j) end
    local l = p:lh("label")
    local nb = p:box(node.id .. ":n")
    local count = sel .. " / " .. #slides
    local cw = p.env.text_width(count, "label")
    local ny = nb.y
    local x, w = b.x, b.w
    text_line(item.ops, count, x + (w - cw) / 2, ny, "label")
    local st = T.style("mark")
    local function arrow(ax, dir, i)
      local ops = {}
      local my = ny + l / 2
      local s1, s2, s3 = seed(key, "arrow", i), seed(key, "head", i), seed(key, "head2", i)
      strokes(ops, hand.line(ax - 18 * dir, my, ax + 18 * dir, my, st, s1), T.pen.medium, s1)
      strokes(ops, hand.line(ax + 6 * dir, my - 10, ax + 18 * dir, my, st, s2), T.pen.medium, s2)
      strokes(ops, hand.line(ax + 6 * dir, my + 10, ax + 18 * dir, my, st, s3), T.pen.medium, s3)
      local target = sel + dir
      if target < 1 then target = #slides elseif target > #slides then target = 1 end
      local tap = p:add({ id = "slide:" .. key .. ":" .. dir }, ax - 30, ny - 6, 60, l + 12, ops, "page")
      tap.key, tap.page = key, target
    end
    arrow(x + (w - cw) / 2 - 50, -1, 1)
    arrow(x + (w + cw) / 2 + 50, 1, 2)
    local s = seed(key, "frame")
    strokes(item.ops, hand.sketch(b.x, b.y, b.w, b.h, T.radius.m, T.style("frame"), s), T.pen.medium, s)
  end,
  intrinsic = function(c, node)
    local m = 0
    for _, slide in ipairs(slides_of(node)) do
      for _, ch in ipairs(slide) do m = max(m, c:intrinsic(ch)) end
    end
    return m + 2 * card_pad(c.sp)
  end,
}

return H
