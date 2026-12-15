-- Shared helpers for the test suites: module paths (core and adapters), a
-- pass/fail counter, a seeded random generator that gives the same numbers
-- under every Lua, fake KOReader bitmaps and junk values.
--
--   local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")

local L = {}

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
L.TESTS = script_dir()
L.ROOT = L.TESTS .. "/.."
package.path = L.ROOT .. "/core/?.lua;" .. L.ROOT .. "/core/?/init.lua;"
  .. L.ROOT .. "/adapters/?.lua;" .. L.ROOT .. "/adapters/?/init.lua;" .. package.path

--- A suite: ok(name, cond, detail); done(note) prints the count (with `note`,
--- optional, before the runtime) and exits 1 on failure.
function L.suite(name)
  local S = { pass = 0, fail = 0, name = name }
  function S.ok(what, cond, detail)
    if cond then
      S.pass = S.pass + 1
    else
      S.fail = S.fail + 1
      print("FAIL " .. what .. (detail ~= nil and (": " .. tostring(detail)) or ""))
    end
    return cond
  end
  function S.done(note)
    local runtime = _VERSION .. (rawget(_G, "jit") and (" / " .. rawget(_G, "jit").version) or "")
    print(string.format("%s: %d passed, %d failed  (%s)", name, S.pass, S.fail,
      note and (note .. "; " .. runtime) or runtime))
    if S.fail > 0 then os.exit(1) end
  end
  return S
end

--- Park-Miller random numbers in [0, 1), the same under every Lua.
function L.rng(seed)
  local s = math.floor(seed) % 2147483647
  if s == 0 then s = 1 end
  local r = {}
  function r.f()
    s = (s * 16807) % 2147483647
    return (s - 1) / 2147483646
  end
  --- A whole number in [a, b].
  function r.int(a, b) return a + math.floor(r.f() * (b - a + 1)) end
  --- A number in [a, b).
  function r.num(a, b) return a + r.f() * (b - a) end
  function r.pick(t) return t[r.int(1, #t)] end
  return r
end

--- Fake KOReader bitmaps for host modules tested without KOReader: pixels
--- are whole numbers in b.px (row major), 0 is paper; b:get(x, y) reads one.
--- blitFrom and alphablitFrom clip like KOReader's and count their calls
--- (b.blits, b.alphablits); alphablitFrom skips paper (0) pixels, which
--- stand for transparent ones. FB.live counts bitmaps not yet freed.
function L.fake_bitmaps()
  local FB = { COLOR_WHITE = 0, TYPE_BB8 = "bb8", TYPE_BB8A = "bb8a", live = 0 }
  local B = {}
  B.__index = B
  function FB.new(w, h, ty)
    local b = setmetatable({ w = w, h = h, type = ty, px = {} }, B)
    for i = 1, w * h do b.px[i] = 0 end
    FB.live = FB.live + 1
    return b
  end
  function FB.Color8(v) return 1000000 + v end
  function B:getWidth() return self.w end
  function B:getHeight() return self.h end
  function B:free()
    if not self.freed then FB.live = FB.live - 1 end
    self.freed = true
  end
  function B:get(x, y) return self.px[y * self.w + x + 1] end
  function B:fill(c) for i = 1, self.w * self.h do self.px[i] = c end end
  function B:paintRect(x, y, w, h, c)
    local x0, y0 = math.max(0, x), math.max(0, y)
    local x1, y1 = math.min(self.w, x + w), math.min(self.h, y + h)
    for yy = y0, y1 - 1 do
      for xx = x0, x1 - 1 do self.px[yy * self.w + xx + 1] = c end
    end
  end
  local function blit(self, src, dx, dy, sx, sy, w, h, alpha)
    assert(src ~= self, "a blit onto itself")
    assert(not src.freed and not self.freed, "a freed bitmap")
    for yy = 0, h - 1 do
      for xx = 0, w - 1 do
        local X, Y, U, V = dx + xx, dy + yy, sx + xx, sy + yy
        if X >= 0 and Y >= 0 and X < self.w and Y < self.h and U >= 0 and V >= 0 and U < src.w and V < src.h then
          local p = src.px[V * src.w + U + 1]
          if not alpha or p ~= 0 then self.px[Y * self.w + X + 1] = p end
        end
      end
    end
  end
  function B:blitFrom(src, dx, dy, sx, sy, w, h)
    self.blits = (self.blits or 0) + 1
    blit(self, src, dx, dy, sx, sy, w, h, false)
  end
  function B:alphablitFrom(src, dx, dy, sx, sy, w, h)
    self.alphablits = (self.alphablits or 0) + 1
    blit(self, src, dx, dy, sx, sy, w, h, true)
  end
  return FB
end

--- Junk values for "never raises" tests.
L.JUNK = { 0 / 0, 1 / 0, -1 / 0, "12", "x", true, false, {}, { 1, 2 }, -1e300, 1e300, -0.0 }

return L
