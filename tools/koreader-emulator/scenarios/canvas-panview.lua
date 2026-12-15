--[[
OpenUI canvas: an agent moves the user's view (pan_view, demo 14 Dec), end
to end on a 1264x1680 screen, on a fresh canvas of the fixture pages, with
a private bridge (no real Claude is called). Run it with

    SCENARIO_PORT=8798 tools/koreader-emulator/scenario.sh canvas-panview

  1. pan_view dx 0, dy 1400 (an agent over MCP, test/e2e-client.ts): the
     view glides down in a few A2 pan frames, then one flashing settle; the
     tool's result (the view it shows now) is in mcp-pan1.log;
  2. pan_view x, y with glide false: one A2 frame, then the settle
     (mcp-pan2.log);
  3. a finger held on the screen: pan_view is refused, with why, and the
     view stays (mcp-pan3.log). The finger rests on a card long enough to
     pick it up, so the two A2 frames after it are the selection's.

After each pan app:check() compares the screen with the view bitmap and the
view with a fresh compose; each must show 0 pixels differing. Every
framebuffer refresh is counted by mode, per step.
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")
local Screen = require("device").screen

local seen = {}
local function count_refreshes(app)
  for _, name in ipairs({ "refreshA2", "refreshFast", "refreshUI", "refreshPartial", "refreshFlashUI", "refreshFull" }) do
    local orig = Screen[name]
    Screen[name] = function(self, ...)
      seen[#seen + 1] = name:gsub("^refresh", "")
      return orig(self, ...)
    end
  end
  return string.format("counting framebuffer refreshes; view %d,%d %dx%d", app.vrect.x, app.vrect.y, app.vrect.w,
    app.vrect.h)
end

-- The refreshes since the last call, in order, and the camera.
local function since(what)
  return function(app)
    local list = table.concat(seen, ",")
    seen = {}
    return string.format("%s: camera %d,%d; refreshes %s", what, app.cam.x, app.cam.y, list == "" and "none" or list)
  end
end

local function call(tool, args, log)
  return function()
    H.mcp(tool, args, log)
    return tool .. " " .. args
  end
end

local function result(log, what)
  return function(app)
    return string.format("%s: camera %d,%d; result: %s", what, app.cam.x, app.cam.y, H.read(log))
  end
end

local finger = { x = 640, y = 900 }

local steps, at, check = H.timeline()
at(6, { fn = count_refreshes })
check(7, "first view")
at(8, { fn = since("before") })
at(9, { fn = call("pan_view", '{"dx":0,"dy":1400}', "mcp-pan1.log") })
at(13, { fn = since("after the glide") })
at(13.5, { fn = result("mcp-pan1.log", "pan_view glide") })
check(14, "after the glide")
at(14.5, { shot = "01-after-glide" })
at(15, { fn = call("pan_view", '{"x":900,"y":500,"glide":false}', "mcp-pan2.log") })
at(19, { fn = since("after the jump") })
at(19.5, { fn = result("mcp-pan2.log", "pan_view jump") })
check(20, "after the jump")
at(20.5, { shot = "02-after-jump" })
at(21, { fn = function(app)
  app.viewer:input({ src = "finger", phase = "down", x = finger.x, y = finger.y, t = app.viewer.now(), slot = 0 })
  return "a finger down on the screen"
end })
at(21.2, { fn = call("pan_view", '{"dx":300,"dy":0}', "mcp-pan3.log") })
at(25, { fn = result("mcp-pan3.log", "pan_view while the finger is down") })
at(25.2, { fn = function(app)
  app.viewer:input({ src = "finger", phase = "up", x = finger.x, y = finger.y, t = app.viewer.now(), slot = 0 })
  return "the finger lifts"
end })
at(27, { fn = since("after the refusal") })
check(27.5, "after the refusal")
at(28, { quit = true })
return steps
