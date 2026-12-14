--[[
FROZEN copy of the v1 handlers for adapters/eink/layout_v1.lua (parity test only,
deleted with it).

Text and status components of the e-ink layout: Text, TextContent, CardHeader,
Callout, TextCallout, CodeBlock, MarkDownRenderer, Separator, Tag and
TagBlock.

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
local text_lines, text_line, lh, grey, ring = D.text_lines, D.text_line, D.lh, D.grey, ring_v1
local ink_dot = D.ink_dot

local H = {}

--- While streaming, a text still being written shows whole lines only:
--- its last line may be cut mid-word, so it waits for the next one.
local function settled(page, node, lines)
  if page.env.whole and node.pending and #lines > 0 then lines[#lines] = nil end
  return lines
end

--- The pen line under the first line of a heading.
local function underline_heading(page, ops, line, x, y, l, key)
  local uw = page.env.text_width(line, "heading", true)
  local uy = y + l * 0.98
  strokes(ops, hand.line(x - 4, uy, x + uw + 8, uy, T.style("mark"), seed(key, "underline")), T.pen.bold)
end

function H.Text(page, node, x, y, w, key)
  local text = filled(node.props.text)
  if not text then return 0 end
  local heading = node.props.variant == "heading"
  local role = heading and "heading" or "prose"
  local l = lh(page, role)
  local lines = settled(page, node, wrap(page.env, text, role, w, heading))
  if #lines == 0 then return 0 end
  local ops = {}
  text_lines(ops, lines, x, y, l, role, heading)
  local h = #lines * l
  if heading then
    underline_heading(page, ops, lines[1], x, y, l, key)
    h = h + page.sp.xs
  end
  page:add(node, x, y, w, h, ops)
  return h
end

local TAG_MARK = {
  green = "tick", success = "tick",
  red = "cross", danger = "cross", error = "cross",
  yellow = "bang", orange = "bang", warning = "bang",
}

--- A meaning mark (tick, cross or exclamation) in a square of side `s`.
local function mark_shape(kind, x, y, s, key)
  local style = T.style("mark")
  if kind == "tick" then return hand.tick(x, y, s, style, seed(key, "mark")) end
  if kind == "cross" then return hand.cross(x, y, s, style, seed(key, "mark")) end
  return hand.bang(x, y, s, style, seed(key, "mark"))
end

--- A word circled by hand, with an optional mark after it. Returns the
--- width and height it takes.
local function tag_shape(page, ops, text, mark, x, y, key)
  local l = lh(page, "label")
  local tw = page.env.text_width(text, "label")
  local px, py = page.sp.s * 1.3, page.sp.s * 0.6
  local ew, eh = tw + 2 * px, l + 2 * py
  text_line(ops, text, x + px, y + py, "label")
  ring(ops, x + ew / 2, y + eh / 2, ew / 2, eh / 2, seed(key, "ring"))
  local total = ew
  if mark then
    local s = l * 0.6
    strokes(ops, mark_shape(mark, x + ew + page.sp.xs, y + (eh - s) / 2, s, key), T.pen.bold)
    total = ew + page.sp.xs + s * 1.2
  end
  return total, eh
end

function H.Tag(page, node, x, y, w, key)
  local text = str(node.props.text) or str(node.props.label) or ""
  if text == "" then return 0 end
  local ops = {}
  local mark = TAG_MARK[str(node.props.variant) or str(node.props.color) or ""]
  local tw, th = tag_shape(page, ops, text, mark, x, y, key)
  page:add(node, x, y, tw, th, ops)
  return th
end

function H.CardHeader(page, node, x, y, w, key)
  local ops, h = {}, 0
  local title = filled(node.props.title)
  if title then
    local l = lh(page, "heading")
    local lines = wrap(page.env, title, "heading", w, true)
    text_lines(ops, lines, x, y, l, "heading", true)
    underline_heading(page, ops, lines[1], x, y, l, key)
    h = #lines * l + page.sp.xs
  end
  local sub = filled(node.props.subtitle)
  if sub then
    local l = lh(page, "data")
    local lines = wrap(page.env, sub, "data", w)
    text_lines(ops, lines, x, y + h, l, "data")
    h = h + #lines * l
  end
  if h == 0 then return 0 end
  page:add(node, x, y, w, h, ops)
  return h
end

local SIZE_ROLE = { small = "data", ["small-heavy"] = "data", large = "heading", ["large-heavy"] = "heading" }

function H.TextContent(page, node, x, y, w, key)
  local text = str(node.props.text) or ""
  if text == "" then return 0 end
  local size = str(node.props.size) or "default"
  local role = SIZE_ROLE[size] or "prose"
  local bold = size:find("heavy", 1, true) ~= nil
  local l = lh(page, role)
  local lines = settled(page, node, wrap(page.env, text, role, w, bold))
  if #lines == 0 then return 0 end
  local ops = {}
  text_lines(ops, lines, x, y, l, role, bold)
  page:add(node, x, y, w, #lines * l, ops)
  return #lines * l
end

local CALLOUT_MARK = { success = "tick", warning = "bang", error = "cross", danger = "cross" }

--- Callout and TextCallout: a pen bar down the left, a bold title with the
--- variant's mark, the text under it. No box.
local function callout(page, node, x, y, w, key)
  local cx, cw = x + page.sp.m, w - page.sp.m
  local ops, h = {}, 0
  local title = filled(node.props.title)
  if title then
    local l = lh(page, "label")
    local lines = wrap(page.env, title, "label", cw - l, true)
    text_lines(ops, lines, cx, y, l, "label", true)
    local mark = CALLOUT_MARK[str(node.props.variant) or ""]
    if mark then
      local s = l * 0.55
      local mx = cx + page.env.text_width(lines[#lines], "label", true) + page.sp.s
      strokes(ops, mark_shape(mark, mx, y + (#lines - 1) * l + (l - s) / 2, s, key), T.pen.bold)
    end
    h = #lines * l
  end
  local desc = filled(node.props.description)
  if desc then
    local l = lh(page, "prose")
    local lines = settled(page, node, wrap(page.env, desc, "prose", cw))
    text_lines(ops, lines, cx, y + h, l, "prose")
    h = h + #lines * l
  end
  if h == 0 then return 0 end
  strokes(ops, hand.line(x + 6, y + 4, x + 6, y + h - 4, T.style("mark"), seed(key, "bar")), T.pen.bold)
  page:add(node, x, y, w, h, ops)
  return h
end
H.Callout = callout
H.TextCallout = callout

--- Words circled by hand, flowing onto new lines as needed.
function H.TagBlock(page, node, x, y, w, key)
  local tags = node.props.tags
  if not js.is_array(tags) or #tags == 0 then return 0 end
  local ops = {}
  local cx, cy, rowh = x, y, 0
  for i, t in ipairs(tags) do
    local text = filled(t)
    if text then
      local probe = page.env.text_width(text, "label") + 2 * page.sp.s
      if cx > x and cx + probe > x + w then
        cx, cy = x, cy + rowh + page.sp.xs
      end
      local tw, th = tag_shape(page, ops, text, nil, cx, cy, key .. "/" .. i)
      cx, rowh = cx + tw + page.sp.s, math.max(rowh, th)
    end
  end
  local h = cy - y + rowh
  page:add(node, x, y, w, h, ops)
  return h
end

function H.Separator(page, node, x, y, w, key)
  local ops = {}
  strokes(ops, hand.line(x, y + page.sp.xs, x + w, y + page.sp.xs, T.style("rule"), seed(key, "line")), T.pen.fine)
  page:add(node, x, y, w, 2 * page.sp.xs, ops)
  return 2 * page.sp.xs
end

--- Code stays exact: a print monospace font in a fine hand frame, the
--- language in small print at the top right. Long lines wrap by character.
function H.CodeBlock(page, node, x, y, w, key)
  local code = filled(node.props.codeString)
  if not code then return 0 end
  local pad = page.sp.s
  local l = lh(page, "code")
  local cw = w - 2 * pad
  local lines = {}
  for raw in (code .. "\n"):gmatch("(.-)\n") do
    local line = raw:gsub("\t", "  ")
    if page.env.text_width(line, "code") <= cw or #line < 2 then
      lines[#lines + 1] = line
    else
      local cut = line
      while #cut > 0 do
        local n = #cut
        while n > 1 and page.env.text_width(cut:sub(1, n), "code") > cw do n = n - 1 end
        -- Do not cut inside a UTF-8 character.
        while n < #cut and n > 1 and cut:byte(n + 1) and cut:byte(n + 1) >= 128 and cut:byte(n + 1) < 192 do n = n - 1 end
        lines[#lines + 1] = cut:sub(1, n)
        cut = cut:sub(n + 1)
      end
    end
  end
  lines = settled(page, node, lines)
  local ops = {}
  text_lines(ops, lines, x + pad, y + pad, l, "code")
  local h = #lines * l + 2 * pad
  local lang = filled(node.props.language)
  if lang then
    local lw = page.env.text_width(lang, "data")
    text_line(ops, lang, x + w - pad - lw, y + pad / 4, "data")
    grey(ops)
  end
  strokes(ops, hand.sketch(x, y, w, h, T.radius.s, T.style("rule"), seed(key, "frame")), T.pen.fine)
  page:add(node, x, y, w, h, ops)
  return h
end

--- Markdown, the part a page needs: headings, lists, quotes, code fences
--- and paragraphs. Inline marks (**bold**, `code`, [links](url)) are
--- written as plain words.
local function plain(text)
  text = text:gsub("%[([^%]]*)%]%(([^%)]*)%)", "%1")
  text = text:gsub("%*%*(.-)%*%*", "%1"):gsub("__(.-)__", "%1")
  text = text:gsub("`([^`]*)`", "%1")
  text = text:gsub("%f[%w%*]%*([^%*]+)%*", "%1")
  return text
end

function H.MarkDownRenderer(page, node, x, y, w, key)
  local md = filled(node.props.textMarkdown)
  if not md then return 0 end
  local ops = {}
  local h = 0
  local para = {}
  local in_code = false
  local function flush_para()
    if #para == 0 then return end
    local l = lh(page, "prose")
    local lines = wrap(page.env, plain(table.concat(para, " ")), "prose", w)
    text_lines(ops, lines, x, y + h, l, "prose")
    h = h + #lines * l + page.sp.xs
    para = {}
  end
  local src = {}
  for line in (md .. "\n"):gmatch("(.-)\n") do src[#src + 1] = line end
  if page.env.whole and node.pending then src[#src] = nil end
  for li, line in ipairs(src) do
    if line:match("^%s*```") then
      flush_para()
      in_code = not in_code
    elseif in_code then
      local l = lh(page, "code")
      text_line(ops, line, x + page.sp.s, y + h, "code")
      h = h + l
    elseif line:match("^%s*$") then
      flush_para()
    else
      local hashes, title = line:match("^(#+)%s+(.*)$")
      local bullet = line:match("^%s*[-*+]%s+(.*)$")
      local num, ntext = line:match("^%s*(%d+)[.)]%s+(.*)$")
      local quote = line:match("^%s*>%s?(.*)$")
      if hashes then
        flush_para()
        local role = #hashes <= 1 and "heading" or "label"
        local l = lh(page, role)
        local lines = wrap(page.env, plain(title), role, w, true)
        text_lines(ops, lines, x, y + h, l, role, true)
        h = h + #lines * l + page.sp.xs
      elseif bullet or num then
        flush_para()
        local l = lh(page, "prose")
        local mark = num and (num .. ".") or nil
        if mark then
          text_line(ops, mark, x, y + h, "prose")
        else
          local q = l * 0.1
          ink_dot(ops, x + 6, y + h + l / 2 - q, q, seed(key, "dot", li))
        end
        local lines = wrap(page.env, plain(bullet or ntext), "prose", w - page.sp.m)
        text_lines(ops, lines, x + page.sp.m, y + h, l, "prose")
        h = h + #lines * l
      elseif quote then
        flush_para()
        local l = lh(page, "prose")
        local lines = wrap(page.env, plain(quote), "prose", w - page.sp.m)
        text_lines(ops, lines, x + page.sp.m, y + h, l, "prose")
        strokes(ops, hand.line(x + 6, y + h + 4, x + 6, y + h + #lines * l - 4, T.style("mark"), seed(key, "quote", li)),
          T.pen.medium)
        h = h + #lines * l + page.sp.xs
      else
        para[#para + 1] = line
      end
    end
  end
  flush_para()
  if h == 0 then return 0 end
  h = h - page.sp.xs
  page:add(node, x, y, w, h, ops)
  return h
end

return H
