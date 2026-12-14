-- Checks for the canvas refresh planner (adapters/eink/canvas/refresh.lua):
-- pan frames never closer than PAN_FRAME_MS; drag frames hold old and new
-- places; the settle after the quiet time, after the last frame is done;
-- the clean counters; stream rects never merged with a2 frames and held
-- while things move; rects in canvas units turned into 16 px aligned screen
-- rects at any camera scale; and the plan of a scripted 10 s session, which
-- must stay exactly as written below.
--
-- Usage: luajit tests/canvas_refresh.lua   or   lua tests/canvas_refresh.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local L = require("canvas_lib")
local R = require("eink.canvas.refresh")
local C = require("eink.canvas.camera")
local G = require("eink.canvas.geom")

local S = L.suite("canvas_refresh")
local ok = S.ok

local SCREEN = { x = 0, y = 0, w = 1264, h = 1680 }
local function cam(x, y, scale) return C.new{ x = x or 0, y = y or 0, scale = scale or 1, w = 1264, h = 1600, ox = 0, oy = 80 } end

local function modes(list)
  local out = {}
  for _, e in ipairs(list) do out[#out + 1] = e.mode .. ":" .. e.kind end
  return table.concat(out, " ")
end

do -- pan pacing: one a2 frame per PAN_FRAME_MS, newest camera wins
  local p = R.new{ screen = SCREEN }
  local cm = cam()
  local sent = {}
  local t = 0
  for i = 1, 100 do -- a pan event every 10 ms for 1 s
    t = i * 0.01
    C.pan(cm, -3, 0)
    R.want(p, "pan", nil, t)
    local list = R.step(p, t, cm)
    for _, e in ipairs(list) do if e.mode == "a2" then sent[#sent + 1] = t end end
  end
  local close = 0
  for i = 2, #sent do if sent[i] - sent[i - 1] < R.T.PAN_FRAME_MS / 1000 - 1e-9 then close = close + 1 end end
  ok("pan frames never closer than PAN_FRAME_MS", close == 0 and #sent >= 3, #sent .. " frames, " .. close .. " too close")
  ok("the first frame goes at once", sent[1] == 0.01)
  local list
  R.want(p, "end", nil, 1.0)
  local _, nxt = R.step(p, 1.0, cm)
  list, nxt = R.step(p, nxt, cm)
  ok("the last pan frame still goes", modes(list) == "a2:pan", modes(list))
  local last_frame = sent[#sent] > 0.9 and sent[#sent] or 0
  ok("settle waits PAN_SETTLE and one frame time after the last frame",
    nxt and nxt >= 1.0 + R.T.PAN_SETTLE - 1e-9 and nxt >= last_frame + R.T.PAN_FRAME_MS / 1000 - 1e-9, nxt)
  list = R.step(p, nxt, cm)
  ok("then one partial of the view", modes(list) == "partial:settle" and list[1].rect.y == 80 and list[1].rect.h == 1600, modes(list))
  ok("then nothing waits", select(2, R.step(p, nxt + 1, cm)) == nil)
end

do -- no settle while the finger rests mid-pan (no "end")
  local p = R.new{ screen = SCREEN }
  local cm = cam()
  R.want(p, "pan", nil, 0)
  R.step(p, 0, cm)
  local list = R.step(p, 5, cm)
  ok("no settle without the end of the motion", #list == 0)
end

do -- drag frames: union of old and new, paced
  local p = R.new{ screen = SCREEN }
  local cm = cam(0, 0)
  R.want(p, "drag", { x = 100, y = 100, w = 300, h = 200 }, 0)
  local list = R.step(p, 0, cm)
  ok("drag frame at once", modes(list) == "a2:drag")
  R.want(p, "drag", { x = 100, y = 100, w = 350, h = 200 }, 0.05)
  R.want(p, "drag", { x = 140, y = 100, w = 350, h = 220 }, 0.1)
  list = R.step(p, 0.1, cm)
  ok("not before DRAG_FRAME_MS", #list == 0)
  list = R.step(p, 0.19, cm)
  local r = list[1] and list[1].rect
  ok("the next frame holds every rect asked for", r and r.x <= 100 and r.x + r.w >= 490 and r.y <= 180 and r.y + r.h >= 400, r and (r.x .. "," .. r.y .. "," .. r.w .. "," .. r.h))
  R.want(p, "end", nil, 0.2)
  list = R.step(p, 0.2 + R.T.PAN_SETTLE, cm)
  ok("a drag settles with ui of the swept area", modes(list) == "ui:settle" and list[1].rect.x <= 100, modes(list))
end

do -- clean counters: every CLEAN_EVERY-th drag settle is a partial; every FLASH_EVERY-th partial a flashui
  local p = R.new{ screen = SCREEN }
  local cm = cam()
  local seen = {}
  local t = 0
  for i = 1, 40 do
    t = t + 1
    R.want(p, i % 2 == 0 and "pan" or "drag", i % 2 == 0 and nil or { x = 0, y = 0, w = 100, h = 100 }, t)
    R.step(p, t, cm)
    R.want(p, "end", nil, t + 0.01)
    local list = R.step(p, t + 0.5, cm)
    for _, e in ipairs(list) do seen[#seen + 1] = e.mode end
  end
  local partials, flashes, uis = 0, 0, 0
  for _, m in ipairs(seen) do
    if m == "partial" then partials = partials + 1 elseif m == "flashui" then flashes = flashes + 1 elseif m == "ui" then uis = uis + 1 end
  end
  -- 20 pans: partials; 20 drags: 5 of them partial (every 4th), 15 ui. 25 partial-kind, every 20th flashui.
  ok("drag settles: 15 ui, 5 upgraded", uis == 15, uis)
  ok("partials and one flashui", partials + flashes == 25 and flashes == 1, partials .. "/" .. flashes)
  local p2 = R.new{ screen = SCREEN }
  R.want(p2, "clean", nil, 0)
  ok("a manual clean is a flashui at once", modes(R.step(p2, 0, cm)) == "flashui:clean")
end

do -- stream and ink never merge with a2 frames; stream is held while things move
  local p = R.new{ screen = SCREEN }
  local cm = cam()
  R.want(p, "pan", nil, 0)
  R.want(p, "stream", { x = 10, y = 10, w = 100, h = 100 }, 0)
  R.want(p, "ink", { x = 600, y = 600, w = 30, h = 30 }, 0)
  local list = R.step(p, 0, cm)
  ok("ink fast, the pan a2, the stream held", modes(list) == "fast:ink a2:pan", modes(list))
  R.want(p, "stream", { x = 3000, y = 3000, w = 100, h = 100 }, 0.1)
  R.want(p, "end", nil, 0.3)
  list = R.step(p, 1, cm)
  ok("after the settle the held stream inside the view is covered and the off-screen one dropped", modes(list) == "partial:settle", modes(list))
  R.want(p, "stream", { x = 10, y = 10, w = 100, h = 100 }, 2)
  R.want(p, "stream", { x = 50, y = 50, w = 100, h = 100 }, 2)
  R.want(p, "stream", { x = 900, y = 900, w = 100, h = 100 }, 2)
  list = R.step(p, 2, cm)
  ok("when nothing moves: ui, overlapping rects merged", modes(list) == "ui:stream ui:stream", modes(list))
  -- A drag settle covers only its swept area: a held stream elsewhere goes after it.
  R.want(p, "drag", { x = 0, y = 0, w = 200, h = 200 }, 3)
  R.step(p, 3, cm)
  R.want(p, "stream", { x = 800, y = 800, w = 100, h = 100 }, 3.1)
  ok("held during the drag", #R.step(p, 3.1, cm) == 0)
  R.want(p, "end", nil, 3.2)
  list = R.step(p, 3.6, cm)
  ok("after the drag settle, the held stream outside it", modes(list) == "ui:settle ui:stream", modes(list))
end

do -- canvas rects go through the camera; screen rects do not; alignment
  local r = L.rng(501)
  local bad, big = 0, 0
  for _ = 1, 3000 do
    local p = R.new{ screen = SCREEN }
    local cm = cam(r.int(-2000, 2000), r.int(-2000, 2000), r.pick({ 1, 1, 0.5, 2, 1.5 }))
    local rect = { x = r.num(-3000, 3000), y = r.num(-3000, 3000), w = r.num(1, 600), h = r.num(1, 600) }
    R.want(p, "ink", rect, 0)
    local list = R.step(p, 0, cm)
    local want = G.intersect(C.rect_to_screen(cm, rect), C.screen_view(cm))
    if (want == nil) ~= (#list == 0) then bad = bad + 1 end
    if want and list[1] then
      local a = list[1].rect
      if a.x % 16 ~= 0 or a.y % 16 ~= 0 or a.w % 16 ~= 0 or a.h % 16 ~= 0 then bad = bad + 1 end
      if not G.inside(want, a) then bad = bad + 1 end
      if a.w > want.w + 30 or a.h > want.h + 30 then big = big + 1 end
    end
  end
  ok("canvas rects through the camera: covered, aligned, clipped to the view", bad == 0, bad)
  ok("never more than 30 px larger per axis", big == 0, big)
  local p = R.new{ screen = SCREEN }
  R.want(p, "ink", { x = 5, y = 5, w = 20, h = 20 }, 0, "screen")
  local list = R.step(p, 0, cam(5000, 5000))
  ok("screen rects ignore the camera and may cover the header", list[1] and list[1].rect.x == 0 and list[1].rect.y == 0 and list[1].rect.w == 32)
end

do -- junk never raises
  local raised = 0
  for _, j in ipairs(L.JUNK) do
    local good = pcall(function()
      local p = R.new{ screen = j, grid = j, T = { PAN_FRAME_MS = j } }
      R.want(p, j, j, j, j)
      R.want(p, "pan", { x = j, y = j, w = j, h = j }, 0)
      R.want(p, "ink", j, 0)
      R.step(p, j, j)
      R.step(p, 1, cam())
      R.next(p)
    end)
    if not good then raised = raised + 1 end
  end
  ok("junk never raises", raised == 0, raised)
end

-- A scripted 10 s session: pan for a second, write, a stream arrives, drag a
-- card, more pans and a clean. The plan must stay exactly this.
local EXPECTED = [[
0.00 a2 pan 0,80,1264,1600
0.26 a2 pan 0,80,1264,1600
0.52 a2 pan 0,80,1264,1600
0.78 a2 pan 0,80,1264,1600
1.04 a2 pan 0,80,1264,1600
1.30 partial settle 0,80,1264,1600
2.00 fast ink 400,496,32,32
2.10 fast ink 416,496,48,32
3.00 ui stream 96,176,512,304
4.00 a2 drag 96,592,432,336
4.19 a2 drag 96,592,576,336
4.39 a2 drag 240,592,592,336
4.58 a2 drag 400,592,528,336
4.78 ui settle 96,592,832,336
6.00 a2 pan 0,80,1264,1600
6.26 a2 pan 0,80,1264,1600
6.52 a2 pan 0,80,1264,1600
6.78 a2 pan 0,80,1264,1600
7.04 a2 pan 0,80,1264,1600
7.30 a2 pan 0,80,1264,1600
7.56 a2 pan 0,80,1264,1600
7.82 a2 pan 0,80,1264,1600
8.08 a2 pan 0,80,1264,1600
8.34 partial settle 0,80,1264,1600
9.00 flashui clean 0,80,1264,1600
]]

do
  local p = R.new{ screen = SCREEN }
  local cm = cam(0, 0)
  local lines = {}
  local events = {}
  local function at(t, f) events[#events + 1] = { t = t, f = f } end
  for i = 0, 99 do at(i * 0.01, function(t) C.pan(cm, -2, 0); R.want(p, "pan", nil, t) end) end
  at(1.0, function(t) R.want(p, "end", nil, t) end)
  at(2.0, function(t) R.want(p, "ink", { x = 400 + cm.x, y = 420 + cm.y, w = 30, h = 20 }, t) end)
  at(2.1, function(t) R.want(p, "ink", { x = 430 + cm.x, y = 420 + cm.y, w = 30, h = 20 }, t) end)
  at(3.0, function(t) R.want(p, "stream", { x = 100 + cm.x, y = 100 + cm.y, w = 500, h = 300 }, t) end)
  for i = 0, 50 do
    at(4.0 + i * 0.01, function(t)
      local x = 100 + i * 8 + cm.x
      R.want(p, "drag", { x = x, y = 520 + cm.y, w = 420, h = 320 }, t)
      if i > 0 then R.want(p, "drag", { x = x - 8, y = 520 + cm.y, w = 420, h = 320 }, t) end
    end)
  end
  at(4.51, function(t) R.want(p, "end", nil, t) end)
  for i = 0, 199 do at(6.0 + i * 0.01, function(t) C.pan(cm, 0, -1); R.want(p, "pan", nil, t) end) end
  at(6.95, function(t) R.want(p, "stream", { x = 1000 + cm.x, y = 600 + cm.y, w = 200, h = 200 }, t) end)
  at(7.99, function(t) R.want(p, "end", nil, t) end)
  at(9.0, function(t) R.want(p, "clean", nil, t) end)
  -- Run on a 10 ms tick, stepping when the planner asks.
  local k = 1
  for tick = 0, 1000 do
    local t = tick / 100
    while events[k] and events[k].t <= t + 1e-9 do
      events[k].f(t)
      k = k + 1
    end
    local nxt = R.next(p)
    if nxt and nxt <= t + 1e-9 then
      local list = R.step(p, t, cm)
      for _, e in ipairs(list) do
        lines[#lines + 1] = string.format("%.2f %s %s %d,%d,%d,%d", t, e.mode, e.kind, e.rect.x, e.rect.y, e.rect.w, e.rect.h)
      end
    end
  end
  local got = table.concat(lines, "\n") .. "\n"
  ok("scripted 10 s session plan unchanged", got == EXPECTED, "\n" .. got)
end

do -- flash: after a drop (or a delete) one refresh of the whole view, in the pan settle's mode
  local p = R.new{ screen = SCREEN, settle_pan = "flashui" }
  local cm = cam()
  R.want(p, "drag", { x = 100, y = 100, w = 300, h = 200 }, 0)
  R.step(p, 0, cm)
  R.want(p, "drag", { x = 140, y = 120, w = 300, h = 200 }, 0.5)
  R.want(p, "end", nil, 0.5)
  R.want(p, "flash", nil, 0.5)
  R.want(p, "ui", { x = 140, y = 120, w = 300, h = 200 }, 0.5)
  local all = {}
  local t = 0.5
  for _ = 1, 10 do
    local list, nxt = R.step(p, t, cm)
    for _, e in ipairs(list) do all[#all + 1] = e end
    if not nxt then break end
    t = math.max(t + 0.01, nxt)
  end
  local flashes, settles, uis = 0, 0, 0
  for _, e in ipairs(all) do
    if e.kind == "flash" then
      if e.mode == "flashui" and e.rect.x == 0 and e.rect.y == 80 and e.rect.w == 1264 and e.rect.h == 1600 then
        flashes = flashes + 1
      end
    elseif e.kind == "settle" then settles = settles + 1
    elseif e.mode == "ui" then uis = uis + 1 end
  end
  ok("a drop: one flashui of the view rect, in place of the drag settle, covering the ui rects", flashes == 1
    and settles == 0 and uis == 0, modes(all))
  -- With nothing moving (a delete): the flash goes at once; "ui" and "partial" settings use their mode.
  for _, mode in ipairs({ "ui", "partial", "flashui" }) do
    local q = R.new{ screen = SCREEN, settle_pan = mode }
    R.want(q, "ui", { x = 10, y = 10, w = 50, h = 50 }, 1)
    R.want(q, "flash", nil, 1)
    ok("a flash with nothing moving: wakes at once (" .. mode .. ")", R.next(q) ~= nil and R.next(q) <= 1)
    local list = R.step(q, 1, cm)
    ok("a flash with nothing moving: one " .. mode .. " of the view, nothing else", #list == 1
      and list[1].mode == mode and list[1].kind == "flash" and list[1].rect.h == 1600, modes(list))
  end
end

do -- spin: the spinner's a2 frame goes through the planner, so a pan right after it waits (one frame in flight)
  local p = R.new{ screen = SCREEN }
  local cm = cam()
  ok("spin is a kind", R.want(p, "spin", { x = 100, y = 100, w = 40, h = 40 }, 1.0) == true)
  local list = R.step(p, 1.0, cm)
  ok("a spinner frame at once when nothing moves: a2 of its rect only", modes(list) == "a2:spin"
    and list[1].rect.w <= 64 and list[1].rect.h <= 64, modes(list))
  R.want(p, "pan", nil, 1.01)
  local nxt
  list, nxt = R.step(p, 1.01, cm)
  ok("a pan right after a spinner frame waits for it", modes(list) == "" and nxt and nxt >= 1.0 + R.T.DRAG_FRAME_MS / 1000 - 1e-9,
    modes(list) .. " " .. tostring(nxt))
  list = R.step(p, nxt, cm)
  ok("then the pan frame", modes(list) == "a2:pan", modes(list))
  R.want(p, "spin", { x = 100, y = 100, w = 40, h = 40 }, nxt + 0.01)
  list = R.step(p, nxt + 0.01, cm)
  ok("no spinner frame while a pan is on", modes(list) == "", modes(list))
  R.want(p, "end", nil, nxt + 0.02)
  local t = nxt + 0.02
  for _ = 1, 10 do
    local l, n2 = R.step(p, t, cm)
    for _, e in ipairs(l) do list[#list + 1] = e end
    if not n2 then break end
    t = math.max(t, n2)
  end
  ok("after the pan's settle, the spinner frame goes", modes(list):match("settle") and modes(list):match("a2:spin$"), modes(list))
end

S.done()
