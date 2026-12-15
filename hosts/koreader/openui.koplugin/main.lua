--[[
The OpenUI plugin for KOReader. Tools menu:

  OpenUI canvas     the canvas app (hosts/koreader/canvas/app.lua): cards on
                    an endless canvas; one finger pans, a held finger or pen
                    tip drags a card, the pen writes, and Claude's answers
                    come as cards beside the writing (through the bridge)
  OpenUI gallery    every component of the official OpenUI library drawn
                    by hand (hosts/koreader/gallery.lua); nothing is saved
  OpenUI settings   Bridge address (the bridge, bridge/), Auto-answer,
                    Answer when I: underline / pause, Open the canvas when
                    KOReader starts, Pen tip long press selects a card,
                    Canvas settle refresh, Copy my paper pages onto the canvas

When KOReader starts in the file browser, the canvas opens by itself (the
setting, default on), once per launch, by the same path as Tools > OpenUI
canvas (OpenUI:open); closing it leaves the file browser. KOReader loads this
file once per process, so `launch` below lives as long as KOReader does
(koreader.settings open_on_start).

The code is the repository's own: openui-kobo install copies core/,
adapters/eink/, hosts/koreader/ and the chat library under repo/ in this
folder, in the repository's layout. In the emulator the plugin folder is
the repository's hosts/koreader/openui.koplugin itself (linked by
tools/koreader-emulator/run.sh), so the repository is three folders up.
lib/ holds the Clay layout module (openui_clay.so) for later phases;
KOReader puts <plugin>/lib/?.so on package.cpath.

An app's modules are loaded fresh each time it opens, so a new install
needs no KOReader restart; changes to this file's menu entries do.

The paper app (hosts/koreader/paper_app.lua, OpenUI.open(self, "paper"))
has no menu entry since the canvas writes and answers (decision D19); the
emulator still opens it (OPENUI_APP=paper) until its code is removed.
]]

local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

--- The apps this plugin opens: name -> module.
local APPS = { paper = "koreader.paper_app", canvas = "koreader.canvas.app", gallery = "koreader.gallery" }

--- Marked by the first plugin init of this KOReader launch (koreader.settings open_on_start).
local launch = {}

local OpenUI = WidgetContainer:extend{
  name = "openui",
  is_doc_only = false,
}

local function exists(path)
  local f = io.open(path, "rb")
  if not f then return false end
  f:close()
  return true
end

--- The folder with core/, adapters/ and hosts/: repo/ on the device, the
--- repository in the emulator. nil when neither is there.
function OpenUI.repo(plugin_path)
  for _, dir in ipairs({ plugin_path .. "/repo", plugin_path .. "/../../.." }) do
    if exists(dir .. "/core/openui/init.lua") and exists(dir .. "/hosts/koreader/paper_app.lua") then return dir end
  end
  return nil
end

--- Puts the repository's modules on package.path and the plugin's lib/ (the
--- Clay module) on package.cpath (once); returns the repository folder.
--- KOReader's plugin loader adds lib/ to the cpath too, but only once the
--- plugins are loaded; an app opened before that (the emulator's reload patch
--- at start) would lay every card out as an error card without it.
function OpenUI.paths(plugin_path)
  local repo = OpenUI.repo(plugin_path)
  if not repo then error("no core/ and hosts/ next to the plugin at " .. tostring(plugin_path)) end
  local paths = repo .. "/core/?.lua;" .. repo .. "/core/?/init.lua;" .. repo .. "/adapters/?.lua;"
    .. repo .. "/hosts/?.lua;"
  if not package.path:find(paths, 1, true) then package.path = paths .. package.path end
  local lib = plugin_path .. "/lib/?.so;"
  if not package.cpath:find(lib, 1, true) then package.cpath = lib .. package.cpath end
  return repo
end

--- OpenUI.paths, and forgets the loaded modules, so the next require reads them fresh.
function OpenUI.load(plugin_path)
  local repo = OpenUI.paths(plugin_path)
  for name in pairs(package.loaded) do
    if name == "openui" or name:sub(1, 7) == "openui." or name:sub(1, 5) == "eink." or name:sub(1, 9) == "koreader." then
      package.loaded[name] = nil
    end
  end
  return repo
end

--- The plugin's settings (hosts/koreader/settings.lua).
function OpenUI.settings(plugin_path)
  OpenUI.paths(plugin_path)
  return require("koreader.settings").new{ store = G_reader_settings, plugin_dir = plugin_path }
end

--- Opens app `name` ("paper" or "canvas"), loaded fresh. Uses only self.path, so the
--- emulator's reload patch can call OpenUI.open({ path = ... }, "paper").
--- Returns the widget, or nil.
function OpenUI.open(self, name)
  local ok, widget = pcall(function()
    local repo = OpenUI.load(self.path)
    local settings = require("koreader.settings").new{ store = G_reader_settings, plugin_dir = self.path }
    return require(APPS[name]).new{ repo = repo, settings = settings }
  end)
  if not ok then
    logger.warn("openui: the", name, "app failed to start:", widget)
    UIManager:show(InfoMessage:new{ text = _("OpenUI failed to start:") .. "\n" .. tostring(widget) })
    return nil
  end
  logger.info("openui:", name, "app started")
  UIManager:show(widget)
  return widget
end

function OpenUI:init()
  self.ui.menu:registerToMainMenu(self)
  self:openOnStart()
end

--- The canvas when KOReader starts (see the top of the file): the menu entry's own path, on the next tick, once
--- the file browser is up.
function OpenUI:openOnStart()
  local ok, open = pcall(function()
    local s = OpenUI.settings(self.path)
    return require("koreader.settings").open_on_start(launch, self.ui.document ~= nil, s:canvasOnStart())
  end)
  if not ok then
    launch.started = true
    logger.warn("openui: could not read the start setting:", open)
    return
  end
  if open then UIManager:nextTick(function() self:open("canvas") end) end
end

function OpenUI:addToMainMenu(menu_items)
  menu_items.openui_canvas = {
    text = _("OpenUI canvas"),
    sorting_hint = "tools",
    callback = function() self:open("canvas") end,
  }
  menu_items.openui_gallery = {
    text = _("OpenUI gallery"),
    sorting_hint = "tools",
    callback = function() self:open("gallery") end,
  }
  menu_items.openui_settings = {
    text = _("OpenUI settings"),
    sorting_hint = "tools",
    sub_item_table = {
      {
        text_func = function()
          local ok, s = pcall(OpenUI.settings, self.path)
          return _("Bridge address") .. (ok and (": " .. s:bridgeUrl()) or "")
        end,
        keep_menu_open = true,
        callback = function(touchmenu) self:editBridgeUrl(touchmenu) end,
      },
      {
        text = _("Auto-answer: Claude answers your writing"),
        checked_func = function()
          local ok, s = pcall(OpenUI.settings, self.path)
          return ok and s:autoAsk()
        end,
        callback = function()
          local s = OpenUI.settings(self.path)
          s:setAutoAsk(not s:autoAsk())
        end,
      },
      {
        text = _("Answer when I"),
        sub_item_table = {
          self:answerWhenItem("underline", _("Underline: an underline under my writing asks Claude")),
          self:answerWhenItem("pause", _("Pause: Claude answers once the pen has been away a moment")),
        },
      },
      {
        text = _("Open the canvas when KOReader starts"),
        checked_func = function()
          local ok, s = pcall(OpenUI.settings, self.path)
          return ok and s:canvasOnStart()
        end,
        callback = function()
          local s = OpenUI.settings(self.path)
          s:setCanvasOnStart(not s:canvasOnStart())
        end,
      },
      {
        text = _("Pen tip long press selects a card"),
        checked_func = function()
          local ok, s = pcall(OpenUI.settings, self.path)
          return ok and s:penTipHold()
        end,
        callback = function()
          local s = OpenUI.settings(self.path)
          s:setPenTipHold(not s:penTipHold())
        end,
      },
      {
        text = _("Canvas settle refresh"),
        sub_item_table = {
          self:settleItem("full", _("Full: flashes once, clears all ghosting")),
          self:settleItem("partial", _("Partial: full quality, no flash, may leave ghosting")),
          self:settleItem("ui", _("UI: quicker, may leave A2 greys")),
        },
      },
      {
        text = _("Copy my paper pages onto the canvas"),
        keep_menu_open = true,
        callback = function() self:copyPaper() end,
      },
    },
  }
end

--- A choice of the canvas settle refresh (koreader.canvas.viewer).
function OpenUI:settleItem(mode, text)
  return {
    text = text,
    radio = true,
    checked_func = function()
      local ok, s = pcall(OpenUI.settings, self.path)
      return ok and s:canvasSettle() == mode
    end,
    callback = function()
      OpenUI.settings(self.path):setCanvasSettle(mode)
    end,
  }
end

--- A choice of what asks about new writing (koreader.settings answerWhen).
function OpenUI:answerWhenItem(mode, text)
  return {
    text = text,
    radio = true,
    checked_func = function()
      local ok, s = pcall(OpenUI.settings, self.path)
      return ok and s:answerWhen() == mode
    end,
    callback = function()
      OpenUI.settings(self.path):setAnswerWhen(mode)
    end,
  }
end

--- Copies the paper document's pages onto the canvas (the paper stays).
function OpenUI:copyPaper()
  local ok, n = pcall(function()
    local repo = OpenUI.load(self.path)
    local settings = require("koreader.settings").new{ store = G_reader_settings, plugin_dir = self.path }
    return require(APPS.canvas).copyPaper{ repo = repo, settings = settings }
  end)
  local text = ok and string.format(_("%d paper pages put on the canvas."), n)
    or (_("Copying failed:") .. "\n" .. tostring(n))
  if not ok then logger.warn("openui: copying the paper pages failed:", n) end
  UIManager:show(InfoMessage:new{ text = text, timeout = 3 })
end

--- The bridge address: an input dialog. Empty, or Default: bridge-url.txt
--- from the install, else this machine.
function OpenUI:editBridgeUrl(touchmenu)
  local InputDialog = require("ui/widget/inputdialog")
  local s = OpenUI.settings(self.path)
  local dialog
  local function done(url)
    s:setBridgeUrl(url)
    UIManager:close(dialog)
    if touchmenu then touchmenu:updateItems() end
  end
  dialog = InputDialog:new{
    title = _("Bridge address"),
    input = s:savedBridgeUrl() or "",
    input_hint = s:bridgeUrl(),
    description = _("The address of the OpenUI bridge on your computer, for example http://192.168.1.10:8787. Leave it empty to use the address the installer wrote."),
    buttons = {
      {
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
        { text = _("Default"), callback = function() done(nil) end },
        { text = _("Save"), is_enter_default = true, callback = function() done(dialog:getInputText()) end },
      },
    },
  }
  UIManager:show(dialog)
  dialog:onShowKeyboard()
end

return OpenUI
