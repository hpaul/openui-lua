--[[
Images of the e-ink layout: Image, ImageBlock and ImageGallery.

An image draws itself inside the width Clay gives it (a measured leaf,
adapters/eink/box.lua): the handlers below are the drawing code the
adapter always had, function(page, node, x, y, w, key) -> height.
Pure Lua: no host calls, no globals.
]]

local js = require("openui.js")
local T = require("eink.tokens")
local hand = require("eink.hand")
local D = require("eink.draw")

local str, filled, wrap, seed, strokes = D.str, D.filled, D.wrap, D.seed, D.strokes
local text_line, lh = D.text_line, D.lh

local V = {} -- the drawing handlers: function(page, node, x, y, w, key) -> height

--- An image the host can show (env.can_image), in a fine hand frame; if it
--- cannot, the frame holds a hand cross and the description instead.
local function picture(page, ops, x, y, w, h, src, alt, key)
  if src and page.env.can_image and page.env.can_image(src) then
    ops[#ops + 1] = { op = "image", src = src, x = x + 4, y = y + 4, w = w - 8, h = h - 8 }
  else
    local st = T.style("rule")
    strokes(ops, hand.line(x + 10, y + 10, x + w - 10, y + h - 10, st, seed(key, "x1")), T.pen.fine)
    strokes(ops, hand.line(x + w - 10, y + 10, x + 10, y + h - 10, st, seed(key, "x2")), T.pen.fine)
    if alt then
      local dl = lh(page, "data")
      local lines = wrap(page.env, alt, "data", w - 2 * page.sp.s)
      local ty = y + (h - #lines * dl) / 2
      local bw = 0
      for _, line in ipairs(lines) do bw = math.max(bw, page.env.text_width(line, "data")) end
      -- Paper behind the words so the cross does not run through them.
      ops[#ops + 1] = { op = "fill", color = "paper", pts = { x + (w - bw) / 2 - 8, ty - 4, x + (w + bw) / 2 + 8,
        ty - 4, x + (w + bw) / 2 + 8, ty + #lines * dl + 4, x + (w - bw) / 2 - 8, ty + #lines * dl + 4 } }
      for i, line in ipairs(lines) do
        text_line(ops, line, x + (w - page.env.text_width(line, "data")) / 2, ty + (i - 1) * dl, "data")
      end
    end
  end
  strokes(ops, hand.sketch(x, y, w, h, T.radius.s, T.style("rule"), seed(key, "frame")), T.pen.fine)
end

local function image_size(page, w)
  local iw = math.min(w, math.floor(560 * (page.env.scale or 1) / 0.6))
  return iw, math.floor(iw * 2 / 3)
end

function V.Image(page, node, x, y, w, key)
  local iw, ih = image_size(page, w)
  local ops = {}
  picture(page, ops, x, y, iw, ih, str(node.props.src), filled(node.props.alt), key)
  page:add(node, x, y, iw, ih, ops)
  return ih
end
V.ImageBlock = V.Image

--- Thumbnails in rows of up to three, each with its caption under it.
function V.ImageGallery(page, node, x, y, w, key)
  local imgs = node.props.images
  if not js.is_array(imgs) or #imgs == 0 then return 0 end
  local cols = math.min(3, #imgs)
  local gap = page.sp.s
  local tw = math.floor((w - gap * (cols - 1)) / cols)
  local th = math.floor(tw * 2 / 3)
  local dl = lh(page, "data")
  local ops = {}
  local h = 0
  for i, im in ipairs(imgs) do
    local col = (i - 1) % cols
    local rowy = y + h
    local src = js.is_object(im) and str(js.get(im, "src")) or nil
    local alt = js.is_object(im) and filled(js.get(im, "alt")) or nil
    local det = js.is_object(im) and filled(js.get(im, "details")) or nil
    picture(page, ops, x + col * (tw + gap), rowy, tw, th, src, alt, key .. "/" .. i)
    if det then
      text_line(ops, det, x + col * (tw + gap), rowy + th + 4, "data")
    end
    if col == cols - 1 or i == #imgs then h = h + th + dl + gap end
  end
  h = h - gap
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
    intrinsic = function(c, node) if node.type == "ImageGallery" then return c.env.width end return math.floor(560 * (c.env.scale or 1) / 0.6) end,
    wide = true,
  }
end

return H
