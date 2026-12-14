--[[
Form components of the e-ink layout: Form, FormControl, Label, Input,
TextArea, Select, DatePicker, Slider, RadioGroup, CheckBoxGroup,
SwitchGroup, Button and Buttons.

Each component is { declare = fn(c, node, key), paint = fn(p, node, key),
intrinsic = fn(c, node) }; see adapters/eink/box.lua. Clay places and
wraps; the paint draws with the same hand shapes and seeds as before.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")
local B = require("eink.box")

local str, filled, seed, strokes = D.str, D.filled, D.seed, D.strokes
local text_line, centred, grey = D.text_line, D.centred, D.grey
local ring, ink_dot, number, clamp = D.ring, D.ink_dot, D.number, D.clamp
local max, min, floor = math.max, math.min, math.floor

local H = {}

local function text_ops(ops, lines, role, bold, color)
  for _, l in ipairs(lines) do
    ops[#ops + 1] = { op = "text", text = l.text, x = l.x, y = l.y, role = role, bold = bold, color = color }
  end
end

--- A field fills its parent, also in a row.
local function fill(c)
  local w = c:w()
  if w[1] == "fit" then return { "grow" } end
  return w
end

--- Form: its fields in a column, the buttons last.
local function form_order(node)
  local order, later = {}, {}
  for i, ch in ipairs(node.children) do
    if ch.type == "Buttons" or ch.type == "Button" then later[#later + 1] = i else order[#order + 1] = i end
  end
  for _, i in ipairs(later) do order[#order + 1] = i end
  return order
end

H.Form = {
  declare = function(c, node, key)
    c:open(node.id, { dir = "col", gap = c.sp.m, w = fill(c), h = c:h() })
    c:within({ "grow" }, nil, c.avail, function()
      for _, i in ipairs(form_order(node)) do c:node(node.children[i], key .. "." .. i) end
    end)
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    p:add(node, b.x, b.y, b.w, b.h)
    for _, i in ipairs(form_order(node)) do p:node(node.children[i], key .. "." .. i) end
  end,
}

local function input_label(node)
  if node.parent and node.parent.type == "FormControl" then return "" end
  return str(node.props.label) or str(node.props.placeholder) or str(node.props.name) or ""
end

H.Input = {
  declare = function(c, node)
    local label = input_label(node)
    c:open(node.id, { dir = "col", w = fill(c), h = c:h() })
    if label ~= "" then
      c:text(node.id .. ":label", label, "label", false)
      c:space(c.sp.xs)
    end
    c:leaf(node.id .. ":field", { w = { "grow" }, h = { "fixed", c:lh("prose") + T.pen.medium } })
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    local f = p:box(node.id .. ":field")
    if not b or not f then return end
    local ops = {}
    text_ops(ops, p:lines(node.id .. ":label"), "label", false)
    local value = filled(node.value)
    local in_control = node.parent and node.parent.type == "FormControl"
    if value then
      text_line(ops, value, b.x + p.sp.s, f.y, "prose")
    elseif in_control and str(node.props.placeholder) then
      text_line(ops, str(node.props.placeholder), b.x + p.sp.s, f.y, "prose")
      grey(ops)
    end
    local ry = f.y + p:lh("prose")
    local s = seed(key, "rule")
    strokes(ops, hand.line(b.x, ry, b.x + b.w, ry, T.style("rule"), s), T.pen.medium, s)
    p:add(node, b.x, b.y, b.w, b.h, ops, "write")
  end,
  intrinsic = function(c, node)
    return max(c:text_width(input_label(node), "label"), floor(560 * (c.env.scale or 1)))
  end,
}

local function button_label(node) return str(node.props.label) or str(node.props.text) or "Button" end

local function button_pad(sp) return sp.m, sp.s * 0.75 end

H.Button = {
  declare = function(c, node)
    local px, py = button_pad(c.sp)
    if node.props.variant == "tertiary" then px = 0 end
    c:open(node.id, { dir = "row", pad = { px, py, px, py }, w = { "fit" } })
    c:text(node.id .. ":t", button_label(node), "label", true, { w = { "fit" }, wrap = "none" })
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local label = button_label(node)
    local l = p:lh("label")
    local _, py = button_pad(p.sp)
    local ops = {}
    local style = T.style("frame")
    if node.props.variant == "tertiary" then
      local tw = p.env.text_width(label, "label", true)
      text_ops(ops, p:lines(node.id .. ":t"), "label", true)
      local s = seed(key, "underline")
      strokes(ops, hand.line(b.x, b.y + py + l, b.x + tw, b.y + py + l, T.style("mark"), s), T.pen.medium, s)
      p:add(node, b.x, b.y, b.w, b.h, ops, "press")
      return
    elseif node.props.variant == "primary" then
      -- An inked button: a filled hand shape with the label in paper colour.
      ops[#ops + 1] = { op = "fill", pts = hand.blob(b.x, b.y, b.w, b.h, T.radius.s, style, seed(key, "fill"))[1] }
      text_ops(ops, p:lines(node.id .. ":t"), "label", true, "paper")
    else
      local s = seed(key, "frame")
      strokes(ops, hand.sketch(b.x, b.y, b.w, b.h, T.radius.s, style, s), T.pen.medium, s)
      text_ops(ops, p:lines(node.id .. ":t"), "label", true)
    end
    p:add(node, b.x, b.y, b.w, b.h, ops, "press")
  end,
  intrinsic = function(c, node)
    local px = button_pad(c.sp)
    if node.props.variant == "tertiary" then px = 0 end
    return c:text_width(button_label(node), "label", true) + 2 * px
  end,
}

--- Buttons: in a row that wraps onto new lines (or a column).
H.Buttons = {
  declare = function(c, node, key)
    local column = node.props.direction == "column"
    return c:children(node.children, key, { name = node.id, always = true, dir = column and "col" or "row",
      gap = c.sp.s, wrap = not column, row_gap = c.sp.s, w = fill(c), h = c:h(), cw = { "fit" } })
  end,
  paint = function(p, node, key) p:children(node.children, key) end,
  intrinsic = function(c, node)
    local w, n = 0, 0
    for _, ch in ipairs(node.children) do
      w = w + c:intrinsic(ch)
      n = n + 1
    end
    return w + max(0, n - 1) * c.sp.s
  end,
}

H.FormControl = {
  declare = function(c, node, key)
    local label, hint = filled(node.props.label), filled(node.props.hint)
    c:open(node.id, { dir = "col", w = fill(c), h = c:h() })
    if label then
      c:text(node.id .. ":label", label, "label", false)
      c:space(c.sp.xs)
    end
    c:within({ "grow" }, nil, c.avail, function()
      for i, ch in ipairs(B.slots(c.env, node, "input")) do
        if ch.slot then
          c:slot(ch.slot, key, { slot_gap = c.sp.s })
        else
          c:node(ch, key .. "." .. i)
        end
      end
    end)
    if hint then
      c:space(c.sp.xs)
      c:text(node.id .. ":hint", hint, "data", false)
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local item = p:add(node, b.x, b.y, b.w, b.h)
    text_ops(item.ops, p:lines(node.id .. ":label"), "label", false)
    for i, ch in ipairs(B.slots(p.env, node, "input")) do
      if ch.slot then p:slot(ch.slot, key) else p:node(ch, key .. "." .. i) end
    end
    text_ops(item.ops, p:lines(node.id .. ":hint"), "data", false)
  end,
}

local function text_rows(node)
  local rows = tonumber(node.props.rows) or 3
  if rows ~= rows then rows = 3 end
  return clamp(floor(rows), 1, T.limits.text_rows)
end

--- A box to write in: a hand frame with faint guide lines inside, like a
--- writing panel on a paper form.
H.TextArea = {
  declare = function(c, node)
    local l = c:lh("prose")
    local pad = c.sp.s
    local rows = text_rows(node)
    c:open(node.id, { dir = "col", pad = pad, w = fill(c), h = { "fit", rows * l + 2 * pad } })
    local value = filled(node.value)
    if value then
      c:text(node.id .. ":v", value, "prose", false)
    elseif str(node.props.placeholder) then
      c:text(node.id .. ":ph", str(node.props.placeholder), "prose", false)
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local l = p:lh("prose")
    local pad = p.sp.s
    local ops = {}
    local rows = max(text_rows(node), floor((b.h - 2 * pad) / l + 0.5))
    for r = 1, rows - 1 do
      local gy = b.y + pad + r * l
      ops[#ops + 1] = { op = "stroke", pts = { b.x + pad, gy, b.x + b.w - pad, gy }, pen = 1, color = "grey",
        dash = true, taper = false }
    end
    if filled(node.value) then
      text_ops(ops, p:lines(node.id .. ":v"), "prose", false)
    else
      text_ops(ops, p:lines(node.id .. ":ph"), "prose", false, "grey")
    end
    local s = seed(key, "frame")
    strokes(ops, hand.sketch(b.x, b.y, b.w, b.h, T.radius.s, T.style("frame"), s), T.pen.medium, s)
    p:add(node, b.x, b.y, b.w, b.h, ops, "write")
  end,
  intrinsic = function(c) return floor(560 * (c.env.scale or 1)) end,
}

--- A hand-drawn scale with a tick per step and an inked knob at the value
--- (a measured leaf: its height follows from its width).
local function slider(page, node, x, y, w, key)
  local mn, mx = number(node.props.min, 0), number(node.props.max, 100)
  if mx <= mn then mx = mn + 1 end
  local step = number(node.props.step, 1)
  if step <= 0 then step = 1 end
  local v = node.value
  if js.is_array(v) then v = v[1] end
  if type(v) ~= "number" or v ~= v then
    local d = node.props.defaultValue
    v = js.is_array(d) and number(d[1]) or mn
  end
  v = max(mn, min(mx, v))
  local ops, h = {}, 0
  local label = filled(node.props.label)
  if label then
    local l = page.env.line_height("label")
    text_line(ops, label, x, y, "label")
    h = l + page.sp.xs
  end
  local dl = page.env.line_height("data")
  local sw = min(w, 760)
  local k = 18
  local x0, x1 = x + k, x + sw - k
  local ty = y + h + k
  local st = seed(key, "track")
  strokes(ops, hand.line(x0, ty, x1, ty, T.style("rule"), st), T.pen.medium, st)
  local n = (mx - mn) / step
  if n > 0 and n <= T.limits.slider_ticks then
    for i = 0, n do
      local tx = x0 + (x1 - x0) * i / n
      local s = seed(key, "tick", i)
      strokes(ops, hand.line(tx, ty - 10, tx, ty + 10, T.style("rule"), s), T.pen.fine, s)
      centred(page, ops, js.to_string(mn + i * step), tx, ty + k, "data")
    end
  end
  local kx = clamp(x0 + (x1 - x0) * (v - mn) / (mx - mn), x0, x1)
  ink_dot(ops, kx - k, ty - k, k, seed(key, "knob"))
  h = ty - y + k + dl
  local item = page:add(node, x, y, sw, h, ops, "slide")
  -- The scale as drawn, so the host moves the knob on the same scale.
  item.min, item.max, item.step, item.value = mn, mx, step, v
  return h
end

H.Slider = {
  declare = function(c, node, key) return c:measured(node, key, slider, { w = fill(c) }) end,
  paint = function(p, node, key) p:measured(node, key, slider) end,
  intrinsic = function() return 760 end,
}

--- Options with a hand circle each; the chosen one gets an inked dot and
--- its label circled, the mark for "chosen".
local function radio_geom(l, sp)
  local r = l * 0.28
  return r, 2 * r + sp.m + sp.s * 1.4
end

H.RadioGroup = {
  declare = function(c, node)
    local l = c:lh("label")
    local _, tx = radio_geom(l, c.sp)
    c:open(node.id, { dir = "col", gap = c.sp.s, w = fill(c), h = c:h() })
    for _, it in ipairs(node.children) do
      if it.type == "RadioItem" then
        c:open(it.id, { dir = "row", w = { "grow" } })
        c:space(tx, true)
        c:open(nil, { dir = "col", w = { "grow" } })
        c:text(it.id .. ":label", str(it.props.label) or "", "label", false, { pad = { 0, 0, c.sp.s, 0 } })
        local desc = filled(it.props.description)
        if desc then c:text(it.id .. ":desc", desc, "data", false) end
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
    local value = str(node.value) or str(node.props.defaultValue)
    p:add(node, b.x, b.y, b.w, b.h)
    local l = p:lh("label")
    local r = radio_geom(l, p.sp)
    for i, it in ipairs(node.children) do
      local rb = p:box(it.id)
      if it.type == "RadioItem" and rb then
        local ops = {}
        local cx, cy = rb.x + r + 4, rb.y + l / 2
        ring(ops, cx, cy, r, r, seed(key, "radio", i))
        local lines = p:lines(it.id .. ":label")
        text_ops(ops, lines, "label", false)
        if value ~= nil and str(it.props.value) == value and lines[1] then
          local q = r * 0.55
          ink_dot(ops, cx - q, cy - q, q, seed(key, "dot", i))
          local t1 = lines[1]
          local tw = p.env.text_width(t1.text, "label")
          ring(ops, t1.x + tw / 2, t1.y + l / 2, tw / 2 + p.sp.s * 1.3, l / 2 + p.sp.s * 0.55, seed(key, "chosen", i))
        end
        text_ops(ops, p:lines(it.id .. ":desc"), "data", false)
        local row = p:add(it, rb.x, rb.y, rb.w, rb.h, ops, "choose")
        row.target, row.value = node.id, str(it.props.value)
      end
    end
  end,
  intrinsic = function(c, node)
    local _, tx = radio_geom(c:lh("label"), c.sp)
    local m = 0
    for _, it in ipairs(node.children) do
      if it.type == "RadioItem" then
        m = max(m, c:text_width(str(it.props.label), "label") + c.sp.s, c:text_width(filled(it.props.description), "data"))
      end
    end
    return tx + m
  end,
}

--- Check boxes drawn by hand; a checked one gets a tick that overshoots.
H.CheckBoxGroup = {
  declare = function(c, node)
    local s = c:lh("label") * 0.62
    c:open(node.id, { dir = "col", gap = c.sp.xs, w = fill(c), h = c:h() })
    for _, it in ipairs(node.children) do
      if it.type == "CheckBoxItem" or it.type == "SwitchItem" then
        c:open(it.id, { dir = "row", w = { "grow" } })
        c:space(s + c.sp.m, true)
        c:text(it.id .. ":label", str(it.props.label) or "", "label", false)
        c:close()
      end
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local value = node.value
    p:add(node, b.x, b.y, b.w, b.h)
    local l = p:lh("label")
    for i, it in ipairs(node.children) do
      local rb = p:box(it.id)
      if (it.type == "CheckBoxItem" or it.type == "SwitchItem") and rb then
        local ops = {}
        local s = l * 0.62
        local by = rb.y + (l - s) / 2
        local sb = seed(key, "box", i)
        strokes(ops, hand.sketch(rb.x + 4, by, s, s, 6, T.style("frame"), sb), T.pen.medium, sb)
        local name = str(it.props.name)
        local checked
        if js.is_object(value) and name then checked = js.get(value, name) == true end
        if checked == nil then checked = it.props.defaultChecked == true end
        if checked then
          local st = seed(key, "tick", i)
          strokes(ops, hand.tick(rb.x + 4 + s * 0.1, by - s * 0.15, s * 1.05, T.style("mark"), st), T.pen.bold, st)
        end
        text_ops(ops, p:lines(it.id .. ":label"), "label", false)
        local row = p:add(it, rb.x, rb.y, rb.w, rb.h, ops, "toggle")
        row.target, row.name = node.id, name
      end
    end
  end,
  intrinsic = function(c, node)
    local m = 0
    for _, it in ipairs(node.children) do m = max(m, c:text_width(str(it.props.label), "label")) end
    return c:lh("label") * 0.62 + c.sp.m + m
  end,
}
H.SwitchGroup = H.CheckBoxGroup

H.Label = {
  declare = function(c, node)
    local text = filled(node.props.text)
    if not text then return false end
    c:open(node.id, { dir = "col", w = c:w(), h = c:h() })
    c:text(node.id .. ":t", text, "label", false)
    c:close()
    return true
  end,
  paint = function(p, node)
    local b = p:box(node.id)
    if not b then return end
    local ops = {}
    text_ops(ops, p:lines(node.id .. ":t"), "label", false)
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node) return c:text_width(filled(node.props.text), "label") end,
}

--- A choice from a list, on paper: the options as words in a row (wrapping
--- onto new lines), the chosen one circled. Tapping a word chooses it.
local function select_items(node)
  local out = {}
  for i, it in ipairs(node.children) do
    if it.type == "SelectItem" then out[#out + 1] = { i = i, node = it, label = str(it.props.label) or str(it.props.value) or "" } end
  end
  return out
end

H.Select = {
  declare = function(c, node)
    local items = select_items(node)
    local pad, xs = c.sp.s, c.sp.xs
    c:open(node.id, { dir = "col", w = fill(c), h = c:h() })
    if #items == 0 then
      c:text(node.id .. ":ph", str(node.props.placeholder) or " ", "label", false)
    else
      local avail = c:width_of(node.id, c.avail)
      local widths = {}
      for k, it in ipairs(items) do widths[k] = c:text_width(it.label, "label") + 2 * pad end
      for _, r in ipairs(B.wrap_rows(widths, avail, c.sp.m)) do
        c:open(nil, { dir = "row", gap = c.sp.m })
        for _, k in ipairs(r) do
          local it = items[k].node
          c:open(it.id, { dir = "row", pad = { pad, xs, pad, xs }, w = { "fit" } })
          c:text(it.id .. ":t", items[k].label ~= "" and items[k].label or " ", "label", false,
            { w = { "fit" }, wrap = "none" })
          c:close()
        end
        c:close()
      end
      if str(node.value) == nil and str(node.props.placeholder) then
        c:text(node.id .. ":hint", str(node.props.placeholder), "data", false)
      end
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local value = str(node.value)
    local item = p:add(node, b.x, b.y, b.w, b.h)
    local items = select_items(node)
    if #items == 0 then
      text_ops(item.ops, p:lines(node.id .. ":ph"), "label", false, "grey")
      return
    end
    local l = p:lh("label")
    local pad, xs = p.sp.s, p.sp.xs
    for _, e in ipairs(items) do
      local it = e.node
      local cb = p:box(it.id)
      if cb then
        local ops = {}
        if e.label ~= "" then text_ops(ops, p:lines(it.id .. ":t"), "label", false) end
        if value ~= nil and str(it.props.value) == value then
          local tw = p.env.text_width(e.label, "label")
          ring(ops, cb.x + pad + tw / 2, cb.y + xs + l / 2, tw / 2 + pad, l / 2 + xs, seed(key, "chosen", e.i))
        end
        local row = p:add(it, cb.x, cb.y, cb.w, cb.h, ops, "choose")
        row.target, row.value = node.id, str(it.props.value)
      end
    end
    text_ops(item.ops, p:lines(node.id .. ":hint"), "data", false, "grey")
  end,
  intrinsic = function(c, node)
    local w = 0
    for k, it in ipairs(select_items(node)) do
      w = w + c:text_width(it.label, "label") + 2 * c.sp.s + (k > 1 and c.sp.m or 0)
    end
    return w
  end,
}

--- A line to write a date on, with the expected order in grey (a measured
--- leaf).
local function date_picker(page, node, x, y, w, key)
  local l = page.env.line_height("prose")
  local ops = {}
  local v = node.value
  local shown
  if type(v) == "string" and v ~= "" then
    shown = v
  elseif js.is_object(v) then
    local from, to = str(js.get(v, "from")), str(js.get(v, "to"))
    if from or to then shown = (from or "?") .. "  to  " .. (to or "?") end
  end
  local lw = min(w, 560)
  if shown then
    text_line(ops, shown, x + page.sp.s, y, "prose")
  else
    local hint = node.props.mode == "range" and "day / month  to  day / month" or "day / month / year"
    text_line(ops, hint, x + page.sp.s, y, "prose")
    grey(ops)
  end
  local s = seed(key, "rule")
  strokes(ops, hand.line(x, y + l, x + lw, y + l, T.style("rule"), s), T.pen.medium, s)
  page:add(node, x, y, lw, l + T.pen.medium, ops, "write")
  return l + T.pen.medium
end

H.DatePicker = {
  declare = function(c, node, key) return c:measured(node, key, date_picker, { w = fill(c) }) end,
  paint = function(p, node, key) p:measured(node, key, date_picker) end,
  intrinsic = function() return 560 end,
}

return H
