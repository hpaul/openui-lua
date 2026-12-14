--[[
Just enough of KOReader for the host modules' pure parts, so their tests
run under plain luajit and lua: a fake clock and scheduler (ui/time,
ui/uimanager), a painter that measures text by its length (koreader.paint),
a pen that only keeps ink (like hosts/koreader/pen.lua's ink API), and a
stream module that records what would go over the network
(koreader.stream). Nothing draws.

    local K = require("fake_koreader").install()   -- before requiring koreader.* modules
    K.advance(seconds)        -- runs the timers that come due, in order
    K.dirty                   -- the setDirty calls
    K.streams                 -- what koreader.stream was asked: .listen, .pushes, .asks
    K.pen()                   -- a fake pen
]]

local K = {}

K.t = 1000 -- seconds on the fake monotonic clock
K.timers = {}
K.dirty = {}
K.seq = 0

function K.advance(seconds)
  local stop = K.t + seconds
  while true do
    table.sort(K.timers, function(a, b) return a.at < b.at or (a.at == b.at and a.n < b.n) end)
    local first = K.timers[1]
    if not first or first.at > stop then break end
    table.remove(K.timers, 1)
    K.t = math.max(K.t, first.at)
    first.fn()
  end
  K.t = stop
end

function K.reset()
  K.timers, K.dirty = {}, {}
  K.streams = { listen = nil, pushes = {}, asks = {}, stopped = 0 }
end

local function text_width(t, role) return #t * (role == "heading" and 30 or 21) * 0.5 end
local function line_height(role) return role == "heading" and 52 or 39 end

--- A pen with the ink API of hosts/koreader/pen.lua and nothing else.
function K.pen()
  local p = { free = {}, fields = {} }
  function p:hasInk(id)
    local f = self.fields[id]
    return f ~= nil and #f.strokes > 0
  end
  function p:setInk(free, fields)
    self.free = {}
    for i, s in ipairs(free or {}) do self.free[i] = s end
    self.fields = {}
    for id, f in pairs(fields or {}) do self.fields[id] = { strokes = f.strokes, x = f.x or 0, y = f.y or 0 } end
  end
  function p:freeInk() return self.free end
  function p:fieldInk() return self.fields end
  function p:fieldPNG(id)
    if not self:hasInk(id) then return nil, "no handwriting in this field" end
    return "PNG:" .. tostring(id)
  end
  function p:paintTo() end
  return p
end

function K.install()
  K.reset()
  package.preload["ui/time"] = function()
    return {
      monotonic = function() return K.t end,
      now = function() return K.t end,
      to_s = function(t) return t end,
    }
  end
  package.preload["ui/uimanager"] = function()
    return {
      scheduleIn = function(_, seconds, fn)
        K.seq = K.seq + 1
        K.timers[#K.timers + 1] = { at = K.t + seconds, fn = fn, n = K.seq }
      end,
      nextTick = function(_, fn)
        K.seq = K.seq + 1
        K.timers[#K.timers + 1] = { at = K.t, fn = fn, n = K.seq }
      end,
      setDirty = function(_, widget, mode) K.dirty[#K.dirty + 1] = { widget = widget, mode = mode } end,
    }
  end
  package.preload["koreader.paint"] = function()
    local P = { scale = 1 }
    function P.text_width(t, role) return text_width(t, role) end
    function P.line_height(role) return line_height(role) end
    function P.can_image() return false end
    function P.env(x, y, width)
      return { x = x, y = y, width = width, text_width = P.text_width, line_height = P.line_height,
        can_image = P.can_image }
    end
    function P.draw() end
    function P.stroke() end
    function P.text() end
    return P
  end
  package.preload["koreader.stream"] = function()
    local S = {}
    function S.listen(opts)
      local l = { opts = opts, kicks = 0 }
      function l:stop() K.streams.stopped = K.streams.stopped + 1 end
      function l:kick() self.kicks = self.kicks + 1 end
      K.streams.listen = l
      return l
    end
    function S.outbox(opts)
      local b = { opts = opts }
      function b:push(url, body, tries) K.streams.pushes[#K.streams.pushes + 1] = { url = url, body = body, tries = tries } end
      function b:stop() end
      return b
    end
    function S.ask(opts)
      local a = { opts = opts, cancelled = false }
      function a:cancel() self.cancelled = true end
      K.streams.asks[#K.streams.asks + 1] = a
      return a
    end
    return S
  end
  return K
end

return K
