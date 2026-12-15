--[[
The component gallery (Tools > OpenUI gallery, hosts/koreader/gallery.lua)
on a 1264x1680 screen: one screenshot of each of its pages, turned with the
header's next arrow, then a swipe back. Nothing reaches the bridge. Run it
with SCENARIO_APP=gallery tools/koreader-emulator/scenario.sh gallery.
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")
local NEXT = H.NEXT
local steps = { { t = 3, shot = "01-page1" } }
local t = 4
for page = 2, 15 do
  steps[#steps + 1] = { t = t, tap = NEXT }
  steps[#steps + 1] = { t = t + 3, shot = string.format("%02d-page%d", page, page) }
  t = t + 4
end
steps[#steps + 1] = { t = t, swipe = "east" }
steps[#steps + 1] = { t = t + 3, shot = "16-swiped-back" }
steps[#steps + 1] = { t = t + 4, quit = true }
return steps
