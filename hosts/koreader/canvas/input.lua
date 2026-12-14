--[[
Finger input for the canvas: KOReader's gestures turned back into the raw
contacts the gesture machine (adapters/eink/canvas/gesture.lua) takes.

KOReader's GestureDetector sends "touch" once when a finger lands, "pan"
(or "hold_pan") per input frame once it moved PAN_THRESHOLD, "hold" after
its hold time (dropped here when a touch came first: the machine times the
hold from the events' times), and ends the contact with "pan_release", "hold_release",
"swipe"/"multiswipe" (a pan under 900 ms; its lift point is end_pos) or
"tap". The machine applies the same thresholds itself (plan §22, P2), so
here each gesture only becomes down / move / hold / up of one finger
(slot 0: D3, one finger pans). Two-finger gestures cancel the contact: a
second finger is not a pan (D3).

    local input = require("koreader.canvas.input")
    local tr = input.new()
    local events = tr:events(ges, t)  -- { { src = "finger", phase =, x =, y =, t =, slot = 0 }, ... }
    input.GESTURES                    -- the gesture names to register

`t` is the event time in seconds (the host's clock). A tap with no touch
before it (a synthetic one) gives down and up. No KOReader module is
required here, so tests run it under plain Lua.
]]

local M = {}

M.GESTURES = {
  "touch", "pan", "hold_pan", "hold", "pan_release", "hold_release", "swipe", "multiswipe", "tap",
  "double_tap", "two_finger_tap", "two_finger_pan", "two_finger_swipe", "two_finger_hold",
  "two_finger_hold_pan", "two_finger_hold_release", "two_finger_pan_release", "pinch", "spread", "rotate",
}

local END = { pan_release = true, hold_release = true }
local SWIPE = { swipe = true, multiswipe = true }
local TAP = { tap = true, double_tap = true }

local T = {}
T.__index = T

function M.new()
  return setmetatable({ down = false, cancelled = false }, T)
end

local function ev(phase, p, t)
  return { src = "finger", phase = phase, x = p.x, y = p.y, t = t, slot = 0 }
end

local function pos_of(g, key)
  local p = g[key or "pos"]
  if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return nil end
  return { x = p.x, y = p.y }
end

function T:events(g, t)
  local out = {}
  if type(g) ~= "table" or type(g.ges) ~= "string" or type(t) ~= "number" then return out end
  local name = g.ges
  local p = pos_of(g)
  if name == "touch" then
    if not p then return out end
    if self.down then out[#out + 1] = ev("cancel", self.last or p, t) end
    self.down, self.cancelled, self.last = true, false, p
    out[#out + 1] = ev("down", p, t)
    return out
  end
  if name:sub(1, 4) == "two_" or name == "pinch" or name == "spread" or name == "rotate" then
    if self.down and not self.cancelled then
      out[#out + 1] = ev("cancel", self.last or p or { x = 0, y = 0 }, t)
      self.cancelled = true
    end
    -- These end with the lift (pinch, spread and rotate are sent at the lift too).
    if name:find("release", 1, true) or name:find("swipe", 1, true) or name == "two_finger_tap"
      or name == "pinch" or name == "spread" or name == "rotate" then
      self.down, self.cancelled = false, false
    end
    return out
  end
  if self.cancelled then
    -- The rest of a contact that was cancelled (by a second finger).
    if END[name] or SWIPE[name] or TAP[name] then self.down, self.cancelled = false, false end
    return out
  end
  if not p then return out end
  if name == "pan" or name == "hold_pan" then
    if not self.down then
      self.down = true
      out[#out + 1] = ev("down", pos_of(g, "start_pos") or p, t)
    end
    self.last = p
    out[#out + 1] = ev("move", p, t)
  elseif name == "hold" then
    -- The machine times a finger's hold itself, from the events' own times
    -- (KOReader's hold may come before moves that wait behind a long render);
    -- only a hold with no touch before it (a synthetic one) is passed on.
    if not self.down then
      self.down = true
      self.last = p
      out[#out + 1] = ev("down", p, t)
      out[#out + 1] = ev("hold", p, t)
    end
  elseif END[name] then
    if self.down then
      out[#out + 1] = ev("move", p, t)
      out[#out + 1] = ev("up", p, t)
    end
    self.down = false
  elseif SWIPE[name] then
    local e = pos_of(g, "end_pos") or p
    if not self.down then out[#out + 1] = ev("down", p, t) end
    out[#out + 1] = ev("move", e, t)
    out[#out + 1] = ev("up", e, t)
    self.down = false
  elseif TAP[name] then
    if not self.down then out[#out + 1] = ev("down", p, t) end
    out[#out + 1] = ev("up", p, t)
    self.down = false
  end
  return out
end

--- The contact that is down, if any, is dropped (the app closes).
function T:reset() self.down, self.cancelled, self.last = false, false, nil end

return M
