--[[
The canvas benchmark and acceptance run, on the device, inside KOReader
(plan §9.5; phases P0-device and P3). It runs while OpenUI canvas is open,
started by tools/kobo/bench.sh over SSH (a request file the app looks for),
and takes over the screen for one to three minutes.

What it measures (all times in ms, from KOReader's CLOCK_MONOTONIC):
  1. refresh timing through KOReader's own framebuffer code: Screen:refreshA2
     (A2), refreshFast (DU), refreshUI (AUTO), refreshPartial (GLR16 on the
     Kobo), refreshFlashUI and refreshFull (GC16), each on 128 x 128,
     608 x 608, the canvas view and the whole screen; every run turns the
     rect black or white first, so pixels really change. "call" is the time
     the refresh call takes (submit; the partial and full ones block until
     done), "done" adds Screen:refreshWaitForLast();
  2. card render: layout + paint of each card into a grey bitmap, and the
     blit of a view-sized grey bitmap into the screen's type;
  3. pan compose: 100 frames of a scripted pan over 500 cards (shift +
     strips, eink.canvas.compose), no refresh;
  4. pan frames on the panel: frames paced at PAN_FRAME_MS like the app
     (compose, copy, refreshA2, no wait), then back-to-back frames that wait
     for each A2 to finish: the A2 frame period of the view in KOReader,
     which sets PAN_FRAME_MS;
  5. the settle after A2 frames, "partial" against "ui": 10 paced A2 frames,
     then the settle refresh, then PHOTO_HOLD seconds to photograph the
     screen (the result file says when);
  6. memory: Lua heap and cached card bitmaps.

Results go line by line to <data dir>/openui-bench/result.txt (bench.sh
prints them as they come) and to KOReader's log, and the file is copied to
result-<time>.txt at the end.

The request file's text may set: runs=N (refresh runs per mode and size,
default RUNS), photo=S (seconds to hold each settle for a photo, default
PHOTO_HOLD), skip=refresh,render,compose,frames,settle (sections to skip).

    require("koreader.canvas.bench").run{ app =, request = text, dir =, done = fn }
]]

local G = require("eink.canvas.geom")
local C = require("eink.canvas.camera")
local S = require("eink.canvas.scene")
local R = require("eink.canvas.refresh")
local A = require("eink.canvas.arrange")
local card = require("koreader.canvas.card")
local render = require("koreader.canvas.render")

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")
local Screen = Device.screen

local floor, max, min = math.floor, math.max, math.min

local B = {}

B.RUNS = 6
B.PHOTO_HOLD = 6       -- s per settle photo
B.CARDS = 500          -- cards on the compose benchmark's canvas
B.COMPOSE_FRAMES = 100
B.PACED_FRAMES = 12
B.WAIT_FRAMES = 10
B.SETTLE_FRAMES = 10
B.STEP = 140           -- px the content moves per paced frame (a brisk finger)
B.MODES = {
  { "A2", "refreshA2" }, { "DU", "refreshFast" }, { "AUTO", "refreshUI" },
  { "GLR16 partial", "refreshPartial" }, { "flashui", "refreshFlashUI" }, { "GC16 full", "refreshFull" },
}

local function ms() return time.to_ms(time.monotonic()) end

local function stats(list)
  local v = {}
  for i, x in ipairs(list) do v[i] = x end
  table.sort(v)
  local n = #v
  if n == 0 then return { n = 0, p50 = 0, p90 = 0, p95 = 0, max = 0, min = 0 } end
  local function q(p) return v[max(1, math.ceil(n * p))] end
  return { n = n, p50 = q(0.5), p90 = q(0.9), p95 = q(0.95), max = v[n], min = v[1] }
end

local function parse(text)
  local o = {}
  for k, v in tostring(text or ""):gmatch("(%w+)%s*=%s*([%w,%.]+)") do o[k] = v end
  local skip = {}
  for s in (o.skip or ""):gmatch("[^,]+") do skip[s] = true end
  return { runs = tonumber(o.runs) or B.RUNS, photo = tonumber(o.photo) or B.PHOTO_HOLD, skip = skip }
end

function B.run(opts)
  local app, dir = opts.app, opts.dir
  os.execute("mkdir -p '" .. dir .. "'")
  local path = dir .. "/result.txt"
  local f = io.open(path, "w")
  local t_start = ms()
  local function out(fmt, ...)
    local line = string.format(fmt, ...)
    logger.info("openui bench:", line)
    if f then
      f:write(string.format("%8.1f  %s\n", (ms() - t_start) / 1000, line))
      f:flush()
    end
  end
  local o = parse(opts.request)
  local co = coroutine.create(function() B.body(app, o, out) end)
  local function finish(err)
    if err then out("ERROR %s", tostring(err)) end
    out("END")
    if f then f:close() end
    os.execute(string.format("cp '%s' '%s/result-%s.txt'", path, dir, os.date("%Y%m%dT%H%M%S")))
    app.viewer:recompose()
    UIManager:setDirty(app, "full")
    if opts.done then opts.done() end
  end
  local function step()
    if app.closed then return finish("the app was closed") end
    local ok, wait = coroutine.resume(co)
    if not ok then return finish(debug.traceback(co, wait)) end
    if coroutine.status(co) == "dead" then return finish() end
    UIManager:scheduleIn(wait or 0, step)
  end
  UIManager:scheduleIn(0.5, step)
end

-- Gives KOReader a turn for `s` seconds.
local function pause(s) coroutine.yield(s or 0.02) end

function B.body(app, o, out)
  local v = app.vrect
  local W, H = Screen:getWidth(), Screen:getHeight()
  local ok_ver, ver = pcall(function() return require("version"):getCurrentRevision() end)
  out("device %s, screen %dx%d, buffer type %s, KOReader %s, %s", tostring(Device.model), W, H,
    tostring(Screen.bb:getType()), ok_ver and tostring(ver) or "?", jit and jit.version or _VERSION)
  out("view %d,%d %dx%d; %d cards; app settle %s; PAN_FRAME_MS %d, PAN_SETTLE %.2f s; runs %d",
    v.x, v.y, v.w, v.h, S.count(app.store.scene), app.viewer.settle, R.T.PAN_FRAME_MS, R.T.PAN_SETTLE, o.runs)

  local black, white = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
  local sizes = {
    { "128x128", { x = 400, y = 400, w = 128, h = 128 } },
    { "608x608", { x = 320, y = 400, w = 608, h = 608 } },
    { "view", { x = v.x, y = v.y, w = v.w, h = v.h } },
    { "screen", { x = 0, y = 0, w = W, h = H } },
  }

  -- 1. Refresh timing ---------------------------------------------------------------------
  if not o.skip.refresh then
    out("== 1. refresh timing in KOReader (ms; call = the refresh call, done = + refreshWaitForLast) ==")
    for _, m in ipairs(B.MODES) do
      local line = {}
      for _, sz in ipairs(sizes) do
        local r = sz[2]
        local calls, dones = {}, {}
        Screen:refreshWaitForLast()
        for i = 1, o.runs do
          Screen.bb:paintRect(r.x, r.y, r.w, r.h, i % 2 == 1 and black or white)
          local t0 = ms()
          Screen[m[2]](Screen, r.x, r.y, r.w, r.h)
          local t1 = ms()
          Screen:refreshWaitForLast()
          local t2 = ms()
          calls[#calls + 1], dones[#dones + 1] = t1 - t0, t2 - t0
          pause(0.05)
        end
        local c, d = stats(calls), stats(dones)
        line[#line + 1] = string.format("%s call %.1f done %.1f (p90 %.1f)", sz[1], c.p50, d.p50, d.p90)
      end
      out("%-14s %s", m[1], table.concat(line, " | "))
    end
    Screen.bb:paintRect(0, 0, W, H, white)
    Screen:refreshFull(0, 0, W, H)
    Screen:refreshWaitForLast()
  end

  -- 2. Card render and the grey -> screen blit ------------------------------------------
  local samples = {}
  if not o.skip.render then
    out("== 2. card render (layout + paint into a grey bitmap) ==")
    local lays, paints, totals = {}, {}, {}
    for i, c in ipairs(app.store.scene.cards) do
      if i > 30 then break end
      local t0 = ms()
      local okl, lay = pcall(card.layout, c, app.library)
      local t1 = ms()
      if okl then
        local copy = { id = c.id, x = c.x, y = c.y, w = lay.w, h = lay.h, bleed = c.bleed, size = c.size, page = c.page }
        local okp, bb = pcall(card.paint, copy, lay)
        local t2 = ms()
        if okp then
          lays[#lays + 1], paints[#paints + 1], totals[#totals + 1] = t1 - t0, t2 - t1, t2 - t0
          out("card %-14s %4dx%-5d layout %6.1f paint %6.1f", c.id, lay.w, lay.h, t1 - t0, t2 - t1)
          if #samples < 12 then samples[#samples + 1] = { bb = bb, w = copy.w, h = copy.h, bleed = c.bleed } else bb:free() end
        end
      end
      pause()
    end
    local a, b, t = stats(lays), stats(paints), stats(totals)
    out("cards %d: layout p50 %.1f p95 %.1f | paint p50 %.1f p95 %.1f | total p50 %.1f p95 %.1f max %.1f (pass: p95 <= 120)",
      t.n, a.p50, a.p95, b.p50, b.p95, t.p50, t.p95, t.max)
    local grey = Blitbuffer.new(v.w, v.h, Blitbuffer.TYPE_BB8)
    grey:fill(white)
    local dst = Blitbuffer.new(v.w, v.h, Screen.bb:getType())
    local blits = {}
    for _ = 1, 20 do
      local t0 = ms()
      dst:blitFrom(grey, 0, 0, 0, 0, v.w, v.h)
      blits[#blits + 1] = ms() - t0
    end
    grey:free()
    dst:free()
    local bs = stats(blits)
    out("grey -> screen type blit of the view: p50 %.1f max %.1f (pass: <= 15)", bs.p50, bs.max)
    pause()
  end

  -- 3. Pan compose over a big canvas ------------------------------------------------------
  if not o.skip.compose and #samples > 0 then
    out("== 3. pan compose, %d cards, %d frames (no refresh) ==", B.CARDS, B.COMPOSE_FRAMES)
    local scene = S.new()
    local list = {}
    for i = 1, B.CARDS do
      local s = samples[(i - 1) % #samples + 1]
      list[i] = { w = s.w, h = s.h, bleed = s.bleed, s = s }
    end
    local spots = A.columns(list, { cols = 20 })
    local bmp = {}
    for i, e in ipairs(list) do
      local c = S.add(scene, { id = "b" .. i, x = spots[i].x, y = spots[i].y, w = e.w, h = e.h, bleed = e.bleed })
      if c then bmp[c.id] = e.s.bb end
    end
    local fake = { get = function(_, c) return bmp[c.id] end }
    local view = render.new{ BB = Blitbuffer, type = Screen.bb:getType(), scene = scene, cache = fake }
    local cam = C.new{ x = 0, y = 0, w = v.w, h = v.h, ox = v.x, oy = v.y }
    view:full(cam)
    local t, strips, blits = {}, 0, 0
    for k = 1, B.COMPOSE_FRAMES do
      -- A wandering finger: 60-200 px per frame, turning slowly.
      local a = k * 0.35
      local step = 60 + (k * 37) % 140
      cam.x = floor(cam.x + math.cos(a) * step + 0.5)
      cam.y = floor(cam.y + math.sin(a) * step * 0.8 + 0.5)
      local t0 = ms()
      local st = view:pan_to(cam)
      t[#t + 1] = ms() - t0
      strips, blits = strips + st.strips, blits + st.blits
      if k % 10 == 0 then pause() end
    end
    view:free()
    local s = stats(t)
    out("compose per frame: p50 %.1f p95 %.1f max %.1f ms; %.1f strips and %.1f card blits per frame (pass: p95 <= 40)",
      s.p50, s.p95, s.max, strips / B.COMPOSE_FRAMES, blits / B.COMPOSE_FRAMES)
  end
  for _, s in ipairs(samples) do s.bb:free() end

  -- 4 and 5 use the app's own view and camera; they are put back at the end.
  local vw, cam = app.viewer, app.cam
  local home = { x = cam.x, y = cam.y }
  local rect = G.align({ x = v.x, y = v.y, w = v.w, h = v.h }, G.GRID, { x = 0, y = 0, w = W, h = H })
  local function go_home()
    cam.x, cam.y = home.x, home.y
    app.view:full(cam)
    app:present(rect)
    Screen:refreshFull(rect.x, rect.y, rect.w, rect.h)
    Screen:refreshWaitForLast()
  end
  local function frame(dy)
    cam.y = cam.y + dy
    C.clamp(cam, S.bounds(app.store.scene))
    cam.x, cam.y = floor(cam.x + 0.5), floor(cam.y + 0.5)
    local t0 = ms()
    app.view:pan_to(cam)
    local t1 = ms()
    app:present(rect)
    local t2 = ms()
    Screen:refreshA2(rect.x, rect.y, rect.w, rect.h)
    local t3 = ms()
    return t1 - t0, t2 - t1, t3 - t2
  end
  -- The direction with room: down, unless the canvas ends below.
  local b = S.bounds(app.store.scene) or { y = 0, h = 0 }
  local dir = (cam.y + v.h + B.STEP * 12 < b.y + b.h) and 1 or -1

  if not o.skip.frames then
    out("== 4. pan frames on the panel (view %dx%d) ==", rect.w, rect.h)
    go_home()
    local comp, copy, call, gaps = {}, {}, {}, {}
    local last
    for _ = 1, B.PACED_FRAMES do
      local t0 = ms()
      if last then gaps[#gaps + 1] = t0 - last end
      last = t0
      local a, c, d = frame(dir * B.STEP)
      comp[#comp + 1], copy[#copy + 1], call[#call + 1] = a, c, d
      local used = ms() - t0
      pause(max(0, R.T.PAN_FRAME_MS - used) / 1000)
    end
    local tw = ms()
    Screen:refreshWaitForLast()
    local tail = ms() - tw
    local a, c, d, g = stats(comp), stats(copy), stats(call), stats(gaps)
    out("paced at %d ms: compose p50 %.1f p95 %.1f | copy to screen p50 %.1f | refreshA2 call p50 %.1f max %.1f | "
      .. "frame gap p50 %.0f | last frame still busy %.0f ms after the run (pass: compose p95 <= 40)",
      R.T.PAN_FRAME_MS, a.p50, a.p95, c.p50, d.p50, d.max, g.p50, tail)
    go_home()
    local periods = {}
    for _ = 1, B.WAIT_FRAMES do
      local t0 = ms()
      frame(dir * B.STEP)
      Screen:refreshWaitForLast()
      periods[#periods + 1] = ms() - t0
      pause()
    end
    local p = stats(periods)
    out("back to back, each A2 waited for: frame period p50 %.0f p90 %.0f max %.0f ms (pass: p50 <= 270; sets PAN_FRAME_MS)",
      p.p50, p.p90, p.max)
  end

  -- 5. Settle after A2 frames: partial against ui --------------------------------------------
  if not o.skip.settle then
    out("== 5. settle after %d A2 frames: partial against ui (photograph each) ==", B.SETTLE_FRAMES)
    for _, mode in ipairs({ "partial", "ui" }) do
      go_home()
      for _ = 1, B.SETTLE_FRAMES do
        local t0 = ms()
        frame(dir * B.STEP)
        pause(max(0, R.T.PAN_FRAME_MS - (ms() - t0)) / 1000)
      end
      pause(R.T.PAN_SETTLE)
      Screen:refreshWaitForLast()
      local t0 = ms()
      if mode == "partial" then
        Screen:refreshPartial(rect.x, rect.y, rect.w, rect.h)
      else
        Screen:refreshUI(rect.x, rect.y, rect.w, rect.h)
      end
      local t1 = ms()
      Screen:refreshWaitForLast()
      local t2 = ms()
      out("settle %-7s call %.0f done %.0f ms. PHOTO NOW: settle=%s, the screen holds for %d s", mode, t1 - t0, t2 - t0,
        mode, o.photo)
      pause(o.photo)
    end
  end

  -- 6. Memory --------------------------------------------------------------------------------
  collectgarbage()
  local cs = app.cache:stats()
  out("== 6. memory: Lua heap %.1f MB; %d card bitmaps cached, %.1f MB ==", collectgarbage("count") / 1024, cs.count,
    cs.bytes / 1048576)
  cam.x, cam.y = home.x, home.y
  vw:recompose()
end

return B
