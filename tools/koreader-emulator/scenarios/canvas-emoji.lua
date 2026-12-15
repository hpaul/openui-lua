--[[
OpenUI canvas: emoji in black and white (Noto Emoji, the fallback font
hosts/koreader/paint.lua adds to KOReader's Font.fallbacks), on a
1264x1680 screen. Nothing reaches the bridge. Run it with

    SCENARIO_PORT=8798 tools/koreader-emulator/scenario.sh canvas-emoji

  1. for each type role and some emoji strings (sequences with ZWJ,
     FE0F, skin tones, flags, keycaps, selectors after a letter or a
     symbol the text font has, lone selectors, cut UTF-8), the
     width paint.text_width measures, the sum of the advances xtext draws
     with, the glyphs that are .notdef (tofu) and the fonts used; the log
     line ends "measure == draw" or names the strings that differ;
  2. a card with emoji in its header, text, table, tags, button and
     follow-ups, then a screenshot (01-emoji) and app:check().
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")

local CARD = 'root = Card([head, intro, table, tags, buttons, more])\n'
  .. 'head = CardHeader("Christmas 🎄", "Gifts 🎁 and smiles 😀")\n'
  .. 'intro = TextContent("A family 👨‍👩‍👧, thumbs up 👍🏽, a heart ❤️, France 🇫🇷, one 1️⃣ and ✉ ✓ ★ ♥.")\n'
  .. 'table = Table([Col("Gift", ["🎁 Book", "🧸 Bear"]), Col("For", ["Anna 😀", "Ben 🎉"])])\n'
  .. 'tags = TagBlock(["🎄 tree", "⭐ star"])\n'
  .. 'buttons = Buttons([Button("Send 🚀", Action([@ToAssistant("send")]), "primary")])\n'
  .. 'more = FollowUpBlock([FollowUpItem("More ideas 💡"), FollowUpItem("Wrap them 🎀")])\n'

local SAMPLES = { "🎄", "😀🎁", "Tree 🎄 done", "👍🏽", "👨‍👩‍👧", "❤️", "1️⃣", "🇫🇷", "©️", "A️B", "☀️", "⭐",
  "\239\184\143", "\226\128\141", "\240\159", "✉ ✓ ★ ♥" }
-- Strings that must draw no tofu at all (the cut UTF-8 and lone selectors may).
local NO_TOFU = { ["🎄"] = true, ["😀🎁"] = true, ["Tree 🎄 done"] = true, ["👍🏽"] = true, ["👨‍👩‍👧"] = true,
  ["❤️"] = true, ["©️"] = true, ["A️B"] = true, ["☀️"] = true, ["⭐"] = true, ["✉ ✓ ★ ♥"] = true }

local function measure()
  local P = require("koreader.paint")
  local TextWidget = require("ui/widget/textwidget")
  local Blitbuffer = require("ffi/blitbuffer")
  local lines, bad = {}, {}
  for _, role in ipairs({ "prose", "heading", "label", "code" }) do
    for _, s in ipairs(SAMPLES) do
      local measured = P.text_width(s, role)
      local face, synth = P.face(role)
      local tw = TextWidget:new{ text = s, face = face, bold = synth, padding = 0 }
      local bb = Blitbuffer.new(math.max(1, measured) + 20, 200, Blitbuffer.TYPE_BB8)
      bb:fill(Blitbuffer.COLOR_WHITE)
      tw:paintTo(bb, 0, 0)
      local adv, tofu, fonts, seen = 0, 0, {}, {}
      for _, g in ipairs(tw._xshaping or {}) do
        adv = adv + g.x_advance
        if g.glyph == 0 then tofu = tofu + 1 end
        local f = tw.face.getFallbackFont(g.font_num)
        local name = f and (f.realname or "?"):match("[^/]*$") or "?"
        if not seen[name] then seen[name] = true; fonts[#fonts + 1] = name end
      end
      local ink = 0
      for y = 0, bb:getHeight() - 1 do
        for x = 0, bb:getWidth() - 1 do
          if bb:getPixel(x, y):getColor8().a < 128 then ink = ink + 1 end
        end
      end
      tw:free()
      bb:free()
      lines[#lines + 1] = string.format("%s %q: measure %d draw %d tofu %d ink %d fonts %s", role, s, measured, adv,
        tofu, ink, table.concat(fonts, "+"))
      if measured ~= adv or (NO_TOFU[s] and (tofu > 0 or ink == 0)) or (s == "🎄" and not seen["NotoEmoji-VF.ttf"]) then
        bad[#bad + 1] = role .. " " .. s
      end
    end
  end
  return table.concat(lines, " | ") .. " || " .. (#bad == 0 and "measure == draw, no tofu"
    or ("BAD: " .. table.concat(bad, ", ")))
end

local steps, at, check = H.timeline()
at(4, { fn = measure, label = "emoji widths: measure and draw" })
at(5, { fn = H.below_fixtures })
at(6, { fn = function(app)
  local c = assert(app.store:addCard{ id = "emoji", kind = "claude", text = CARD, done = true,
    x = app.cam.x + 60, y = app.cam.y + 40, w = 900, h = 900, size = { min_w = 320, max_w = 1000 } })
  app.cache:render(c)
  app.store:changed(nil)
  app.viewer:recompose()
  app:dirty("full")
  return string.format("card %dx%d", c.w, c.h)
end, label = "the emoji card" })
at(9, { shot = "01-emoji" })
check(9.5, "with the emoji card")
at(10, { quit = true })
return steps
