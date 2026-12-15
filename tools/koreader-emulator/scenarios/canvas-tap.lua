--[[
OpenUI canvas: taps on interactive components (user, 15 Dec), end to end
on a 1264x1680 screen, with a private bridge whose Claude is
bridge/test/fake-claude.ts (it answers with canvas-tap-answer.txt).
Run it with

    OPENUI_CANVAS_CARDS=2 FAKE_CLAUDE_DELAY_MS=150 SCENARIO_PORT=8798 \
      tools/koreader-emulator/scenario.sh canvas-tap

  1. below the fixtures, Claude's answer card "tap-ans" with an Accordion
     (its first item open), Tabs and a list row with an action but no
     label; card "tap-under" right under it (the card gap), "tap-aside"
     beside it;
  2. a finger tap on the second item's title opens it: the card grows and
     "tap-under" is pushed down (D5); "tap-aside" stays;
  3. the same tap closes it: the card shrinks and "tap-under" is pulled
     back up by the height lost;
  4. a finger tap on the second tab: it shows, the cards below follow;
  5. a pen tap on the first item's title opens it again (no ink, no ask);
  6. a finger tap on the list row: a press, the next turn (an ask); the
     stand-in Claude's answer comes as a card;
  7. a close and reopen: the folds and the tab shown come back.

After each step app:check() compares the screen with the view bitmap and
the view with a fresh compose; each must show 0 pixels differing.
]]
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")

local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")

local ANS = 'root = Card([acc, tabs, list])\n'
  .. 'acc = Accordion([AccordionItem("a", "What to bring", [TextContent("Water, a rain jacket and a torch for the tunnels.")]), '
  .. 'AccordionItem("b", "How long it takes", [TextContent("About four hours there and back."), '
  .. 'TextContent("Start early: the path is in the shade until noon."), TextContent("The last bus leaves at 17:40.")])])\n'
  .. 'tabs = Tabs([TabItem("m", "Morning", [TextContent("Cool and clear.")]), TabItem("e", "Evening", '
  .. '[TextContent("Clouds come up the valley."), TextContent("Take a warm layer.")])])\n'
  .. 'list = ListBlock([ListItem("Plan the walk", "a row with an action", null, null, @ToAssistant("Plan the walk"))])\n'
local UNDER = 'root = Card([t])\nt = TextContent("A card right under the answer.")\n'
local ASIDE = 'root = Card([t])\nt = TextContent("A card beside it.")\n'

local function card(app, id) return S.get(app.store.scene, id) end

local function item_of(app, id)
  for _, it in ipairs(app.live:get("tap-ans").sheet.view.items) do
    if it.id == id then return it end
  end
end

-- The screen point of the middle of item `id` of the answer card (left part of a wide row).
local function at_item(id)
  return function(app)
    local c, it = card(app, "tap-ans"), item_of(app, id)
    if not (c and it) then error("no item " .. id) end
    local x, y = C.to_screen(app.cam, c.x + it.x + math.min(it.w / 2, 80), c.y + it.y + it.h / 2)
    return { math.floor(x), math.floor(y) }
  end
end

local function first_press(app)
  for _, it in ipairs(app.live:get("tap-ans").sheet.view.items) do
    if it.tap == "press" then return it end
  end
end

local function state(app)
  local a, u, s = card(app, "tap-ans"), card(app, "tap-under"), card(app, "tap-aside")
  if not (a and u and s) then return "a card is missing" end
  local sel = a.page.selected or {}
  return string.format("answer %dx%d at %d,%d, acc=%s tabs=%s; under at y %d (gap %d); aside at y %d; %d cards",
    a.w, a.h, a.x, a.y, tostring(sel.acc), tostring(sel.tabs), u.y, u.pb.y - (a.pb.y + a.pb.h), s.y,
    S.count(app.store.scene))
end

local steps, at, check = H.timeline()

at(5, { fn = H.below_fixtures })
at(6, { fn = function(app)
  local x, y = app.cam.x + 60, app.cam.y + 40
  local a = assert(app.store:addCard{ id = "tap-ans", kind = "claude", text = ANS, done = true, x = x, y = y,
    w = 700, h = 400, size = { min_w = 320, max_w = 760 } })
  a.page.answer = true
  assert(app.store:addCard{ id = "tap-under", kind = "claude", text = UNDER, done = true, x = x, y = y + 2000,
    w = 600, h = 120, size = { min_w = 320, max_w = 600 } })
  assert(app.store:addCard{ id = "tap-aside", kind = "claude", text = ASIDE, done = true, x = x + 860, y = y + 2000,
    w = 320, h = 120, size = { min_w = 320, max_w = 320 } })
  app.cache:render(card(app, "tap-ans"))
  app.cache:render(card(app, "tap-under"))
  app.cache:render(card(app, "tap-aside"))
  -- "tap-under" right under the answer (the card gap), "tap-aside" level with it.
  local c, u, s = card(app, "tap-ans"), card(app, "tap-under"), card(app, "tap-aside")
  local gap = require("eink.bleed").CARD_GAP
  S.move(app.store.scene, "tap-under", u.x, u.y + (c.pb.y + c.pb.h + gap) - u.pb.y)
  S.move(app.store.scene, "tap-aside", s.x, s.y + (u.pb.y - s.pb.y))
  app.store:changed(nil)
  app.viewer:recompose()
  app:dirty("full")
  return state(app)
end, label = "the answer card and the cards below it" })
at(9, { shot = "01-start" })
check(9.5, "at the start")

at(10, { tap = at_item("fold:acc:2"), label = "finger tap: open the second item" })
at(13, { fn = state, label = "after opening" })
at(13.3, { shot = "02-opened" })
check(13.6, "after opening")

at(14, { tap = at_item("fold:acc:2"), label = "finger tap: close it again" })
at(17, { fn = state, label = "after closing" })
at(17.3, { shot = "03-closed" })
check(17.6, "after closing")

at(18, { tap = at_item("tab:tabs:2"), label = "finger tap: the second tab" })
at(21, { fn = state, label = "after the tab" })
at(21.3, { shot = "04-tab" })
check(21.6, "after the tab")

at(22, { pen = function(app)
  local p = at_item("fold:acc:1")(app)
  return { p, { p[1] + 1, p[2] + 1 } }
end, label = "pen tap: open the first item again" })
at(25, { fn = function(app)
  return state(app) .. string.format("; ink on the answer %d strokes; asked %s", #(card(app, "tap-ans").page.ink or {}),
    tostring(app.asked))
end, label = "after the pen tap" })
at(25.3, { shot = "05-pen-tap" })
check(25.6, "after the pen tap")

at(26, { tap = function(app)
  local c, it = card(app, "tap-ans"), first_press(app)
  if not it then error("no press row") end
  local x, y = C.to_screen(app.cam, c.x + it.x + 40, c.y + it.y + it.h / 2)
  return { math.floor(x), math.floor(y) }
end, label = "finger tap: the list row (a press)" })
at(36, { fn = function(app) return state(app) .. "; asked about " .. tostring(app.asked) end, label = "after the press" })
at(36.3, { shot = "06-pressed" })
check(36.6, "after the press and its answer")

at(37, { reopen = true })
at(41, { fn = state, label = "after a reopen" })
at(41.3, { shot = "07-reopened" })
check(41.6, "after the reopen")
at(43, { quit = true })
return steps
