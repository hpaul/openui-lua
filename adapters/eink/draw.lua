--[[
Drawing helpers shared by the e-ink component modules (adapters/eink/
components/). They turn text and hand shapes (eink.hand) into the ops of a
page item; adapters/eink/layout.lua describes items and ops.

Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")

--- A prop as text: strings as they are, numbers and booleans as JavaScript
--- writes them, nil for anything else.
local function str(v)
  if v == nil then return nil end
  local k = js.kind(v)
  if k == "string" then return v end
  if k == "number" or k == "boolean" then return js.to_string(v) end
  return nil
end

--- A prop as text to show, or nil when it is missing or empty.
local function filled(v)
  local s = str(v)
  if s ~= "" then return s end
  return nil
end

--- A prop as a finite number, or `default` when it is not one.
local function number(v, default)
  local n = tonumber(v)
  if js.is_finite(n) then return n end
  return default
end

--- `v` kept from `lo` to `hi`; `lo` when it is not a number. Plain
--- comparisons, because math.min and math.max treat NaN differently in
--- LuaJIT and Lua 5.4+.
local function clamp(v, lo, hi)
  if not (v >= lo) then return lo end
  if v > hi then return hi end
  return v
end

--- An array prop as a list of texts ("" for items that are not text).
local function strings(v)
  local out = {}
  if js.is_array(v) then
    for i, x in ipairs(v) do out[i] = str(x) or "" end
  end
  return out
end

--- Greedy word wrap; keeps the model's own line breaks.
local function wrap(env, text, role, w, bold)
  local lines = {}
  for para in (text .. "\n"):gmatch("(.-)\n") do
    local cur
    for word in para:gmatch("%S+") do
      local try = cur and (cur .. " " .. word) or word
      if cur and env.text_width(try, role, bold) > w then
        lines[#lines + 1] = cur
        cur = word
      else
        cur = try
      end
    end
    lines[#lines + 1] = cur or ""
  end
  return lines
end

--- The seed of a shape: from the statement key, the shape's role and an
--- index, never from its position. The index is written as JavaScript writes
--- numbers, so 3.0 and 3 give one seed in every Lua.
local function seed(key, role, i)
  return hand.seed(key .. "/" .. role .. "/" .. js.to_string(i or 0))
end

--- Stroke ops for the polylines of one hand shape. `s`, the shape's seed
--- (optional), gives each stroke a fixed pen-pressure phase, so a shape
--- that moves keeps its line widths (plan §3.7, D13; hosts/koreader/
--- paint.lua uses op.phase when it is there).
local function strokes(ops, polylines, pen, s)
  for i, pts in ipairs(polylines) do
    local op = { op = "stroke", pts = pts, pen = pen }
    -- Whole numbers until the last division: a float % differs in its last
    -- bits between LuaJIT and Lua 5.x, and the digest must not.
    if s then op.phase = ((s + (i - 1) * 9000) % 62832) / 10000 end
    ops[#ops + 1] = op
  end
end

local function text_lines(ops, lines, x, y, lh, role, bold)
  for i, line in ipairs(lines) do
    ops[#ops + 1] = { op = "text", text = line, x = x, y = y + (i - 1) * lh, role = role, bold = bold }
  end
end

--- Text ops for laid-out lines ({ text, x, y }, as box.lua's p:lines gives
--- them); `color` is optional ("grey", "paper").
local function text_ops(ops, lines, role, bold, color)
  for _, l in ipairs(lines) do
    ops[#ops + 1] = { op = "text", text = l.text, x = l.x, y = l.y, role = role, bold = bold, color = color }
  end
end

--- One line of text.
local function text_line(ops, text, x, y, role, bold)
  ops[#ops + 1] = { op = "text", text = text, x = x, y = y, role = role, bold = bold }
end

--- One line of text centred on `cx`.
local function centred(page, ops, text, cx, y, role, bold)
  text_line(ops, text, cx - page.env.text_width(text, role, bold) / 2, y, role, bold)
end

local function lh(page, role) return page.env.line_height(role) end

--- Greys the text just added.
local function grey(ops) ops[#ops].color = "grey" end

--- A hand loop round something, centred on (cx, cy), with half-sizes rx, ry.
local function ring(ops, cx, cy, rx, ry, s)
  strokes(ops, hand.ellipse(cx, cy, rx, ry, T.style("mark"), s), T.pen.medium, s)
end

--- An inked dot of radius `r` in the square at (x, y).
local function ink_dot(ops, x, y, r, s)
  ops[#ops + 1] = { op = "fill", pts = hand.blob(x, y, 2 * r, 2 * r, r, T.style("mark"), s)[1] }
end

return {
  str = str,
  filled = filled,
  number = number,
  clamp = clamp,
  strings = strings,
  wrap = wrap,
  seed = seed,
  strokes = strokes,
  text_lines = text_lines,
  text_ops = text_ops,
  text_line = text_line,
  centred = centred,
  lh = lh,
  grey = grey,
  ring = ring,
  ink_dot = ink_dot,
}
