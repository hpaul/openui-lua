--[[
FROZEN copy of the v1 handlers for adapters/eink/layout_v1.lua (parity test only,
deleted with it).

Form components of the e-ink layout: Form, FormControl, Label, Input,
TextArea, Select, DatePicker, Slider, RadioGroup, CheckBoxGroup,
SwitchGroup, Button and Buttons.

Each handler is function(page, node, x, y, w, key) -> height; see
adapters/eink/layout.lua for the page, its items and the streaming rules.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

-- v1 drew rings without a pen phase (eink.draw's ring has one now).
local function ring_v1(ops, cx, cy, rx, ry, s)
  D.strokes(ops, hand.ellipse(cx, cy, rx, ry, T.style("mark"), s), T.pen.medium)
end

local str, filled, wrap, seed, strokes = D.str, D.filled, D.wrap, D.seed, D.strokes
local text_lines, text_line, centred, lh, grey = D.text_lines, D.text_line, D.centred, D.lh, D.grey
local ring, ink_dot, number, clamp = ring_v1, D.ink_dot, D.number, D.clamp

local H = {}

function H.Form(page, node, x, y, w, key)
  local item = page:add(node, x, y, w, 0)
  local gap = page.sp.m
  local h = 0
  local later = {}
  for i, c in ipairs(node.children) do
    if c.type == "Buttons" or c.type == "Button" then
      later[#later + 1] = i
    else
      local ch = page:place(c, x, y + h, w, key .. "." .. i)
      if ch > 0 then h = h + ch + gap end
    end
  end
  for _, i in ipairs(later) do
    local ch = page:place(node.children[i], x, y + h, w, key .. "." .. i)
    if ch > 0 then h = h + ch + gap end
  end
  h = h > 0 and h - gap or 0
  page:finish(item, h)
  return h
end

function H.Input(page, node, x, y, w, key)
  local in_control = node.parent and node.parent.type == "FormControl"
  local label = ""
  if not in_control then
    label = str(node.props.label) or str(node.props.placeholder) or str(node.props.name) or ""
  end
  local ops = {}
  local h = 0
  if label ~= "" then
    text_line(ops, label, x, y, "label")
    h = lh(page, "label") + page.sp.xs
  end
  local value = filled(node.value)
  if value then
    text_line(ops, value, x + page.sp.s, y + h, "prose")
  elseif in_control and str(node.props.placeholder) then
    text_line(ops, str(node.props.placeholder), x + page.sp.s, y + h, "prose")
    grey(ops)
  end
  h = h + lh(page, "prose")
  strokes(ops, hand.line(x, y + h, x + w, y + h, T.style("rule"), seed(key, "rule")), T.pen.medium)
  h = h + T.pen.medium
  page:add(node, x, y, w, h, ops, "write")
  return h
end

function H.Button(page, node, x, y, w, key)
  local label = str(node.props.label) or str(node.props.text) or "Button"
  local l = lh(page, "label")
  local tw = page.env.text_width(label, "label", true)
  local px, py = page.sp.m, page.sp.s * 0.75
  local bw, bh = tw + 2 * px, l + 2 * py
  local ops = {}
  local primary = node.props.variant == "primary"
  local style = T.style("frame")
  if node.props.variant == "tertiary" then
    text_line(ops, label, x, y + py, "label", true)
    strokes(ops, hand.line(x, y + py + l, x + tw, y + py + l, T.style("mark"), seed(key, "underline")), T.pen.medium)
    page:add(node, x, y, tw, bh, ops, "press")
    return bh
  elseif primary then
    -- An inked button: a filled hand shape with the label in paper colour.
    ops[#ops + 1] = { op = "fill", pts = hand.blob(x, y, bw, bh, T.radius.s, style, seed(key, "fill"))[1] }
    text_line(ops, label, x + px, y + py, "label", true)
    ops[#ops].color = "paper"
  else
    strokes(ops, hand.sketch(x, y, bw, bh, T.radius.s, style, seed(key, "frame")), T.pen.medium)
    text_line(ops, label, x + px, y + py, "label", true)
  end
  page:add(node, x, y, bw, bh, ops, "press")
  return bh
end

function H.FormControl(page, node, x, y, w, key)
  local item = page:add(node, x, y, w, 0)
  local h = 0
  local label = filled(node.props.label)
  if label then
    local l = lh(page, "label")
    local lines = wrap(page.env, label, "label", w)
    text_lines(item.ops, lines, x, y, l, "label")
    h = #lines * l + page.sp.xs
  end
  for i, c in ipairs(page:slots(node, "input")) do
    local ch
    if c.slot then
      ch = page:placeholder("await:" .. c.slot.name, x, y + h, w, lh(page, "prose") + page.sp.s,
        key .. "~" .. c.slot.name)
    else
      ch = page:place(c, x, y + h, w, key .. "." .. i)
    end
    if ch > 0 then h = h + ch end
  end
  local hint = filled(node.props.hint)
  if hint then
    local l = lh(page, "data")
    local lines = wrap(page.env, hint, "data", w)
    text_lines(item.ops, lines, x, y + h + page.sp.xs, l, "data")
    h = h + page.sp.xs + #lines * l
  end
  page:finish(item, h)
  return h
end

--- A box to write in: a hand frame with faint guide lines inside, like a
--- writing panel on a paper form.
function H.TextArea(page, node, x, y, w, key)
  local l = lh(page, "prose")
  local pad = page.sp.s
  local ops = {}
  local rows = tonumber(node.props.rows) or 3
  if rows ~= rows then rows = 3 end
  rows = clamp(math.floor(rows), 1, T.limits.text_rows)
  local value = filled(node.value)
  local lines
  if value then
    lines = wrap(page.env, value, "prose", w - 2 * pad)
    rows = math.max(rows, #lines)
  end
  for r = 1, rows - 1 do
    local gy = y + pad + r * l
    ops[#ops + 1] = { op = "stroke", pts = { x + pad, gy, x + w - pad, gy }, pen = 1, color = "grey", dash = true,
      taper = false }
  end
  if lines then
    text_lines(ops, lines, x + pad, y + pad, l, "prose")
  elseif str(node.props.placeholder) then
    text_line(ops, str(node.props.placeholder), x + pad, y + pad, "prose")
    grey(ops)
  end
  local h = rows * l + 2 * pad
  strokes(ops, hand.sketch(x, y, w, h, T.radius.s, T.style("frame"), seed(key, "frame")), T.pen.medium)
  page:add(node, x, y, w, h, ops, "write")
  return h
end

--- A hand-drawn scale with a tick per step and an inked knob at the value.
function H.Slider(page, node, x, y, w, key)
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
  v = math.max(mn, math.min(mx, v))
  local ops, h = {}, 0
  local label = filled(node.props.label)
  if label then
    local l = lh(page, "label")
    text_line(ops, label, x, y, "label")
    h = l + page.sp.xs
  end
  local dl = lh(page, "data")
  local sw = math.min(w, 760)
  local k = 18
  local x0, x1 = x + k, x + sw - k
  local ty = y + h + k
  strokes(ops, hand.line(x0, ty, x1, ty, T.style("rule"), seed(key, "track")), T.pen.medium)
  local n = (mx - mn) / step
  if n > 0 and n <= T.limits.slider_ticks then
    for i = 0, n do
      local tx = x0 + (x1 - x0) * i / n
      strokes(ops, hand.line(tx, ty - 10, tx, ty + 10, T.style("rule"), seed(key, "tick", i)), T.pen.fine)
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

--- Options with a hand circle each; the chosen one gets an inked dot and
--- its label circled, the mark for "chosen".
function H.RadioGroup(page, node, x, y, w, key)
  local value = str(node.value) or str(node.props.defaultValue)
  local item = page:add(node, x, y, w, 0)
  local l, dl = lh(page, "label"), lh(page, "data")
  local h = 0
  for i, it in ipairs(node.children) do
    if it.type == "RadioItem" then
      local ops, iy = {}, y + h
      local r = l * 0.28
      local cx, cy = x + r + 4, iy + l / 2
      ring(ops, cx, cy, r, r, seed(key, "radio", i))
      local chosen = value ~= nil and str(it.props.value) == value
      local tx = x + 2 * r + page.sp.m + page.sp.s * 1.4
      local lines = wrap(page.env, str(it.props.label) or "", "label", w - (tx - x) - page.sp.s)
      text_lines(ops, lines, tx, iy, l, "label")
      if chosen then
        local q = r * 0.55
        ink_dot(ops, cx - q, cy - q, q, seed(key, "dot", i))
        local tw = page.env.text_width(lines[1], "label")
        ring(ops, tx + tw / 2, iy + l / 2, tw / 2 + page.sp.s * 1.3, l / 2 + page.sp.s * 0.55, seed(key, "chosen", i))
      end
      local ih = #lines * l
      local desc = filled(it.props.description)
      if desc then
        local dlines = wrap(page.env, desc, "data", w - (tx - x))
        text_lines(ops, dlines, tx, iy + ih, dl, "data")
        ih = ih + #dlines * dl
      end
      local row = page:add(it, x, iy, w, ih, ops, "choose")
      row.target, row.value = node.id, str(it.props.value)
      h = h + ih + page.sp.s
    end
  end
  h = h > 0 and h - page.sp.s or 0
  page:finish(item, h)
  return h
end

--- Check boxes drawn by hand; a checked one gets a tick that overshoots.
function H.CheckBoxGroup(page, node, x, y, w, key)
  local value = node.value
  local item = page:add(node, x, y, w, 0)
  local l = lh(page, "label")
  local h = 0
  for i, it in ipairs(node.children) do
    if it.type == "CheckBoxItem" or it.type == "SwitchItem" then
      local ops, iy = {}, y + h
      local s = l * 0.62
      local by = iy + (l - s) / 2
      strokes(ops, hand.sketch(x + 4, by, s, s, 6, T.style("frame"), seed(key, "box", i)), T.pen.medium)
      local name = str(it.props.name)
      local checked
      if js.is_object(value) and name then checked = js.get(value, name) == true end
      if checked == nil then checked = it.props.defaultChecked == true end
      if checked then
        strokes(ops, hand.tick(x + 4 + s * 0.1, by - s * 0.15, s * 1.05, T.style("mark"), seed(key, "tick", i)),
          T.pen.bold)
      end
      local tx = x + s + page.sp.m
      local lines = wrap(page.env, str(it.props.label) or "", "label", w - (tx - x))
      text_lines(ops, lines, tx, iy, l, "label")
      local ih = #lines * l
      local row = page:add(it, x, iy, w, ih, ops, "toggle")
      row.target, row.name = node.id, name
      h = h + ih + page.sp.xs
    end
  end
  h = h > 0 and h - page.sp.xs or 0
  page:finish(item, h)
  return h
end

function H.Buttons(page, node, x, y, w, key)
  local column_dir = node.props.direction == "column"
  local gap = page.sp.s
  local h, cx = 0, x
  for i, c in ipairs(node.children) do
    if column_dir then
      local ch = page:place(c, x, y + h, w, key .. "." .. i)
      if ch > 0 then h = h + ch + gap end
    else
      local ch = page:place(c, cx, y, w - (cx - x), key .. "." .. i)
      local b = page.boxes[c.id]
      if b then cx = cx + b.w + gap end
      h = math.max(h, ch)
    end
  end
  if column_dir and h > 0 then h = h - gap end
  return h
end

H.SwitchGroup = H.CheckBoxGroup

function H.Label(page, node, x, y, w, key)
  local text = filled(node.props.text)
  if not text then return 0 end
  local l = lh(page, "label")
  local lines = wrap(page.env, text, "label", w)
  local ops = {}
  text_lines(ops, lines, x, y, l, "label")
  page:add(node, x, y, w, #lines * l, ops)
  return #lines * l
end

--- A choice from a list, on paper: the options as words in a row, the
--- chosen one circled. Tapping a word chooses it.
function H.Select(page, node, x, y, w, key)
  local value = str(node.value)
  local item = page:add(node, x, y, w, 0)
  local l = lh(page, "label")
  local cx, cy = x, y
  local gap = page.sp.m
  local any = false
  for i, it in ipairs(node.children) do
    if it.type == "SelectItem" then
      any = true
      local label = str(it.props.label) or str(it.props.value) or ""
      local tw = page.env.text_width(label, "label")
      local pad = page.sp.s
      if cx > x and cx + tw + 2 * pad > x + w then cx, cy = x, cy + l + page.sp.s end
      local ops = {}
      text_line(ops, label, cx + pad, cy + page.sp.xs, "label")
      if value ~= nil and str(it.props.value) == value then
        ring(ops, cx + pad + tw / 2, cy + page.sp.xs + l / 2, tw / 2 + pad, l / 2 + page.sp.xs, seed(key, "chosen", i))
      end
      local row = page:add(it, cx, cy, tw + 2 * pad, l + 2 * page.sp.xs, ops, "choose")
      row.target, row.value = node.id, str(it.props.value)
      cx = cx + tw + 2 * pad + gap
    end
  end
  local h = cy - y + l + 2 * page.sp.xs
  if not any then
    local ph = str(node.props.placeholder) or ""
    text_line(item.ops, ph, x, y, "label")
    grey(item.ops)
    h = l
  elseif value == nil and str(node.props.placeholder) then
    -- Nothing chosen yet: say so under the options.
    local dl = lh(page, "data")
    text_line(item.ops, str(node.props.placeholder), x, y + h, "data")
    grey(item.ops)
    h = h + dl
  end
  page:finish(item, h)
  return h
end

--- A line to write a date on, with the expected order in grey.
function H.DatePicker(page, node, x, y, w, key)
  local l = lh(page, "prose")
  local ops = {}
  local v = node.value
  local shown
  if type(v) == "string" and v ~= "" then
    shown = v
  elseif js.is_object(v) then
    local from, to = str(js.get(v, "from")), str(js.get(v, "to"))
    if from or to then shown = (from or "?") .. "  to  " .. (to or "?") end
  end
  local lw = math.min(w, 560)
  if shown then
    text_line(ops, shown, x + page.sp.s, y, "prose")
  else
    local hint = node.props.mode == "range" and "day / month  to  day / month" or "day / month / year"
    text_line(ops, hint, x + page.sp.s, y, "prose")
    grey(ops)
  end
  strokes(ops, hand.line(x, y + l, x + lw, y + l, T.style("rule"), seed(key, "rule")), T.pen.medium)
  page:add(node, x, y, lw, l + T.pen.medium, ops, "write")
  return l + T.pen.medium
end

return H
