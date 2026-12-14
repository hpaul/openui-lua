-- Checks the frame around an OpenUI app (hosts/koreader/chrome.lua) with the
-- KOReader fake (text measured by its length): the canvas's Clear control
-- in the header (opts.clear) and what a tap hits; the question as a banner
-- (the canvas's Clear): buttons beside the text when there is room, on a
-- row under it when not, never over the text; the paper's centred question
-- is unchanged (Yes, No, the strings).
--
-- Usage: luajit tests/chrome.lua   or   lua tests/chrome.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. L.ROOT .. "/tests/?.lua;" .. package.path
require("fake_koreader").install()
local chrome = require("koreader.chrome")
local G = require("eink.canvas.geom")

local T = L.suite("chrome")
local ok = T.ok

local function centre(r) return { x = r.x + r.w / 2, y = r.y + r.h / 2 } end

do -- the Clear control: only with opts.clear, left of the close cross
  local c = chrome.new{ clear = true }
  c:layout(1264, 1680)
  local r = c:rects()
  ok("clear: a box in the header, left of the cross", r.clear and r.clear.x + r.clear.w <= r.close.x
    and r.clear.y == 0 and r.clear.h == r.header.h)
  ok("clear: a tap on it hits clear", c:hit(centre(r.clear)) == "clear")
  ok("clear: the cross still closes", c:hit(centre(r.close)) == "close")
  local p = chrome.new{}
  p:layout(1264, 1680)
  ok("without opts.clear (the paper): no Clear", p:rects().clear == nil and p:hit(centre(r.clear)) ~= "clear")
end

local function banner(w)
  local c = chrome.new{ clear = true }
  c:layout(1264, 1680)
  c:ask{ text = "Clear the whole canvas?", note = "It is archived, not deleted.", yes = "Clear", no = "Keep",
    banner = { x = 48, y = 100, w = w } }
  return c, c.question
end

do -- the banner: buttons beside the text, or under it; never over it
  local c, q = banner(1168)
  ok("banner: at the place given", q.box.x == 48 and q.box.y == 100 and q.box.w == 1168)
  ok("banner: the buttons inside it", G.inside(q.yes, q.box) and G.inside(q.no, q.box))
  ok("banner: Clear left of Keep", q.yes.x + q.yes.w < q.no.x and q.yes.label == "Clear" and q.no.label == "Keep")
  local paint = require("koreader.paint")
  local function text_rect(qq, cc)
    return { x = qq.box.x + cc.M, y = qq.box.y + cc.M, h = qq.plh + paint.line_height("label"),
      w = math.max(paint.text_width(qq.text, "prose"), paint.text_width(qq.note, "label")) }
  end
  ok("banner: wide, the buttons right of the text, on its rows", q.yes.x >= text_rect(q, c).x + text_rect(q, c).w
    and q.yes.y < text_rect(q, c).y + text_rect(q, c).h)
  local c2, q2 = banner(500)
  local tr = text_rect(q2, c2)
  ok("banner: narrow, the buttons under the text, not over it", q2.yes.y >= tr.y + tr.h
    and not G.overlaps(tr, q2.yes, 0) and not G.overlaps(tr, q2.no, 0) and G.inside(q2.no, q2.box)
    and q2.box.h > q.box.h)
  ok("banner: taps hit yes and no, elsewhere modal", c:hit(centre(q.yes)) == "yes" and c:hit(centre(q.no)) == "no"
    and c:hit({ x = q.box.x + 5, y = q.box.y + 5 }) == "modal")
  c:closeQuestion()
  ok("banner: closed, the header hits again", c.question == nil and c:hit(centre(c:rects().clear)) == "clear")
end

do -- the paper's question: centred, Yes and No, its strings
  local c = chrome.new{}
  c:layout(1264, 1680)
  c:askNewDocument()
  local q = c.question
  ok("paper: the New document question", q.text == chrome.QUESTION_TEXT and q.note == chrome.QUESTION_NOTE
    and q.yes.label == "Yes" and q.no.label == "No")
  ok("paper: centred", math.abs(q.box.x + q.box.w / 2 - 632) <= 1 and math.abs(q.box.y + q.box.h / 2 - 840) <= 1)
end

T.done()
