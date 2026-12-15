--[[
The OpenUI plugin's settings, kept in KOReader's G_reader_settings under
keys with an "openui_" prefix (like other plugins do), with the
development overrides the emulator uses.

    local settings = require("koreader.settings")
    local s = settings.new{
      store = G_reader_settings,          -- readSetting(key), saveSetting(key, v), delSetting(key)
      plugin_dir = self.path,             -- where openui-kobo install writes bridge-url.txt
      getenv = os.getenv,                 -- optional (tests pass a table lookup)
      read = function(path) ... end,      -- optional: a file's text, or nil
    }
    s:bridgeUrl()          -- the bridge address, no trailing slash
    s:setBridgeUrl(url)    -- "" or nil: back to bridge-url.txt / the default
    s:autoAsk()            -- true: the paper answers the user's writing by itself
    s:setAutoAsk(on)
    s:docDir()             -- where the paper document is kept, nil: doc.default_dir()
    s:canvasDir()          -- where the canvas is kept, nil: canvas.store.default_dir()
    s:canvasSettle()       -- "partial" (default) or "ui": the refresh after a pan
    s:setCanvasSettle(mode)
    s:canvasSeed()         -- "fixtures": an empty canvas starts with the fixture
                           -- pages (emulator), else nil (the paper pages)
    s:canvasCards()        -- how many fixture cards seed an empty canvas, or nil
                           -- (OPENUI_CANVAS_CARDS, emulator scenarios)
    s:penTipHold()         -- true: the pen tip held still on a card selects it (D4)
    s:setPenTipHold(on)
    s:answerWhen()         -- "underline" (default): an underline under new writing
                           -- asks; "pause": the pen away AUTO_ASK_PAUSE s asks
    s:setAnswerWhen(mode)
    s:canvasOnStart()      -- true (default): the canvas opens when KOReader starts
    s:setCanvasOnStart(on)
    settings.open_on_start(launch, in_reader, on)
                           -- whether to open the canvas now (see below)

The bridge address, first found wins:
  1. OPENUI_BRIDGE_URL (the emulator, development),
  2. the setting openui_bridge_url (OpenUI settings > Bridge address),
  3. bridge-url.txt in the plugin folder (written by openui-kobo install),
     so a fresh install works without typing,
  4. DEFAULT_BRIDGE_URL, this machine (the emulator).

Auto-answer: the setting openui_auto_ask (default on); OPENUI_AUTO_ASK=0
turns it off for one emulator run. The document folder: OPENUI_DOC_DIR
(development), else KOReader's data dir (doc.default_dir). The canvas
folder: OPENUI_CANVAS_DIR, else KOReader's data dir (openui-canvas/).

Canvas settle (plan §5.3): the refresh after a pan's A2 frames. "full"
(the default) is a direct flashing refresh (flashui, GC16 on the Kobo) that
clears the ghosting of the A2 frames; "partial" is a direct full-quality
refresh without the flash (GLR16 on the Kobo), "ui" goes through UIManager
as AUTO. The setting
openui_canvas_settle; OPENUI_CANVAS_SETTLE overrides it for one run.
OPENUI_CANVAS_SEED=fixtures makes an empty canvas start with the fixture
pages (tests/fixtures/pages, only in the repository); OPENUI_CANVAS_CARDS=<n>
takes n of them (default 30).

Pen tip long press (D4): the pen tip held still on a card selects and lifts
it; the setting openui_pen_tip_hold (default on) turns it off;
OPENUI_PEN_TIP_HOLD=0 for one emulator run.

Answer when I (OpenUI settings > Answer when I): "underline" (the default)
asks about new writing once the user underlines it (eink.pen underline);
"pause" asks once the pen has been away a moment (koreader.paper auto), as
before. The setting openui_answer_when; OPENUI_ANSWER_WHEN overrides it for
one run. Auto-answer off asks about nothing by itself in either mode.

Canvas on start: the setting openui_canvas_on_start (default on) opens the
canvas when KOReader starts; OPENUI_CANVAS_ON_START=0 turns it off for one
run (the emulator's reload patch opens its own app). open_on_start decides
for the plugin (openui.koplugin/main.lua, at each plugin init): only the
first plugin init of a KOReader launch counts (`launch`, a table the plugin
keeps for the process, is marked), and only when that first UI is the file
browser (`in_reader` false: KOReader opened a book directly, so no canvas
then, nor later in that launch) and the setting is on.

Pure: no KOReader module is required here, so tests run it with a fake store.
]]

local M = {}

M.KEYS = { bridge_url = "openui_bridge_url", auto_ask = "openui_auto_ask", canvas_settle = "openui_canvas_settle",
  pen_tip_hold = "openui_pen_tip_hold", answer_when = "openui_answer_when",
  canvas_on_start = "openui_canvas_on_start" }
--- What asks about new writing by itself (see "Answer when I"); the first is the default.
M.ANSWER_WHEN = { "underline", "pause" }
M.SETTLES = { full = true, partial = true, ui = true }
M.DEFAULT_BRIDGE_URL = "http://127.0.0.1:8787"
--- Longest value accepted from the environment, a file or a setting (an address or a folder).
M.MAX_VALUE = 1024

local Settings = {}
Settings.__index = Settings

local function trim(s)
  if type(s) ~= "string" then return nil end
  s = s:match("^%s*(.-)%s*$")
  if s == "" or #s > M.MAX_VALUE then return nil end
  return s
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*l")
  f:close()
  return s
end

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Settings)
  self.store = opts.store
  self.plugin_dir = opts.plugin_dir
  self.getenv = opts.getenv or os.getenv
  self.read = opts.read or read_file
  return self
end

function Settings:get(key)
  if not self.store then return nil end
  local ok, v = pcall(self.store.readSetting, self.store, key)
  if ok then return v end
  return nil
end

function Settings:set(key, value)
  if not self.store then return end
  if value == nil then
    if self.store.delSetting then self.store:delSetting(key) end
  else
    self.store:saveSetting(key, value)
  end
end

--- The bridge address (see the top of the file), without a trailing slash.
function Settings:bridgeUrl()
  local url = trim(self.getenv("OPENUI_BRIDGE_URL"))
  if not url then url = trim(self:get(M.KEYS.bridge_url)) end
  if not url and self.plugin_dir then url = trim(self.read(self.plugin_dir .. "/bridge-url.txt")) end
  if not url then url = M.DEFAULT_BRIDGE_URL end
  return (url:gsub("/+$", ""))
end

--- The address set in the settings menu, or nil.
function Settings:savedBridgeUrl() return trim(self:get(M.KEYS.bridge_url)) end

--- "" or nil clears the setting: bridge-url.txt or the default applies again.
function Settings:setBridgeUrl(url)
  self:set(M.KEYS.bridge_url, trim(url))
end

function Settings:autoAsk()
  if self.getenv("OPENUI_AUTO_ASK") == "0" then return false end
  return self:get(M.KEYS.auto_ask) ~= false
end

function Settings:setAutoAsk(on)
  -- The default is on: only "off" is stored.
  if on then self:set(M.KEYS.auto_ask, nil) else self:set(M.KEYS.auto_ask, false) end
end

function Settings:docDir()
  return trim(self.getenv("OPENUI_DOC_DIR"))
end

function Settings:canvasDir()
  return trim(self.getenv("OPENUI_CANVAS_DIR"))
end

function Settings:canvasSettle()
  local env = trim(self.getenv("OPENUI_CANVAS_SETTLE"))
  if env and M.SETTLES[env] then return env end
  local v = self:get(M.KEYS.canvas_settle)
  if M.SETTLES[v] then return v end
  return "full"
end

--- "full" (the default: nothing is stored), "partial" or "ui".
function Settings:setCanvasSettle(mode)
  if mode == "partial" or mode == "ui" then self:set(M.KEYS.canvas_settle, mode)
  else self:set(M.KEYS.canvas_settle, nil) end
end

function Settings:canvasCards()
  local n = tonumber(trim(self.getenv("OPENUI_CANVAS_CARDS")) or "")
  if n and n >= 0 and n <= 500 then return math.floor(n) end
  return nil
end

function Settings:penTipHold()
  if self.getenv("OPENUI_PEN_TIP_HOLD") == "0" then return false end
  return self:get(M.KEYS.pen_tip_hold) ~= false
end

function Settings:setPenTipHold(on)
  if on then self:set(M.KEYS.pen_tip_hold, nil) else self:set(M.KEYS.pen_tip_hold, false) end
end

function Settings:answerWhen()
  local env = trim(self.getenv("OPENUI_ANSWER_WHEN"))
  if env == "underline" or env == "pause" then return env end
  local v = self:get(M.KEYS.answer_when)
  if v == "pause" then return v end
  return M.ANSWER_WHEN[1]
end

--- "underline" (the default: nothing is stored) or "pause".
function Settings:setAnswerWhen(mode)
  if mode == "pause" then self:set(M.KEYS.answer_when, mode) else self:set(M.KEYS.answer_when, nil) end
end

function Settings:canvasOnStart()
  if self.getenv("OPENUI_CANVAS_ON_START") == "0" then return false end
  return self:get(M.KEYS.canvas_on_start) ~= false
end

function Settings:setCanvasOnStart(on)
  if on then self:set(M.KEYS.canvas_on_start, nil) else self:set(M.KEYS.canvas_on_start, false) end
end

--- Whether the plugin opens the canvas at this init (see "Canvas on start").
--- `launch`: the plugin's table for this KOReader process; `in_reader`: the
--- plugin's UI is a book (ReaderUI), not the file browser; `on`: the setting.
function M.open_on_start(launch, in_reader, on)
  if type(launch) ~= "table" or launch.started then return false end
  launch.started = true
  return on == true and not in_reader
end

function Settings:canvasSeed()
  local v = trim(self.getenv("OPENUI_CANVAS_SEED"))
  if v == "fixtures" then return v end
  return nil
end

return M
