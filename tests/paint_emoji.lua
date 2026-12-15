-- Checks the emoji fallback of the KOReader painter (hosts/koreader/paint.lua),
-- with just enough of KOReader stubbed to load the real module: Noto Emoji
-- is added to KOReader's own UI fallback fonts (ui/font.lua Font.fallbacks,
-- which xtext walks for every character a face lacks), last, once, within
-- the 15 fallbacks xtext reads, and only when the font file is there; and
-- measuring and drawing build the same text widget (face and bold), so
-- the fallback gives both the same width. The widths xtext gives real emoji
-- are checked in the emulator (tools/koreader-emulator/scenarios/canvas-emoji.lua).
--
-- Usage: luajit tests/paint_emoji.lua   or   lua tests/paint_emoji.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. package.path

local T = L.suite("paint_emoji")
local ok = T.ok

-- KOReader's own list (ui/font.lua, v2026.07.1 and v2026.07.2).
local KOREADER_FALLBACKS = { "NotoSans-Regular.ttf", "NotoSansCJKsc-Regular.otf", "NotoSansArabicUI-Regular.ttf",
  "NotoSansDevanagariUI-Regular.ttf", "NotoSansBengaliUI-Regular.ttf", "nerdfonts/symbols.ttf",
  "freefont/FreeSans.ttf", "freefont/FreeSerif.ttf" }

local Font, files, widgets

local function stub(fallbacks)
  Font = { fallbacks = fallbacks }
  function Font:getFace(file, size, index)
    return { file = file, size = size, index = index,
      ftsize = { getHeightAndAscender = function() return 40, 30 end } }
  end
  widgets = {}
  package.preload["ffi/blitbuffer"] = function() return { COLOR_BLACK = 0, COLOR_WHITE = 255, COLOR_GRAY = 128 } end
  package.preload["device"] = function()
    return { screen = { scaleBySize = function(_, v) return v end } }
  end
  package.preload["ui/font"] = function() return Font end
  package.preload["fontlist"] = function() return { fontdir = "./fonts" } end
  package.preload["ui/widget/imagewidget"] = function() return {} end
  package.preload["ui/widget/textwidget"] = function()
    local TW = {}
    TW.__index = TW
    function TW:new(o)
      widgets[#widgets + 1] = o
      return setmetatable(o, TW)
    end
    -- 20 px per byte: any width will do, the same text and face give the same one.
    function TW:getSize() return { w = 20 * #self.text, h = 40 } end
    function TW:getBaseline() return 30 end
    function TW:paintTo() end
    function TW:free() end
    return TW
  end
  package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function(path, what)
      if what == "mode" and files[path] then return "file" end
      return nil
    end }
  end
  package.loaded["koreader.paint"] = nil
  for _, name in ipairs({ "ffi/blitbuffer", "device", "ui/font", "fontlist", "ui/widget/imagewidget",
    "ui/widget/textwidget", "libs/libkoreader-lfs" }) do package.loaded[name] = nil end
  return require("koreader.paint")
end

local function copy(t)
  local c = {}
  for i, v in ipairs(t) do c[i] = v end
  return c
end

local function count(list, v)
  local n = 0
  for _, x in ipairs(list) do if x == v then n = n + 1 end end
  return n
end

do -- added last, once, when the file is there
  files = { ["./fonts/openui/NotoEmoji-VF.ttf"] = true }
  local P = stub(copy(KOREADER_FALLBACKS))
  ok("the emoji font is openui/NotoEmoji-VF.ttf", P.EMOJI == "openui/NotoEmoji-VF.ttf", P.EMOJI)
  ok("added after KOReader's own fallbacks", Font.fallbacks[#KOREADER_FALLBACKS + 1] == P.EMOJI
    and #Font.fallbacks == #KOREADER_FALLBACKS + 1, table.concat(Font.fallbacks, ", "))
  for i, f in ipairs(KOREADER_FALLBACKS) do
    if Font.fallbacks[i] ~= f then ok("KOReader's fallback " .. i .. " kept in place", false, Font.fallbacks[i]) end
  end
  -- The plugin reloads (KOReader's plugin reload, the emulator's hot reload): the list keeps one copy.
  local list = Font.fallbacks
  package.loaded["koreader.paint"] = nil
  require("koreader.paint")
  ok("a reload adds no second copy", count(list, P.EMOJI) == 1, #list)
end

do -- xtext reads 15 fallbacks: a full list gets it in the 15th place
  files = { ["./fonts/openui/NotoEmoji-VF.ttf"] = true }
  local full = copy(KOREADER_FALLBACKS)
  for i = #full + 1, 16 do full[i] = "user/Extra" .. i .. ".ttf" end
  local P = stub(full)
  ok("a full list: 15th of 17", Font.fallbacks[15] == P.EMOJI and #Font.fallbacks == 17, Font.fallbacks[15])
  ok("a full list: the first 14 kept", Font.fallbacks[14] == "user/Extra14.ttf")
end

do -- no font file: not added, so KOReader does not look for it on every glyph
  files = {}
  local P = stub(copy(KOREADER_FALLBACKS))
  ok("missing file: not added", count(Font.fallbacks, P.EMOJI) == 0 and #Font.fallbacks == #KOREADER_FALLBACKS)
end

do -- measuring and drawing build the same widget, for every role and emoji sequence
  files = { ["./fonts/openui/NotoEmoji-VF.ttf"] = true }
  local P = stub(copy(KOREADER_FALLBACKS))
  local samples = { "🎄", "Gifts 🎁 and a tree 🎄", "👍🏽", "👨‍👩‍👧", "❤️", "1️⃣", "🇫🇷",
    "\239\184\143", "\226\128\141", "\240\159", "✉ ✓ ★ ♥" }
  for _, role in ipairs({ "prose", "heading", "label", "data", "code" }) do
    for _, s in ipairs(samples) do
      widgets = {}
      local ok_w, w = pcall(P.text_width, s, role, role == "heading")
      local measured = widgets[1]
      widgets = {}
      local ok_d = pcall(P.text, {}, 0, 0, { op = "text", text = s, x = 0, y = 0, role = role,
        bold = role == "heading" })
      local drawn = widgets[1]
      local what = role .. " " .. s
      ok(what .. ": measure and draw do not raise", ok_w and ok_d)
      ok(what .. ": a width", type(w) == "number" and w > 0, w)
      ok(what .. ": the same face and bold", measured and drawn and measured.face == drawn.face
        and measured.bold == drawn.bold and measured.text == drawn.text)
    end
  end
end

T.done()
