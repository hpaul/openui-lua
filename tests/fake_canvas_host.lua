--[[
A canvas app with only what hosts/koreader/canvas/live.lua, answers.lua and
tools.lua use, for tests/canvas_answers.lua and tests/canvas_tools.lua: the
real store (its files in memory), camera, pen, card cache, live sheets,
answers and (with `tools`) Claude's canvas tools, on the fakes of
tests/fake_koreader.lua (install them first).

    local fake_host = require("fake_canvas_host")
    local host, listen = fake_host.new{ library = lib, auto = true, tools = true }

o.library   the OpenUI library cards are laid out with
o.auto      the auto-answer setting (default off)
o.answer_when  "underline" or "pause" (the default here: the older checks are of the pause)
o.tools     also koreader.canvas.tools, hooked to the pen

What the app was asked is kept on the host: logs (one string per log or
warn line), redraws ({ cr, kind }), changed (cardChanged kinds, "-" for
none), moved (cardsMoved ids, comma-joined), wrote_ids, answer_of
(answer page id -> asked card id), asked (the last card asked about),
spins and spin_log (the spinner, as koreader.canvas.app keeps it; no
drawing), dots and dots_log (the waiting dots of streaming cards: card id ->
{ box, lh }; "at <id> <x>,<y>" and "stop <id>"). `listen` is the bridge
listen's options (koreader.stream).
]]

local K = require("fake_koreader")
local C = require("eink.canvas.camera")
local doc = require("koreader.doc")
local kpen = require("koreader.pen")
local card = require("koreader.canvas.card")
local cache = require("koreader.canvas.cache")
local store = require("koreader.canvas.store")
local live = require("koreader.canvas.live")
local answers = require("koreader.canvas.answers")
local tools = require("koreader.canvas.tools")

local M = {}

function M.new(o)
  o = o or {}
  local lib = o.library
  K.reset()
  local host = { closed = false, answer_of = {}, logs = {}, redraws = {}, changed = {}, wrote_ids = {}, spins = {},
    spin_log = {}, dots = {}, dots_log = {} }
  host.store = store.open{ dir = "/c", fs = doc.memory_fs(), schedule = function() end, unschedule = function() end,
    clock = function() return 0 end }
  host.library = lib
  host.vrect = { x = 0, y = 96, w = 1264, h = 1504 }
  host.cam = C.new{ x = 0, y = 0, w = 1264, h = 1504, ox = 0, oy = 96 }
  host.settings = { autoAsk = function() return o.auto == true end,
    answerWhen = function() return o.answer_when or "pause" end, bridgeUrl = function() return "http://b:1" end }
  host.pen = kpen.new{ widget = host, paint_kept = false }
  host.cache = cache.new{ render = function(c) return card.render(c, lib, host.store.scene, host.live:sheetOf(c.id)) end }
  host.live = live.new{ host = host }
  if o.tools then
    host.tools = tools.new{ host = host }
    host.tools:hookPen(host.pen)
  end
  host.answers = answers.new{ host = host }
  function host:log(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    self.logs[#self.logs + 1] = table.concat(parts, " ")
  end
  function host:warn(...) self:log("WARN", ...) end
  function host:redraw(cr, kind) self.redraws[#self.redraws + 1] = { cr = cr, kind = kind } end
  -- As koreader.canvas.app cardsMoved: saved, their answer regions found again.
  function host:cardsMoved(ids)
    self.moved = self.moved or {}
    self.moved[#self.moved + 1] = table.concat(ids, ",")
    self.store:changed(nil, self.cam)
    self.live:moved(ids)
  end
  function host:dirtyStatus() end
  function host:cardPNG(id) return "PNG:" .. tostring(id) end
  function host:hostEvent() end
  function host:mayPress() return true end
  function host:cardChanged(id, kind)
    self.changed[#self.changed + 1] = kind or "-"
    self.live:sync(id)
  end
  function host:wrote(id, w)
    self.wrote_ids[#self.wrote_ids + 1] = id
    local e = self.live:get(id)
    if e and e.asker then e.asker:wrote(w) end
  end
  function host:answerOf(answer, id)
    self.answers:started(answer)
    self.answer_of[answer] = id
  end
  function host:noteAsk(id, _, replace)
    self.asked = id
    self.answers:asked(id, replace)
  end
  -- The spinner, as koreader.canvas.app keeps it (no drawing here).
  function host:spinStart(key, id, x, y)
    self:spinStop()
    self.spins[key] = { key = key, card = id, x = x, y = y }
    self.spin_log[#self.spin_log + 1] = "start " .. key
    self.live:updateReading()
  end
  function host:spinStop()
    for k in pairs(self.spins) do
      self.spins[k] = nil
      self.spin_log[#self.spin_log + 1] = "stop " .. k
    end
  end
  function host:spinning(id)
    for _, e in pairs(self.spins) do if e.card == id then return true end end
    return false
  end
  -- The waiting dots, as koreader.canvas.app keeps them (no drawing here).
  function host:dotsAt(id, box, lh)
    local d = self.dots[id]
    if d and d.box.x == box.x and d.box.y == box.y and d.lh == lh then return end
    self.dots[id] = { box = box, lh = lh }
    self.dots_log[#self.dots_log + 1] = string.format("at %s %d,%d", id, box.x, box.y)
  end
  function host:dotsStop(id)
    if self.dots[id] == nil then return end
    self.dots[id] = nil
    self.dots_log[#self.dots_log + 1] = "stop " .. id
  end
  host.answers:start()
  return host, K.streams.listen.opts
end

return M
