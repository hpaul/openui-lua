--[[
Text and status components of the e-ink layout: Text, TextContent, CardHeader,
Callout, TextCallout, CodeBlock, MarkDownRenderer, Separator, Tag and
TagBlock.

Each component is { declare = fn(c, node, key), paint = fn(p, node, key),
intrinsic = fn(c, node) }: Clay places and wraps (adapters/eink/box.lua),
the paint draws with the same hand shapes and seeds as before. See
adapters/eink/layout.lua for the page, its items and the streaming rules.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

local str, filled, seed, strokes = D.str, D.filled, D.seed, D.strokes
local text_line, grey, ring = D.text_line, D.grey, D.ring
local ink_dot = D.ink_dot
local max = math.max

local H = {}

--- While streaming, a text still being written shows whole lines only:
--- its last line may be cut mid-word, so it waits for the next one.
local function settled(p, node, lines)
  if p.env.whole and node.pending and #lines > 0 then lines[#lines] = nil end
  return lines
end

local function text_ops(ops, lines, role, bold)
  for _, l in ipairs(lines) do
    ops[#ops + 1] = { op = "text", text = l.text, x = l.x, y = l.y, role = role, bold = bold }
  end
end

local function lines_h(lines, l) return #lines * l end

--- The pen line under the first line of a heading.
local function underline_heading(p, ops, line, x, y, l, key)
  local uw = p.env.text_width(line, "heading", true, T.heading_hand)
  local uy = y + l * 0.98
  local s = seed(key, "underline")
  strokes(ops, hand.line(x - 4, uy, x + uw + 8, uy, T.style("mark"), s), T.pen.bold, s)
end

--- A node element holding texts one under another.
local function column(c, node)
  return c:open(node.id, { dir = "col", w = c:w(), h = c:h() })
end

H.Text = {
  declare = function(c, node)
    local text = filled(node.props.text)
    if not text then return false end
    local heading = node.props.variant == "heading"
    column(c, node)
    c:text(node.id .. ":t", text, heading and "heading" or "prose", heading)
    if heading then c:space(c.sp.xs) end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local heading = node.props.variant == "heading"
    local role = heading and "heading" or "prose"
    local lines = settled(p, node, p:lines(node.id .. ":t"))
    if #lines == 0 then return end
    local ops = {}
    text_ops(ops, lines, role, heading)
    if heading then underline_heading(p, ops, lines[1].text, lines[1].x, lines[1].y, p:lh(role), key) end
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    local heading = node.props.variant == "heading"
    return c:text_width(filled(node.props.text), heading and "heading" or "prose", heading)
  end,
}

local TAG_MARK = {
  green = "tick", success = "tick",
  red = "cross", danger = "cross", error = "cross",
  yellow = "bang", orange = "bang", warning = "bang",
}

--- A meaning mark (tick, cross or exclamation) in a square of side `s`.
local function mark_shape(ops, kind, x, y, s, key)
  local style = T.style("mark")
  local sd = seed(key, "mark")
  local polys
  if kind == "tick" then
    polys = hand.tick(x, y, s, style, sd)
  elseif kind == "cross" then
    polys = hand.cross(x, y, s, style, sd)
  else
    polys = hand.bang(x, y, s, style, sd)
  end
  strokes(ops, polys, T.pen.bold, sd)
end

--- The padding of a circled word.
local function ring_pad(sp) return sp.s * 1.3, sp.s * 0.6 end

--- Declares a circled word: a FIT element with the ring's padding.
local function chip(c, name, text)
  local px, py = ring_pad(c.sp)
  c:open(name, { dir = "row", pad = { px, py, px, py }, w = { "fit" } })
  c:text(name .. ":t", text, "label", false, { w = { "fit" }, wrap = "none" })
  c:close()
end

--- Paints a circled word declared by chip().
local function paint_chip(p, ops, name, key)
  local cb = p:box(name)
  if not cb then return nil end
  text_ops(ops, p:lines(name .. ":t"), "label", false)
  ring(ops, cb.x + cb.w / 2, cb.y + cb.h / 2, cb.w / 2, cb.h / 2, seed(key, "ring"))
  return cb
end

local function chip_width(c, text)
  local px = ring_pad(c.sp)
  return c:text_width(text, "label") + 2 * px
end

local function tag_text(node) return str(node.props.text) or str(node.props.label) or "" end
local function tag_mark(node) return TAG_MARK[str(node.props.variant) or str(node.props.color) or ""] end

H.Tag = {
  declare = function(c, node)
    local text = tag_text(node)
    if text == "" then return false end
    local l = c:lh("label")
    c:open(node.id, { dir = "row", gap = c.sp.xs, ay = "center", w = { "fit" } })
    chip(c, node.id .. ":c", text)
    if tag_mark(node) then c:leaf(node.id .. ":m", { w = { "fixed", l * 0.6 * 1.2 }, h = { "fixed", l * 0.6 } }) end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local ops = {}
    local cb = paint_chip(p, ops, node.id .. ":c", key)
    if not cb then return end
    local mark = tag_mark(node)
    if mark then
      local s = p:lh("label") * 0.6
      local mb = p:box(node.id .. ":m")
      mark_shape(ops, mark, mb.x, cb.y + (cb.h - s) / 2, s, key)
    end
    p:add(node, b.x, b.y, b.w, cb.h, ops)
  end,
  intrinsic = function(c, node)
    local w = chip_width(c, tag_text(node))
    if tag_mark(node) then w = w + c.sp.xs + c:lh("label") * 0.6 * 1.2 end
    return w
  end,
}

H.CardHeader = {
  declare = function(c, node)
    local title, sub = filled(node.props.title), filled(node.props.subtitle)
    if not title and not sub then return false end
    column(c, node)
    if title then
      c:text(node.id .. ":title", title, "heading", true)
      c:space(c.sp.xs)
    end
    if sub then c:text(node.id .. ":sub", sub, "data", false) end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local ops = {}
    local t = p:lines(node.id .. ":title")
    if #t > 0 then
      text_ops(ops, t, "heading", true)
      underline_heading(p, ops, t[1].text, t[1].x, t[1].y, p:lh("heading"), key)
    end
    text_ops(ops, p:lines(node.id .. ":sub"), "data", false)
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    return max(c:text_width(filled(node.props.title), "heading", true),
      c:text_width(filled(node.props.subtitle), "data"))
  end,
}

local SIZE_ROLE = { small = "data", ["small-heavy"] = "data", large = "heading", ["large-heavy"] = "heading" }

local function content_style(node)
  local size = str(node.props.size) or "default"
  return SIZE_ROLE[size] or "prose", size:find("heavy", 1, true) ~= nil
end

H.TextContent = {
  declare = function(c, node)
    local text = str(node.props.text) or ""
    if text == "" then return false end
    local role, bold = content_style(node)
    column(c, node)
    c:text(node.id .. ":t", text, role, bold)
    c:close()
    return true
  end,
  paint = function(p, node)
    local b = p:box(node.id)
    if not b then return end
    local role, bold = content_style(node)
    local lines = settled(p, node, p:lines(node.id .. ":t"))
    if #lines == 0 then return end
    local ops = {}
    text_ops(ops, lines, role, bold)
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    local role, bold = content_style(node)
    return c:text_width(str(node.props.text), role, bold)
  end,
}

local CALLOUT_MARK = { success = "tick", warning = "bang", error = "cross", danger = "cross" }

--- Callout and TextCallout: a pen bar down the left, a bold title with the
--- variant's mark, the text under it. No box.
local callout = {
  declare = function(c, node)
    local title, desc = filled(node.props.title), filled(node.props.description)
    if not title and not desc then return false end
    local l = c:lh("label")
    c:open(node.id, { dir = "row", w = c:w(), h = c:h() })
    c:space(c.sp.m, true)
    c:open(node.id .. ":c", { dir = "col", w = { "grow" } })
    -- The title keeps room for its mark at the end of its last line.
    if title then c:text(node.id .. ":title", title, "label", true, { pad = { 0, 0, l, 0 } }) end
    if desc then c:text(node.id .. ":desc", desc, "prose", false) end
    c:close()
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local ops, h = {}, 0
    local l = p:lh("label")
    local t = p:lines(node.id .. ":title")
    if #t > 0 then
      text_ops(ops, t, "label", true)
      local mark = CALLOUT_MARK[str(node.props.variant) or ""]
      if mark then
        local s = l * 0.55
        local last = t[#t]
        local mx = last.x + p.env.text_width(last.text, "label", true) + p.sp.s
        mark_shape(ops, mark, mx, last.y + (l - s) / 2, s, key)
      end
      h = lines_h(t, l)
    end
    local d = settled(p, node, p:lines(node.id .. ":desc"))
    if #d > 0 then
      text_ops(ops, d, "prose", false)
      h = d[#d].y + d[#d].h - b.y
    end
    if h == 0 then return end
    local s = seed(key, "bar")
    strokes(ops, hand.line(b.x + 6, b.y + 4, b.x + 6, b.y + h - 4, T.style("mark"), s), T.pen.bold, s)
    p:add(node, b.x, b.y, b.w, h, ops)
  end,
  intrinsic = function(c, node)
    return c.sp.m + max(c:text_width(filled(node.props.title), "label", true) + c:lh("label"),
      c:text_width(filled(node.props.description), "prose"))
  end,
}
H.Callout = callout
H.TextCallout = callout

local function tag_list(node)
  local out = {}
  local tags = node.props.tags
  if not js.is_array(tags) then return out end
  for i, t in ipairs(tags) do
    local text = filled(t)
    if text then out[#out + 1] = { i = i, text = text } end
  end
  return out
end

--- Words circled by hand, flowing onto new lines as needed (the wrap pass).
H.TagBlock = {
  declare = function(c, node)
    local tags = tag_list(node)
    if #tags == 0 then return false end
    local avail = c:width_of(node.id, c.avail)
    local widths = {}
    for k, t in ipairs(tags) do widths[k] = chip_width(c, t.text) end
    local rows = require("eink.box").wrap_rows(widths, avail, c.sp.s)
    c:open(node.id, { dir = "col", gap = c.sp.xs, w = c:w(), h = c:h() })
    for _, r in ipairs(rows) do
      c:open(nil, { dir = "row", gap = c.sp.s })
      for _, k in ipairs(r) do chip(c, node.id .. ":c" .. tags[k].i, tags[k].text) end
      c:close()
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local ops = {}
    for _, t in ipairs(tag_list(node)) do paint_chip(p, ops, node.id .. ":c" .. t.i, key .. "/" .. t.i) end
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    local w = 0
    for k, t in ipairs(tag_list(node)) do w = w + chip_width(c, t.text) + (k > 1 and c.sp.s or 0) end
    return w
  end,
}

H.Separator = {
  declare = function(c, node)
    return c:leaf(node.id, { w = c:w()[1] == "fit" and { "grow" } or c:w(), h = { "fixed", 2 * c.sp.xs } })
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local ops = {}
    local s = seed(key, "line")
    strokes(ops, hand.line(b.x, b.y + p.sp.xs, b.x + b.w, b.y + p.sp.xs, T.style("rule"), s), T.pen.fine, s)
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function() return 0 end,
}

--- Code stays exact: a print monospace font in a fine hand frame, the
--- language in small print at the top right. Long lines wrap by character
--- (not by word, so Clay's word wrap is not used: a measured leaf).
local function code_block(page, node, x, y, w, key)
  local code = filled(node.props.codeString)
  if not code then return 0 end
  local pad = page.sp.s
  local l = page.env.line_height("code")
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
  if page.env.whole and node.pending and #lines > 0 then lines[#lines] = nil end
  local ops = {}
  D.text_lines(ops, lines, x + pad, y + pad, l, "code")
  local h = #lines * l + 2 * pad
  local lang = filled(node.props.language)
  if lang then
    local lw = page.env.text_width(lang, "data")
    text_line(ops, lang, x + w - pad - lw, y + pad / 4, "data")
    grey(ops)
  end
  local s = seed(key, "frame")
  strokes(ops, hand.sketch(x, y, w, h, T.radius.s, T.style("rule"), s), T.pen.fine, s)
  page:add(node, x, y, w, h, ops)
  return h
end

H.CodeBlock = {
  declare = function(c, node, key)
    if not filled(node.props.codeString) then return false end
    return c:measured(node, key, code_block)
  end,
  paint = function(p, node, key) p:measured(node, key, code_block) end,
  intrinsic = function(c, node)
    local code = filled(node.props.codeString) or ""
    local m = 0
    for line in (code .. "\n"):gmatch("(.-)\n") do m = max(m, c.env.text_width(line:gsub("\t", "  "), "code")) end
    return m + 2 * c.sp.s
  end,
}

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

--- The blocks of a markdown text, each { kind, text, role, mark, li, gap }
--- (`gap`: an xs gap follows it).
local function md_blocks(env, node)
  local md = filled(node.props.textMarkdown)
  local blocks = {}
  if not md then return blocks end
  local para = {}
  local in_code = false
  local function flush_para()
    if #para == 0 then return end
    blocks[#blocks + 1] = { kind = "text", role = "prose", text = plain(table.concat(para, " ")), gap = true }
    para = {}
  end
  local src = {}
  for line in (md .. "\n"):gmatch("(.-)\n") do src[#src + 1] = line end
  if env.whole and node.pending then src[#src] = nil end
  for li, line in ipairs(src) do
    if line:match("^%s*```") then
      flush_para()
      in_code = not in_code
    elseif in_code then
      blocks[#blocks + 1] = { kind = "code", text = line, li = li }
    elseif line:match("^%s*$") then
      flush_para()
    else
      local hashes, title = line:match("^(#+)%s+(.*)$")
      local bullet = line:match("^%s*[-*+]%s+(.*)$")
      local num, ntext = line:match("^%s*(%d+)[.)]%s+(.*)$")
      local quote = line:match("^%s*>%s?(.*)$")
      if hashes then
        flush_para()
        blocks[#blocks + 1] = { kind = "text", role = #hashes <= 1 and "heading" or "label", bold = true,
          text = plain(title), gap = true }
      elseif bullet or num then
        flush_para()
        blocks[#blocks + 1] = { kind = "item", mark = num and (num .. ".") or nil, text = plain(bullet or ntext),
          li = li }
      elseif quote then
        flush_para()
        blocks[#blocks + 1] = { kind = "quote", text = plain(quote), li = li, gap = true }
      else
        para[#para + 1] = line
      end
    end
  end
  flush_para()
  return blocks
end

H.MarkDownRenderer = {
  declare = function(c, node)
    local blocks = md_blocks(c.env, node)
    if #blocks == 0 then return false end
    local id = node.id
    c:open(id, { dir = "col", w = c:w(), h = c:h() })
    for k, bl in ipairs(blocks) do
      local name = id .. ":b" .. k
      if bl.kind == "text" then
        c:text(name, bl.text, bl.role, bl.bold)
      elseif bl.kind == "code" then
        c:text(name, bl.text ~= "" and bl.text or " ", "code", false, { wrap = "none", pad = { c.sp.s, 0, 0, 0 } })
      else
        c:open(nil, { dir = "row", w = { "grow" } })
        c:space(c.sp.m, true)
        c:text(name, bl.text, "prose", false)
        c:close()
      end
      if bl.gap and k < #blocks then c:space(c.sp.xs) end
    end
    c:close()
    return true
  end,
  paint = function(p, node, key)
    local b = p:box(node.id)
    if not b then return end
    local ops = {}
    local l = p:lh("prose")
    for k, bl in ipairs(md_blocks(p.env, node)) do
      local lines = p:lines(node.id .. ":b" .. k)
      if bl.kind == "text" then
        text_ops(ops, lines, bl.role, bl.bold)
      elseif bl.kind == "code" then
        if bl.text ~= "" then text_ops(ops, lines, "code", false) end
      elseif #lines > 0 then
        local top = lines[1].y
        if bl.kind == "item" then
          if bl.mark then
            text_line(ops, bl.mark, b.x, top, "prose")
          else
            local q = l * 0.1
            ink_dot(ops, b.x + 6, top + l / 2 - q, q, seed(key, "dot", bl.li))
          end
          text_ops(ops, lines, "prose", false)
        else
          text_ops(ops, lines, "prose", false)
          local s = seed(key, "quote", bl.li)
          local bottom = lines[#lines].y + lines[#lines].h
          strokes(ops, hand.line(b.x + 6, top + 4, b.x + 6, bottom - 4, T.style("mark"), s), T.pen.medium, s)
        end
      end
    end
    p:add(node, b.x, b.y, b.w, b.h, ops)
  end,
  intrinsic = function(c, node)
    local m = 0
    for _, bl in ipairs(md_blocks(c.env, node)) do
      m = max(m, c:text_width(bl.text, bl.role or (bl.kind == "code" and "code" or "prose"), bl.bold)
        + ((bl.kind == "item" or bl.kind == "quote") and c.sp.m or 0))
    end
    return m
  end,
}

return H
