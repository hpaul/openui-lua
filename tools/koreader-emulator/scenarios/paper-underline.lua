--[[
Answer when I underline, in the paper app: free ink on a blank page (the
next-page arrow adds one to the empty document) is
not asked about, however long the pen stays away; a short dash under it
asks nothing either; an underline under it asks at once (the bridge's
event log then has one "ask" with "underline": true). Run it with

    SCENARIO_ANSWER_WHEN=underline SCENARIO_PORT=8798 tools/koreader-emulator/scenario.sh paper-underline
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")

-- What the bridge session is doing about asks now, for steps.log: an ask on
-- its way, or Claude's answer streaming (a page or an edit). (After the
-- underline the fake Claude answers within a second: the event log shows it.)
local function asking(app)
  local r = app.remote
  local busy = r and (r.asking or r.page or r.edit or r.editing)
  return busy and "an ask or its answer is under way" or "nothing asked"
end

return {
  { t = 2, tap = H.NEXT },
  { t = 3, shot = "01-blank" },
  { t = 4, pen = H.zigzag(120, 300, 500, 60, 10), label = "free ink" },
  { t = 10, fn = asking, label = "6 s after the writing: no ask" },
  { t = 10.5, shot = "02-not-asked" },
  { t = 11, pen = { { 120, 395 }, { 230, 396 } }, label = "a short dash under it" },
  { t = 14, fn = asking, label = "after the dash: no ask" },
  { t = 15, pen = { { 120, 400 }, { 620, 404 } }, label = "the underline" },
  { t = 24, shot = "03-answered" },
  { t = 25, quit = true },
}
