--[[
The frame around an OpenUI app on KOReader: the header (a title, the
page arrows < > or + and the close cross), the status line at the bottom,
and the "Start a new document?" question with Yes and No, all drawn by
hand like the pages (adapters/eink/hand.lua, hosts/koreader/paint.lua).

    local chrome = require("koreader.chrome")
    local c = chrome.new{
      title = function() return "remote, page 1 of 3" end,
      pages = function() return current, count end,  -- nil: no page arrows
      status = function() return "remote: connected" end,
      refresh = function(mode, rect) end,             -- a part of the frame changed
      scale = 1.2,                                     -- type size of the header and status line
      clear = true,                                    -- a "Clear" control in the header (the canvas)
    }
    c:layout(W, H)          -- after a size change; returns the content frame:
                            --   { M =, top =, bottom =, width = }
    c:rects()               -- { header =, close =, next =, prev =, status = }
    c:paintHeader(bb, x, y) -- before the page
    c:paintStatus(bb, x, y) -- after the page
    c:paintOver(bb, x, y)   -- last: the question, while it is up
    c:hit(p)                -- "close", "next", "prev", "clear", or nil; while
                            -- the question is up: "yes", "no", or "modal"
    c:on(name, p)           -- true when p is on control `name` ("close", ...)
    c:askNewDocument()      -- shows the question (refreshes its box)
    c:ask{ text =, note =, yes =, no =, banner = { x, y, w } }
                            -- another question; with `banner`, a strip at
                            -- that place (the canvas's Clear), buttons at its right
    c:closeQuestion()       -- hides it (refreshes its box)
    c.question              -- non-nil while the question is up
    c:dirtyStatus()         -- refreshes the status line ("ui")

Rectangles are in the widget's coordinates. The chrome never calls
UIManager itself: the app maps refresh(mode, rect) to its widget.
]]

local T = require("eink.tokens")
local hand = require("eink.hand")
local paint = require("koreader.paint")

local floor, min, max = math.floor, math.min, math.max

local M = {}

M.QUESTION_TEXT = "Start a new document?"
M.QUESTION_NOTE = "The current one is archived."
M.CLEAR_LABEL = "Clear" -- the header control (opts.clear)

local Chrome = {}
Chrome.__index = Chrome

local function inside(p, r) return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h end

M.HEADER_TOP = T.space.xs -- px above the header's title (was the page margin 48, then 24)
M.HEADER_BELOW = T.space.xs -- px between the title and the header rule
M.STATUS_BOTTOM = T.space.xs -- px below the status line (was the page margin, 48)
M.MAX_STATUS_ERROR = 90 -- characters of an error shown in the status line

--- An error message cut to MAX_STATUS_ERROR characters for the status line.
function M.clip_status(message)
  message = tostring(message)
  if #message > M.MAX_STATUS_ERROR then message = message:sub(1, M.MAX_STATUS_ERROR) .. "..." end
  return message
end

function M.new(opts)
  local self = setmetatable({}, Chrome)
  self.opts = opts or {}
  self.scale = self.opts.scale or 1
  self.status_scale = self.opts.status_scale or self.scale -- type size of the status line
  return self
end

function Chrome:refresh(mode, rect)
  if self.opts.refresh then self.opts.refresh(mode, rect) end
end

--- Places the header and the status line for a W x H screen; returns the content frame.
function Chrome:layout(W, H)
  self.W, self.H = W, H
  local M_ = T.space.l
  self.M = M_
  local lh = paint.with_scale(self.scale, paint.line_height, "label")
  local top = M.HEADER_TOP
  self.top = top
  self.header = { x = 0, y = 0, w = W - 3 * M_, h = top + lh + M.HEADER_BELOW }
  self.close = { x = W - M_ - lh, y = top, w = lh, h = lh }
  -- The document's page arrows, left of the cross.
  self.next_box = { x = self.close.x - T.space.m - 2 * lh, y = 0, w = 2 * lh, h = self.header.h }
  self.prev_box = { x = self.next_box.x - 2 * lh, y = 0, w = 2 * lh, h = self.next_box.h }
  if self.opts.clear then
    local tw = paint.with_scale(self.scale, paint.text_width, M.CLEAR_LABEL, "label")
    local w = tw + 2 * T.space.s
    self.clear_box = { x = self.close.x - T.space.l - w, y = 0, w = w, h = self.header.h, tw = tw }
  end
  local content_top = self.header.h + T.space.m
  local dlh = paint.with_scale(self.status_scale, paint.line_height, "data")
  self.status = { x = 0, y = H - M.STATUS_BOTTOM - dlh, w = W, h = dlh + M.STATUS_BOTTOM }
  self.frame = { M = M_, top = content_top, bottom = self.status.y - T.space.s, width = W - 2 * M_ }
  return self.frame
end

function Chrome:rects()
  return { header = self.header, close = self.close, next = self.next_box, prev = self.prev_box, status = self.status,
    clear = self.clear_box }
end

function Chrome:on(name, p)
  local r = self:rects()[name]
  return r ~= nil and inside(p, r)
end

--- What a tap at p hits (see the top of the file).
function Chrome:hit(p)
  local q = self.question
  if q then
    if inside(p, q.yes) then return "yes" end
    if inside(p, q.no) then return "no" end
    return "modal"
  end
  if inside(p, self.close) then return "close" end
  if self.clear_box and inside(p, self.clear_box) then return "clear" end
  if self.opts.pages then
    if inside(p, self.next_box) then return "next" end
    if inside(p, self.prev_box) then return "prev" end
  end
  return nil
end

function Chrome:dirtyStatus()
  if self.status then self:refresh("ui", self.status) end
end

-- The New document question ----------------------------------------------------

--- Shows the question: a small hand-drawn card in the middle of the screen,
--- with Yes and No.
function Chrome:askNewDocument()
  self:ask{ text = M.QUESTION_TEXT, note = M.QUESTION_NOTE, yes = "Yes", no = "No" }
end

--- Shows a question (see the top of the file).
function Chrome:ask(o)
  if self.question then return end
  local W, H, M_ = self.W, self.H, self.M
  local plh, llh = paint.line_height("prose"), paint.line_height("label")
  local text_w = max(paint.text_width(o.text, "prose"), paint.text_width(o.note or "", "label"))
  local bw = max(paint.text_width(o.yes, "label"), paint.text_width(o.no, "label")) + 4 * T.space.m
  local bh = llh + 2 * T.space.s
  local q = { plh = plh, text = o.text, note = o.note }
  if o.banner then
    local b = o.banner
    local x, y, w = floor(b.x), floor(b.y), floor(b.w)
    local text_h = M_ + plh + T.space.s + llh
    local yes_x = x + w - M_ - 2 * bw - T.space.l
    local h, by
    if x + M_ + text_w + T.space.l <= yes_x then
      -- The buttons beside the text, at the right.
      h = text_h + M_
      by = floor(y + (h - bh) / 2)
    else
      -- Too narrow: the buttons on a row of their own, under the text.
      by = y + text_h + T.space.l
      h = by - y + bh + M_
    end
    q.box = { x = x, y = y, w = w, h = h }
    q.yes = { x = floor(yes_x), y = by, w = bw, h = bh, label = o.yes }
    q.no = { x = floor(yes_x + bw + T.space.l), y = by, w = bw, h = bh, label = o.no }
  else
    local w = min(W - 2 * M_, text_w + 2 * M_)
    local h = M_ + plh + T.space.s + llh + T.space.l + bh + M_
    local box = { x = floor((W - w) / 2), y = floor((H - h) / 2), w = w, h = h }
    local by = box.y + M_ + plh + T.space.s + llh + T.space.l
    local mid = box.x + w / 2
    q.box = box
    q.yes = { x = floor(mid - T.space.l - bw), y = by, w = bw, h = bh, label = o.yes }
    q.no = { x = floor(mid + T.space.l), y = by, w = bw, h = bh, label = o.no }
  end
  self.question = q
  self:dirtyQuestion()
end

--- The question's box, with room for its rough frame.
function Chrome:questionRect()
  local q = self.question
  if not q then return nil end
  local pad = 3 * T.rough.max_offset * T.unit + T.pen.bold
  local b = q.box
  return { x = b.x - pad, y = b.y - pad, w = b.w + 2 * pad, h = b.h + 2 * pad }
end

function Chrome:dirtyQuestion()
  local r = self:questionRect()
  if r then self:refresh("ui", r) end
end

--- Hides the question; the page comes back where its card was.
function Chrome:closeQuestion()
  if not self.question then return end
  self:dirtyQuestion()
  self.question = nil
end

-- Painting -------------------------------------------------------------------------

local function paint_header(self, bb, x, y)
  local M_, W = self.M, self.W
  local title = self.opts.title and self.opts.title() or ""
  if self.opts.pages then
    local current, count = self.opts.pages()
    -- < and > (or + on the last page: a new blank page).
    local st, lh = T.style("mark"), self.close.h
    local cy, r = self.top + lh / 2, lh * 0.32
    local function chevron(cx, dir, seed)
      paint.strokes(bb, x, y, hand.line(cx + dir * r, cy - r, cx - dir * r, cy, st, seed), T.pen.medium)
      paint.strokes(bb, x, y, hand.line(cx - dir * r, cy, cx + dir * r, cy + r, st, seed + 1), T.pen.medium)
    end
    local pb, nb = self.prev_box, self.next_box
    if current > 1 then chevron(pb.x + pb.w / 2, 1, 31) end
    local nx = nb.x + nb.w / 2
    if current < count then
      chevron(nx, -1, 33)
    else
      paint.strokes(bb, x, y, hand.line(nx - r, cy, nx + r, cy, st, 35), T.pen.medium)
      paint.strokes(bb, x, y, hand.line(nx, cy - r, nx, cy + r, st, 36), T.pen.medium)
    end
  end
  paint.text(bb, x, y, { text = title, x = M_, y = self.top, role = "label" })
  local cb = self.clear_box
  if cb then
    -- "Clear", in a rough box like the question's buttons.
    local lh = self.close.h
    local bx, by, bw, bh = cb.x, self.top - T.space.xs, cb.w, lh + 2 * T.space.xs
    paint.strokes(bb, x, y, hand.box(bx, by, bw, bh, T.style("mark"), 41), T.pen.medium)
    paint.text(bb, x, y, { text = M.CLEAR_LABEL, x = cb.x + (cb.w - cb.tw) / 2, y = self.top, role = "label" })
  end
  paint.strokes(bb, x, y, hand.cross(self.close.x, self.close.y, self.close.w * 0.7, T.style("mark"), 11), T.pen.medium)
  local ry = self.header.h
  paint.strokes(bb, x, y, hand.line(M_, ry, W - M_, ry, T.style("rule"), 12), T.pen.fine)
end

function Chrome:paintHeader(bb, x, y) paint.with_scale(self.scale, paint_header, self, bb, x, y) end

function Chrome:paintStatus(bb, x, y)
  local M_, W, s = self.M, self.W, self.status
  paint.strokes(bb, x, y, hand.line(M_, s.y - T.space.xs, W - M_, s.y - T.space.xs, T.style("rule"), 13), T.pen.fine)
  paint.with_scale(self.status_scale, paint.text, bb, x, y,
    { text = self.opts.status and self.opts.status() or "", x = M_, y = s.y, role = "data" })
end

function Chrome:paintOver(bb, x, y)
  local q = self.question
  if not q then return end
  local Blitbuffer = require("ffi/blitbuffer")
  local M_, b = self.M, q.box
  bb:paintRect(x + b.x, y + b.y, b.w, b.h, Blitbuffer.COLOR_WHITE)
  paint.strokes(bb, x, y, hand.box(b.x, b.y, b.w, b.h, T.style("frame"), 51), T.pen.medium)
  paint.text(bb, x, y, { text = q.text, x = b.x + M_, y = b.y + M_, role = "prose" })
  if q.note then
    paint.text(bb, x, y, { text = q.note, x = b.x + M_, y = b.y + M_ + q.plh + T.space.s, role = "label" })
  end
  for i, r in ipairs({ q.yes, q.no }) do
    paint.strokes(bb, x, y, hand.box(r.x, r.y, r.w, r.h, T.style("mark"), 52 + i), T.pen.medium)
    local tw = paint.text_width(r.label, "label")
    paint.text(bb, x, y, { text = r.label, x = r.x + (r.w - tw) / 2, y = r.y + T.space.s, role = "label" })
  end
end

return M
