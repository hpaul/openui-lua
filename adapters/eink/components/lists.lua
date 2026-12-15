--[[
Lists and tables of the e-ink layout: Steps, Table, FollowUpBlock and
ListBlock.

Each component is { declare = fn(c, node, key), paint = fn(p, node, key),
intrinsic = fn(c, node) }; see adapters/eink/box.lua. Clay places and
wraps; the paint draws with the same hand shapes and seeds as before.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

local str, filled, strings, seed = D.str, D.filled, D.strings, D.seed
local strokes, text_line, text_ops, centred = D.strokes, D.text_line, D.text_ops, D.centred
local ring, ink_dot = D.ring, D.ink_dot
local max, floor = math.max, math.floor

local H = {}

local function steps_of(node)
  local items = {}
  for _, ch in ipairs(node.children) do
    if ch.type == "StepsItem" then items[#items + 1] = ch end
  end
  return items
end

--- The widest word of `s` in `role` (CSS min-content of a text).
local function widest_word(c, s, role, bold)
  local m = 0
  if type(s) ~= "string" then return 0 end
  for word in s:gmatch("%S+") do m = max(m, c:text_width(word, role, bold)) end
  return m
end

--- Column widths for steps whose narrowest columns are `mins`, sharing
--- `w`: equal where they can be, never below a column's min (its widest
--- word and a gap), so no label runs into its neighbour. nil when the mins
--- alone do not fit (the steps then go one under another).
local function steps_widths(mins, w)
  local n = #mins
  local total = 0
  for i = 1, n do total = total + mins[i] end
  if total > w then return nil end
  local widths, fixed = {}, {}
  while true do
    local rest, free = w, 0
    for i = 1, n do
      if fixed[i] then rest = rest - mins[i] else free = free + 1 end
    end
    local share = free > 0 and floor(rest / free) or 0
    local again = false
    for i = 1, n do
      if not fixed[i] and mins[i] > share then
        fixed[i] = true
        again = true
      end
    end
    if not again then
      local used = 0
      for i = 1, n do
        widths[i] = fixed[i] and mins[i] or share
        used = used + widths[i]
      end
      -- The pixels left by rounding go to the last free column.
      for i = n, 1, -1 do
        if not fixed[i] then
          widths[i] = widths[i] + (w - used)
          break
        end
      end
      return widths
    end
  end
end

--- Steps side by side: numbered hand circles joined by a line, each title
--- and its details centred under its circle. The columns share the width
--- equally, but a column is never narrower than its widest word and a gap;
--- when the steps cannot fit side by side that way, they go one under
--- another, the circles joined by a line down the left.
H.Steps = {
  declare = function(c, node)
    local items = steps_of(node)
    local n = #items
    if n == 0 then return false end
    local w = c:width_of(node.id, c.avail)
    local d = c:lh("label")
    local half = floor(c.sp.s / 2)
    local mins = {}
    for i, it in ipairs(items) do
      mins[i] = math.ceil(max(d, widest_word(c, str(it.props.title), "label", true),
        widest_word(c, filled(it.props.details), "data"))) + 2 * half
    end
    local widths = steps_widths(mins, w)
    c.st.steps_down = c.st.steps_down or {}
    c.st.steps_down[node.id] = widths == nil
    if not widths then
      c:open(node.id, { dir = "col", gap = c.sp.s, w = c:fill_w(), h = c:h() })
      for i, it in ipairs(items) do
        c:open(node.id .. ":s" .. i, { dir = "row", gap = c.sp.s, w = { "grow" } })
        c:leaf(node.id .. ":c" .. i, { w = { "fixed", d }, h = { "fixed", d } })
        c:open(nil, { dir = "col", w = { "grow" } })
        c:text(node.id .. ":t" .. i, str(it.props.title) or "", "label", true)
        local det = filled(it.props.details)
        if det then c:text(node.id .. ":d" .. i, det, "data", false) end
        c:close()
        c:close()
      end
      c:close()
      return true
    end
    c:open(node.id, { dir = "row", w = c:fill_w(), h = c:h() })
    for i, it in ipairs(items) do
      c:open(node.id .. ":s" .. i, { dir = "col", ax = "center", w = { "fixed", widths[i] } })
      c:leaf(node.id .. ":c" .. i, { w = { "fixed", d }, h = { "fixed", d } })
      c:space(c.sp.xs)
      c:text(node.id .. ":t" .. i, str(it.props.title) or "", "label", true, { align = "center", pad = { half, 0, half, 0 } })
      local det = filled(it.props.details)
      if det then c:text(node.id .. ":d" .. i, det, "data", false, { align = "center", pad = { half, 0, half, 0 } }) end
      c:close()
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local items = steps_of(node)
    local n = #items
    local d = p:lh("label")
    local ops = {}
    if p.st.steps_down and p.st.steps_down[node.id] then
      for i = 1, n do
        local cb = p:box(node.id .. ":c" .. i)
        if cb then
          local cx, cy = cb.x + d / 2, cb.y + d / 2
          ring(ops, cx, cy, d / 2, d / 2, seed(key, "step", i))
          centred(p, ops, str(i), cx, cb.y, "label", true)
          local nb = i < n and p:box(node.id .. ":c" .. (i + 1))
          if nb then
            local s = seed(key, "link", i)
            strokes(ops, hand.line(cx, cb.y + d + 8, cx, nb.y - 8, T.style("rule"), s), T.pen.fine, s)
          end
        end
        text_ops(ops, p:lines(node.id .. ":t" .. i), "label", true)
        text_ops(ops, p:lines(node.id .. ":d" .. i), "data", false)
      end
      p:add(node, b.x, b.y, b.w, b.h, ops)
      return
    end
    for i = 1, n do
      local col = p:box(node.id .. ":s" .. i)
      local cx = col.x + col.w / 2
      ring(ops, cx, b.y + d / 2, d / 2, d / 2, seed(key, "step", i))
      centred(p, ops, str(i), cx, b.y, "label", true)
      if i < n then
        local nx = p:box(node.id .. ":s" .. (i + 1))
        local ncx = nx and (nx.x + nx.w / 2) or (cx + col.w)
        local s = seed(key, "link", i)
        strokes(ops, hand.line(cx + d / 2 + 8, b.y + d / 2, ncx - d / 2 - 8, b.y + d / 2, T.style("rule"), s),
          T.pen.fine, s)
      end
      for _, l in ipairs(p:lines(node.id .. ":t" .. i)) do centred(p, ops, l.text, cx, l.y, "label", true) end
      for _, l in ipairs(p:lines(node.id .. ":d" .. i)) do centred(p, ops, l.text, cx, l.y, "data") end
    end
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    local m = 0
    local items = steps_of(node)
    for _, it in ipairs(items) do
      m = max(m, c:text_width(str(it.props.title), "label", true), c:text_width(filled(it.props.details), "data"))
    end
    return (m + c.sp.s) * #items
  end,
}

--- The columns of a table: { node, label, cells }, and the row count.
local function columns(node)
  local cols, rows = {}, 0
  for _, ch in ipairs(node.children) do
    if ch.type == "Col" then
      local cells = strings(ch.props.data)
      cols[#cols + 1] = { node = ch, label = str(ch.props.label) or "", cells = cells }
      rows = max(rows, #cells)
    end
  end
  return cols, rows
end

--- The widest word of `s` (CSS min-content) and its whole width
--- (max-content), in px.
local function extent(c, s, role, bold)
  local lo = 0
  for word in s:gmatch("%S+") do lo = max(lo, c:text_width(word, role, bold)) end
  return lo, c:text_width(s, role, bold)
end

--- Column widths as CSS auto tables do: every column at least its widest
--- word, the room left shared by how much more each column holds; widths
--- fill `w` exactly (whole px, the rest to the last column). When even the
--- widest words do not fit, columns shrink in proportion and words overflow
--- their cells.
function H.table_widths(c, cols, w)
  local pad = c.sp.s
  local lo, hi, slo, shi = {}, {}, 0, 0
  for ci, col in ipairs(cols) do
    local a, b = extent(c, col.label, "label", true)
    for _, s in ipairs(col.cells) do
      local x, y = extent(c, s, "data")
      a, b = max(a, x), max(b, y)
    end
    lo[ci], hi[ci] = a + 2 * pad, b + 2 * pad
    slo, shi = slo + lo[ci], shi + hi[ci]
  end
  local out, used = {}, 0
  for ci = 1, #cols do
    local v
    if shi <= w then
      v = hi[ci] * w / shi
    elseif slo < w then
      v = lo[ci] + (w - slo) * (hi[ci] - lo[ci]) / (shi - slo)
    else
      v = lo[ci] * w / slo
    end
    out[ci] = floor(v)
    used = used + out[ci]
  end
  if #cols > 0 then out[#cols] = out[#cols] + (w - used) end
  return out, shi
end

--- A table in a hand frame: a bold header, a pen rule under it, fine rules
--- between rows. Every cell wraps its words with the line height of its
--- role (D5), so a row is as tall as its tallest cell.
H.Table = {
  declare = function(c, node)
    local cols, rows = columns(node)
    if #cols == 0 then return false end
    local w = c:width_of(node.id, c.avail)
    local widths = H.table_widths(c, cols, w)
    local pad, xs = c.sp.s, c.sp.xs
    local id = node.id
    c:open(id, { dir = "col", pad = { 0, xs, 0, c.sp.s }, w = c:fill_w(), h = c:h() })
    c:open(id .. ":h", { dir = "row" })
    for ci, col in ipairs(cols) do
      c:open(nil, { dir = "col", pad = { pad, 0, pad, 0 }, w = { "fixed", widths[ci] } })
      c:text(id .. ":h" .. ci, col.label, "label", true)
      c:close()
    end
    c:close()
    c:space(2 * xs)
    for r = 1, rows do
      c:open(id .. ":r" .. r, { dir = "row" })
      for ci, col in ipairs(cols) do
        c:open(nil, { dir = "col", pad = { pad, 0, pad, 0 }, w = { "fixed", widths[ci] } })
        c:text(id .. ":c" .. r .. "." .. ci, col.cells[r] or "", "data", false)
        c:close()
      end
      c:close()
      if r < rows then c:space(c.sp.s) end
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local cols, rows = columns(node)
    local ops = {}
    local id = node.id
    for ci = 1, #cols do text_ops(ops, p:lines(id .. ":h" .. ci), "label", true) end
    local hb = p:box(id .. ":h")
    local ry = hb.y + hb.h + p.sp.xs
    local sh = seed(key, "head")
    strokes(ops, hand.line(b.x + 8, ry, b.x + b.w - 8, ry, T.style("rule"), sh), T.pen.medium, sh)
    for r = 1, rows do
      for ci = 1, #cols do text_ops(ops, p:lines(id .. ":c" .. r .. "." .. ci), "data", false) end
      if r < rows then
        local rb = p:box(id .. ":r" .. r)
        local ly = rb.y + rb.h + p.sp.s / 2
        local s = seed(key, "row", r)
        strokes(ops, hand.line(b.x + 8, ly, b.x + b.w - 8, ly, T.style("rule"), s), T.pen.fine, s)
      end
    end
    local sf = seed(key, "frame")
    strokes(ops, hand.sketch(b.x, b.y, b.w, b.h, T.radius.s, T.style("frame"), sf), T.pen.medium, sf)
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    local cols = columns(node)
    local _, shi = H.table_widths(c, cols, 1e9)
    return shi
  end,
  wide = true,
}

--- Suggested next questions, each after a hand-drawn arrow.
local ARROW = 44

H.FollowUpBlock = {
  declare = function(c, node)
    c:open(node.id, { dir = "col", gap = c.sp.xs, w = c:fill_w(), h = c:h() })
    for _, it in ipairs(node.children) do
      if it.type == "FollowUpItem" then
        c:open(it.id, { dir = "row", w = { "grow" } })
        c:space(ARROW + c.sp.s, true)
        c:text(it.id .. ":t", str(it.props.text) or "", "prose", false)
        c:close()
      end
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    p:add(node, b.x, b.y, b.w, b.h)
    local l = p:lh("prose")
    for i, it in ipairs(node.children) do
      local rb = p:box(it.id)
      if it.type == "FollowUpItem" and rb then
        local ops = {}
        local x, my = rb.x, rb.y + l * 0.55
        local st = T.style("mark")
        local s1, s2, s3 = seed(key, "arrow", i), seed(key, "head1", i), seed(key, "head2", i)
        strokes(ops, hand.line(x, my, x + ARROW, my, st, s1), T.pen.medium, s1)
        strokes(ops, hand.line(x + ARROW - 14, my - 10, x + ARROW, my, st, s2), T.pen.medium, s2)
        strokes(ops, hand.line(x + ARROW - 14, my + 10, x + ARROW, my, st, s3), T.pen.medium, s3)
        text_ops(ops, p:lines(it.id .. ":t"), "prose", false)
        local row = p:add(it, rb.x, rb.y, rb.w, rb.h, ops, "follow")
        row.text = str(it.props.text)
      end
    end
  end,
  intrinsic = function(c, node)
    local m = 0
    for _, it in ipairs(node.children) do m = max(m, c:text_width(str(it.props.text), "prose")) end
    return ARROW + c.sp.s + m
  end,
}

--- The marker column of a list: it fits the widest number.
local function marker_width(c, node, l)
  local numbered = node.props.variant == "number"
  local count = 0
  for _, it in ipairs(node.children) do
    if it.type == "ListItem" then count = count + 1 end
  end
  return (numbered and c.env.text_width(count .. ".", "label", true) or l * 0.3) + c.sp.s
end

--- Whether the action word of an item fits after the last title line
--- (else it goes on a line of its own).
local function action_fits(env, sp, last, act, right)
  if not last then return true end
  local ax = last.x + env.text_width(last.text, "label", true) + sp.m
  return ax + env.text_width(act, "label", true) <= right, ax
end

--- Whether ListItem `it` has an action (the reference ListBlock: "When
--- action is provided, the item becomes clickable").
local function has_action(it)
  local a = it.props.action
  return a ~= nil and a ~= js.null
end

--- The room of the hand chevron at the end of an item that has an action
--- but no action label (the reference draws a chevron there too).
local function chevron_w(sp, l) return l * 0.42 + sp.s end

--- A list with numbers or hand dots. An item with an action is a press as
--- a whole row: its action label is an underlined word at the end, and
--- without a label a hand chevron at the row's end says it can be tapped.
--- An action label alone (no action) stays a press, as before.
H.ListBlock = {
  declare = function(c, node)
    local l = c:lh("label")
    local mw = marker_width(c, node, l)
    c:open(node.id, { dir = "col", gap = c.sp.s, w = c:fill_w(), h = c:h() })
    for _, it in ipairs(node.children) do
      if it.type == "ListItem" then
        c:open(it.id, { dir = "row", w = { "grow" } })
        c:space(mw, true)
        c:open(nil, { dir = "col", w = { "grow" } })
        local tname = it.id .. ":title"
        c:text(tname, str(it.props.title) or "", "label", true)
        local act = str(it.props.actionLabel)
        if act then
          -- From the previous pass: does the action fit after the title?
          local own = false
          local prev = c.prev
          local pl = prev and prev.lines[tname]
          local rb = prev and prev.boxes[it.id]
          if pl and rb then
            local last = pl[#pl]
            own = not action_fits(c.env, c.sp, { x = last[2], text = last[1] }, act, rb[1] + rb[3])
          end
          if own then c:space(l) end
          c:assume(tname, "act", own, function(res)
            local nl, nb = res.lines[tname], res.boxes[it.id]
            if not nl or not nb then return true end
            local last = nl[#nl]
            local fits = action_fits(c.env, c.sp, { x = last[2], text = last[1] }, act, nb[1] + nb[3])
            return own == not fits
          end)
        end
        local sub = filled(it.props.subtitle)
        if sub then c:text(it.id .. ":sub", sub, "data", false) end
        c:close()
        if not act and has_action(it) then c:space(chevron_w(c.sp, l), true) end
        c:close()
      end
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local numbered = node.props.variant == "number"
    p:add(node, b.x, b.y, b.w, b.h)
    local l = p:lh("label")
    local n = 0
    for i, it in ipairs(node.children) do
      local rb = p:box(it.id)
      if it.type == "ListItem" and rb then
        n = n + 1
        local ops = {}
        if numbered then
          text_line(ops, n .. ".", rb.x, rb.y, "label", true)
        else
          local q = l * 0.12
          ink_dot(ops, rb.x + 6, rb.y + l / 2 - q, q, seed(key, "dot", i))
        end
        local lines = p:lines(it.id .. ":title")
        text_ops(ops, lines, "label", true)
        local act = str(it.props.actionLabel)
        local tap = nil
        if act and lines[1] then
          local last = lines[#lines]
          local fits, ax = action_fits(p.env, p.sp, last, act, rb.x + rb.w)
          local ay = last.y
          if not fits then ax, ay = lines[1].x, last.y + l end
          local aw = p.env.text_width(act, "label", true)
          text_line(ops, act, ax, ay, "label", true)
          local s = seed(key, "act", i)
          strokes(ops, hand.line(ax, ay + l, ax + aw, ay + l, T.style("mark"), s), T.pen.medium, s)
          tap = "press"
        elseif has_action(it) and lines[1] then
          local cw = l * 0.42
          local x1 = rb.x + rb.w - (chevron_w(p.sp, l) - cw) / 2
          local x0, cy = x1 - cw * 0.55, lines[1].y + l / 2
          local st, s1, s2 = T.style("mark"), seed(key, "chev1", i), seed(key, "chev2", i)
          strokes(ops, hand.line(x0, cy - cw / 2, x1, cy, st, s1), T.pen.medium, s1)
          strokes(ops, hand.line(x1, cy, x0, cy + cw / 2, st, s2), T.pen.medium, s2)
          tap = "press"
        end
        text_ops(ops, p:lines(it.id .. ":sub"), "data", false)
        p:add(it, rb.x, rb.y, rb.w, rb.h, ops, tap)
      end
    end
  end,
  intrinsic = function(c, node)
    local l = c:lh("label")
    local m = 0
    for _, it in ipairs(node.children) do
      if it.type == "ListItem" then
        local act = str(it.props.actionLabel)
        local tail = act and (c.sp.m + c:text_width(act, "label", true))
          or (has_action(it) and chevron_w(c.sp, l)) or 0
        m = max(m, c:text_width(str(it.props.title), "label", true) + tail,
          c:text_width(filled(it.props.subtitle), "data"))
      end
    end
    return marker_width(c, node, l) + m
  end,
}

return H
