--[[
Helpers the scenarios share (tools/koreader-emulator/scenarios/*.lua). A
scenario loads them with

    local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
    local H = dofile(here .. "/lib/steps.lua")

They live in lib/, not in scenarios/ itself, because scenario.sh would play
any file there as a scenario. Nothing here requires eink.* when it loads:
the reload patch drops those modules when it reopens the app.
]]

local H = {}

--- The header's next-page arrow on a 1264x1680 screen (paper app, gallery).
H.NEXT = { 1014, 77 }

--- A pen zigzag of n strokes across w px, between y and y + h.
function H.zigzag(x, y, w, h, n)
  local c = {}
  for i = 0, n do c[#c + 1] = { x + w * i / n, (i % 2 == 0) and y or (y + h) } end
  return c
end

--- A step's fn: app:check() compares the screen with the view bitmap and the
--- view with a fresh compose; the log line gives the pixels that differ
--- (each must be 0).
function H.check(app) return (app:check()) end

--- A step list with two ways to add to it: at(t, step), and check(t, label)
--- (an H.check step).
function H.timeline()
  local steps = {}
  local function at(t, s) s.t = t; steps[#steps + 1] = s end
  local function check(t, label) at(t, { fn = H.check, label = label }) end
  return steps, at, check
end

--- A step's fn: pans the view down until the cards' bottom edge is 260 px
--- below its top, so writing lands on empty canvas below the fixtures.
function H.below_fixtures(app)
  local b = require("eink.canvas.scene").bounds(app.store.scene)
  local dy = (b.y + b.h) - (app.cam.y + 260)
  app.viewer:panBy(0, -dy)
  return string.format("view %d,%d %dx%d; moved the view down by %d", app.vrect.x, app.vrect.y, app.vrect.w,
    app.vrect.h, dy)
end

local lib = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local repo = lib .. "/../../../.."
local out = os.getenv("OPENUI_SCENARIO_OUT") or "."

--- An agent's MCP tool call (bridge/test/e2e-client.ts), in the
--- background (it may wait for the user's tap); its result goes to <out>/<log>.
function H.mcp(tool, args, log)
  os.execute("cd '" .. repo .. "/bridge' && MCP_URL=" .. (os.getenv("OPENUI_BRIDGE_URL") or "http://127.0.0.1:8796")
    .. "/mcp MCP_ARGS='" .. args .. "' node test/e2e-client.ts " .. tool .. " > '" .. out .. "/" .. log .. "' 2>&1 &")
end

--- <out>/<name> on one line (" | " for each newline), or "(no <name>)".
function H.read(name)
  local f = io.open(out .. "/" .. name, "rb")
  if not f then return "(no " .. name .. ")" end
  local s = f:read("*a")
  f:close()
  return (s:gsub("\n", " | "))
end

return H
