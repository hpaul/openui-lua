--[[
Charts of the e-ink layout, drawn without colour (hatching and markers
tell series apart): BarChart, HorizontalBarChart, RadarChart, PieChart,
RadialChart, Slice, SingleStackedBarChart, LineChart, AreaChart and
ScatterChart.

A chart draws itself inside the width Clay gives it (a measured leaf,
adapters/eink/box.lua): the handlers below are the drawing code the
adapter always had, function(page, node, x, y, w, key) -> height.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

local str, filled, strings, seed, strokes = D.str, D.filled, D.strings, D.seed, D.strokes
local text_line, centred, lh, number, clamp = D.text_line, D.centred, D.lh, D.number, D.clamp

local V = {} -- the drawing handlers: function(page, node, x, y, w, key) -> height

--- Fills that tell series apart without colour, in a fixed order:
--- diagonal, cross-hatched, the other diagonal, empty, then dense diagonal.
local function pattern(ops, x, y, w, h, i, key, tag)
  local gap = T.hatch.gap * T.pen.fine * T.unit
  local rule = T.style("rule")
  local kind = (i - 1) % 5 + 1
  local a = T.hatch.angle
  if kind == 1 then
    strokes(ops, hand.hatch(x, y, w, h, gap, a, rule, seed(key, tag, 1)), T.pen.fine)
  elseif kind == 2 then
    strokes(ops, hand.hatch(x, y, w, h, gap * 1.4, a, rule, seed(key, tag, 2)), T.pen.fine)
    strokes(ops, hand.hatch(x, y, w, h, gap * 1.4, a + 90, rule, seed(key, tag, 3)), T.pen.fine)
  elseif kind == 3 then
    strokes(ops, hand.hatch(x, y, w, h, gap, a + 90, rule, seed(key, tag, 4)), T.pen.fine)
  elseif kind == 5 then
    strokes(ops, hand.hatch(x, y, w, h, gap / 2, a, rule, seed(key, tag, 5)), T.pen.fine)
  end
end

--- The value a BarChart Series `s` draws for label `i`.
local function bar_value(s, i)
  return js.is_array(s.props.values) and number(s.props.values[i], 0) or 0
end

--- Bars with hand axes and hatching instead of fill. Bar tops are exact
--- (data must not move); each series has its own hatch angle. A value below
--- zero draws no bar.
function V.BarChart(page, node, x, y, w, key)
  local labels = js.is_array(node.props.labels) and node.props.labels or {}
  local series = {}
  for _, c in ipairs(node.children) do
    if c.type == "Series" then series[#series + 1] = c end
  end
  local n = #labels
  if n == 0 or #series == 0 then return 0 end
  local dl = lh(page, "data")
  local ops, h = {}, 0
  local ylabel = filled(node.props.yLabel)
  if ylabel then
    text_line(ops, ylabel, x, y, "data")
    h = dl
  end
  local vmax = 0
  for _, s in ipairs(series) do
    for i = 1, n do
      local v = bar_value(s, i)
      if v > vmax then vmax = v end
    end
  end
  if vmax <= 0 then vmax = 1 end
  local top = y + h + dl
  local ph = math.floor(w * 0.22)
  local base = top + ph
  local x0, x1 = x + page.sp.s, x + w
  local rule = T.style("rule")
  strokes(ops, hand.line(x0, top - dl * 0.5, x0, base, rule, seed(key, "yaxis")), T.pen.medium)
  strokes(ops, hand.line(x0, base, x1, base, rule, seed(key, "xaxis")), T.pen.medium)
  local slot = (x1 - x0) / n
  local bw = slot * 0.6 / #series
  for i = 1, n do
    for si, s in ipairs(series) do
      local v = bar_value(s, i)
      local bh = clamp(ph * v / vmax, 0, ph)
      local bx = x0 + (i - 1) * slot + slot * 0.2 + (si - 1) * bw
      local by = base - bh
      if bh > 0 then
        strokes(ops, hand.box(bx, by, bw, bh, rule, seed(key, "bar", i * 16 + si)), T.pen.medium)
        pattern(ops, bx, by, bw, bh, si, key, "hatch" .. i)
      end
      centred(page, ops, js.to_string(v), bx + bw / 2, by - dl, "data")
    end
    centred(page, ops, str(labels[i]) or "", x0 + (i - 0.5) * slot, base + page.sp.xs, "data")
  end
  h = base + page.sp.xs + dl - y
  if #series > 1 or str(series[1].props.category) then
    local lx = x0
    for si, s in ipairs(series) do
      local cat = str(s.props.category) or ""
      local sw = dl * 0.8
      local ly = y + h + page.sp.xs
      strokes(ops, hand.box(lx, ly + (dl - sw) / 2, sw, sw, rule, seed(key, "key", si)), T.pen.fine)
      pattern(ops, lx, ly + (dl - sw) / 2, sw, sw, si, key, "keyh")
      text_line(ops, cat, lx + sw + page.sp.xs, ly, "data")
      lx = lx + sw + page.sp.s + page.env.text_width(cat, "data") + page.sp.m
    end
    h = h + page.sp.xs + dl
  end
  page:add(node, x, y, w, h, ops)
  return h
end

--- An array prop as finite numbers (0 for items that are not one).
local function numbers(v)
  local out = {}
  if js.is_array(v) then
    for i, x in ipairs(v) do out[i] = number(x, 0) end
  end
  return out
end

--- A number written on a chart: whole numbers as they are, others to one
--- decimal, both as JavaScript writes numbers.
local function fmt(v)
  if v ~= math.floor(v) then v = math.floor(v * 10 + 0.5) / 10 end
  return js.to_string(v)
end

--- Horizontal hatched bars: one row per label, its value at the end.
--- `groups[g] = { name, values }`; with `percent` the values are shares. A
--- value below zero draws no bar.
local function hbars(page, ops, x, y, w, labels, groups, key, percent)
  local dl = lh(page, "data")
  local vmax, total = 0, 0
  for _, g in ipairs(groups) do
    for _, v in ipairs(g.values) do
      if v > vmax then vmax = v end
      total = total + v
    end
  end
  if vmax <= 0 then vmax = 1 end
  local lw = 0
  for _, lab in ipairs(labels) do lw = math.max(lw, page.env.text_width(lab, "data")) end
  lw = math.min(lw, w * 0.35)
  local bx = x + lw + page.sp.s
  local bwmax = w - (bx - x) - page.env.text_width("100%", "data") - page.sp.s
  -- Each series gets its own bar, tall enough for its number beside it.
  local barh = #groups > 1 and dl * 0.8 or dl * 0.7
  local rule = T.style("rule")
  local h = 0
  for i, lab in ipairs(labels) do
    local ry = y + h
    local rowh = math.max(dl, barh * #groups)
    text_line(ops, lab, x, ry + (rowh - dl) / 2, "data")
    for gi, g in ipairs(groups) do
      local v = g.values[i] or 0
      local bw = clamp(bwmax * v / vmax, 0, bwmax)
      local by = ry + (rowh - barh * #groups) / 2 + (gi - 1) * barh
      if bw > 1 then
        strokes(ops, hand.box(bx, by, bw, barh, rule, seed(key, "hbar", i * 16 + gi)), T.pen.medium)
        pattern(ops, bx, by, bw, barh, gi, key, "hh" .. i)
      end
      local vs = percent and (fmt(total > 0 and v * 100 / total or 0) .. "%") or fmt(v)
      text_line(ops, vs, bx + bw + page.sp.xs, by + (barh - dl) / 2, "data")
    end
    h = h + rowh + page.sp.xs
  end
  return h - page.sp.xs
end

--- A key under a chart: each series' name after its hatch swatch or marker.
local function legend(page, ops, x, y, names, key, markers)
  local dl = lh(page, "data")
  local lx = x
  for i, name in ipairs(names) do
    local sw = dl * 0.7
    local sy = y + (dl - sw) / 2
    if markers then
      strokes(ops, markers(lx + sw / 2, sy + sw / 2, sw * 0.4, i), T.pen.medium)
    else
      strokes(ops, hand.box(lx, sy, sw, sw, T.style("rule"), seed(key, "key", i)), T.pen.fine)
      pattern(ops, lx, sy, sw, sw, i, key, "keyh")
    end
    text_line(ops, name, lx + sw + page.sp.xs, y, "data")
    lx = lx + sw + page.sp.s + page.env.text_width(name, "data") + page.sp.m
  end
  return dl
end

local function series_of(node)
  local out = {}
  for _, c in ipairs(node.children) do
    if c.type == "Series" then
      out[#out + 1] = { name = str(c.props.category) or "", values = numbers(c.props.values) }
    end
  end
  return out
end

function V.HorizontalBarChart(page, node, x, y, w, key)
  local labels, groups = strings(node.props.labels), series_of(node)
  if #labels == 0 or #groups == 0 then return 0 end
  local ops = {}
  local h = hbars(page, ops, x, y, w, labels, groups, key, false)
  if #groups > 1 then
    local names = {}
    for i, g in ipairs(groups) do names[i] = g.name end
    h = h + page.sp.xs + legend(page, ops, x, y + h + page.sp.xs, names, key)
  end
  page:add(node, x, y, w, h, ops)
  return h
end

--- Parts of a whole drawn as sorted bars with percentages (the pie
--- fallback decided in docs/research/constrained-surfaces.md section 9).
local function shares(page, node, x, y, w, key)
  local labels, values = strings(node.props.labels), numbers(node.props.values)
  if #labels == 0 then return 0 end
  local idx = {}
  for i = 1, #labels do idx[i] = i end
  table.sort(idx, function(a, b)
    if (values[a] or 0) ~= (values[b] or 0) then return (values[a] or 0) > (values[b] or 0) end
    return a < b
  end)
  local sl, sv = {}, {}
  for k, i in ipairs(idx) do sl[k], sv[k] = labels[i], values[i] or 0 end
  local ops = {}
  local h = hbars(page, ops, x, y, w, sl, { { name = "", values = sv } }, key, true)
  page:add(node, x, y, w, h, ops)
  return h
end
V.PieChart = shares
V.RadialChart = shares

--- A lone slice (no component accepts Slice as a child, but if one comes):
--- its name and value as a single hatched bar.
function V.Slice(page, node, x, y, w, key)
  local ops = {}
  local h = hbars(page, ops, x, y, w, { str(node.props.category) or "" },
    { { name = "", values = { number(node.props.value, 0) } } }, key, false)
  page:add(node, x, y, w, h, ops)
  return h
end

--- One bar split into parts, each with its own fill and its share written
--- inside it (on a patch of paper); a key underneath names each fill. A
--- part below zero has no share.
function V.SingleStackedBarChart(page, node, x, y, w, key)
  local labels, values = strings(node.props.labels), numbers(node.props.values)
  if #labels == 0 then return 0 end
  for i, v in ipairs(values) do
    if v < 0 then values[i] = 0 end
  end
  local total = 0
  for _, v in ipairs(values) do total = total + v end
  if total <= 0 then total = 1 end
  local dl = lh(page, "data")
  local bh = dl * 1.4
  local ops = {}
  local rule = T.style("rule")
  local bx = x
  for i = 1, #labels do
    local bw = clamp(w * (values[i] or 0) / total, 0, w)
    if bw > 1 then
      strokes(ops, hand.box(bx, y, bw, bh, rule, seed(key, "part", i)), T.pen.medium)
      pattern(ops, bx, y, bw, bh, i, key, "part")
      local share = fmt((values[i] or 0) * 100 / total) .. "%"
      local sw = page.env.text_width(share, "data", true)
      if sw + 12 < bw then
        local tx, ty = bx + (bw - sw) / 2, y + (bh - dl) / 2
        ops[#ops + 1] = { op = "fill", color = "paper", pts = { tx - 5, ty, tx + sw + 5, ty, tx + sw + 5, ty + dl,
          tx - 5, ty + dl } }
        text_line(ops, share, tx, ty, "data", true)
      end
    end
    bx = bx + bw
  end
  local names = {}
  for i, lab in ipairs(labels) do names[i] = lab .. " " .. fmt((values[i] or 0) * 100 / total) .. "%" end
  local h = bh + page.sp.xs
  h = h + legend(page, ops, x, y + h, names, key)
  page:add(node, x, y, w, h, ops)
  return h
end

--- Radar values compare series per label: drawn as grouped horizontal bars.
V.RadarChart = V.HorizontalBarChart

--- A point marker that tells series apart without colour: a dot, a cross or
--- a ring, by series number `i`; `s` is its seed.
local function marker(cx, cy, r, i, s)
  local st = T.style("mark")
  local kind = (i - 1) % 3
  if kind == 0 then
    return hand.blob(cx - r, cy - r, 2 * r, 2 * r, r, st, s)
  elseif kind == 1 then
    return hand.cross(cx - r, cy - r, 2 * r, st, s)
  end
  return hand.ellipse(cx, cy, r, r, st, s)
end

--- Axes for a plot area; returns the plot box.
local function axes(page, ops, x, y, w, ph, key, ylabel)
  local dl = lh(page, "data")
  local h = 0
  if ylabel then
    text_line(ops, ylabel, x, y, "data")
    h = dl
  end
  local top = y + h + dl * 0.5
  local x0, x1 = x + page.sp.s, x + w
  local base = top + ph
  local rule = T.style("rule")
  strokes(ops, hand.line(x0, top, x0, base, rule, seed(key, "yaxis")), T.pen.medium)
  strokes(ops, hand.line(x0, base, x1, base, rule, seed(key, "xaxis")), T.pen.medium)
  return x0, top, x1, base
end

--- Lines through exact points, dashed for the second series, with point
--- markers; AreaChart adds vertical hatching under its first series. A
--- value below zero sits on the axis.
local function lines_chart(page, node, x, y, w, key, area)
  local labels, groups = strings(node.props.labels), series_of(node)
  local n = #labels
  if n == 0 or #groups == 0 then return 0 end
  local dl = lh(page, "data")
  local ops = {}
  local vmax = 0
  for _, g in ipairs(groups) do
    for _, v in ipairs(g.values) do if v > vmax then vmax = v end end
  end
  if vmax <= 0 then vmax = 1 end
  local ph = math.floor(w * 0.22)
  local x0, _, x1, base = axes(page, ops, x, y, w, ph, key, filled(node.props.yLabel))
  local slot = (x1 - x0) / n
  local function px(i) return x0 + (i - 0.5) * slot end
  local function py(v) return clamp(base - ph * v / vmax, y, base) end
  local gap = T.hatch.gap * T.pen.fine * T.unit
  for gi, g in ipairs(groups) do
    local pts = {}
    for i = 1, n do
      pts[#pts + 1] = px(i)
      pts[#pts + 1] = py(g.values[i] or 0)
    end
    if area and gi == 1 then
      -- Vertical hatching from the axis up to the line.
      local xx = px(1)
      while xx <= px(n) do
        local i = math.min(n - 1, math.floor((xx - px(1)) / slot) + 1)
        local t = (xx - px(i)) / slot
        local vy = pts[2 * i] * (1 - t) + (pts[2 * i + 2] or pts[2 * i]) * t
        if base - vy > 2 then
          ops[#ops + 1] = { op = "stroke", pts = { xx, base, xx, vy }, pen = T.pen.fine, taper = false }
        end
        xx = xx + gap
      end
    end
    ops[#ops + 1] = { op = "stroke", pts = pts, pen = gi == 1 and T.pen.bold or T.pen.medium, dash = gi > 1 }
    for i = 1, n do
      strokes(ops, marker(pts[2 * i - 1], pts[2 * i], 7, gi, seed(key, "pt" .. gi, i)), T.pen.medium)
    end
  end
  for i, lab in ipairs(labels) do
    centred(page, ops, lab, px(i), base + page.sp.xs, "data")
  end
  local h = base + page.sp.xs + dl - y
  if #groups > 1 or groups[1].name ~= "" then
    local names = {}
    for i, g in ipairs(groups) do names[i] = g.name end
    h = h + page.sp.xs + legend(page, ops, x0, y + h + page.sp.xs, names, key,
      function(cx, cy, r, i) return marker(cx, cy, r, i, seed(key, "ptkey", i)) end)
  end
  page:add(node, x, y, w, h, ops)
  return h
end

function V.LineChart(page, node, x, y, w, key) return lines_chart(page, node, x, y, w, key, false) end
function V.AreaChart(page, node, x, y, w, key) return lines_chart(page, node, x, y, w, key, true) end

function V.ScatterChart(page, node, x, y, w, key)
  local sets = {}
  local xmin, xmax, ymin, ymax
  for _, c in ipairs(node.children) do
    if c.type == "ScatterSeries" then
      local pts = {}
      for _, p in ipairs(c.children) do
        if p.type == "Point" then
          local px, py = number(p.props.x), number(p.props.y)
          if px and py then
            pts[#pts + 1] = { px, py }
            xmin, xmax = math.min(xmin or px, px), math.max(xmax or px, px)
            ymin, ymax = math.min(ymin or py, py), math.max(ymax or py, py)
          end
        end
      end
      sets[#sets + 1] = { name = str(c.props.name) or "", pts = pts }
    end
  end
  if not xmin then return 0 end
  if xmax == xmin then xmax = xmin + 1 end
  if ymax == ymin then ymax = ymin + 1 end
  local dl = lh(page, "data")
  local ops = {}
  local ph = math.floor(w * 0.26)
  local x0, top, x1, base = axes(page, ops, x, y, w, ph, key, filled(node.props.yLabel))
  local m = 14
  for si, set in ipairs(sets) do
    for pi, p in ipairs(set.pts) do
      -- Kept in the plot when a range too wide for a number gives inf or NaN.
      local cx = clamp(x0 + m + (x1 - x0 - 2 * m) * (p[1] - xmin) / (xmax - xmin), x0, x1)
      local cy = clamp(base - m - (base - top - 2 * m) * (p[2] - ymin) / (ymax - ymin), top, base)
      strokes(ops, marker(cx, cy, 7, si, seed(key, "pt" .. si, pi)), T.pen.medium)
    end
  end
  text_line(ops, fmt(xmin), x0, base + page.sp.xs, "data")
  local xs = fmt(xmax)
  text_line(ops, xs, x1 - page.env.text_width(xs, "data"), base + page.sp.xs, "data")
  local xl = filled(node.props.xLabel)
  if xl then
    text_line(ops, xl, x0 + (x1 - x0 - page.env.text_width(xl, "data")) / 2, base + page.sp.xs, "data")
  end
  local h = base + page.sp.xs + dl - y
  local names = {}
  for i, set in ipairs(sets) do names[i] = set.name end
  h = h + page.sp.xs + legend(page, ops, x0, y + h + page.sp.xs, names, key,
    function(cx, cy, r, i) return marker(cx, cy, r, i, seed(key, "ptkey", i)) end)
  page:add(node, x, y, w, h, ops)
  return h
end

-- Each one is a measured leaf: Clay gives the width, the handler the height
-- and the drawing (adapters/eink/box.lua, Decl:measured).
local H = {}
for name, fn in pairs(V) do
  H[name] = {
    declare = function(c, node, key)
      local w = c:w()
      if w[1] == "fit" then w = { "grow" } end
      return c:measured(node, key, fn, { w = w })
    end,
    paint = function(p, node, key) p:measured(node, key, fn) end,
    intrinsic = function(c) return c.env.width end,
    wide = true,
  }
end

return H
