--[[
OpenUI canvas, phases P4 and P5 end to end, on a 1264x1680 screen, with a
private bridge whose Claude is bridge/test/fake-claude.ts answering
every ask with canvas-ink-answer.txt (a whole page, streamed in pieces).
Run it with

    OPENUI_CANVAS_CARDS=2 FAKE_CLAUDE_DELAY_MS=150 SCENARIO_PORT=8796 \
      tools/koreader-emulator/scenario.sh canvas-ink

The canvas starts with 2 fixture cards; the view is moved so their bottom is
near its top, and the empty canvas below is written on with synthetic pen
strokes (the stylus callback, as the pen's frames come):

  1. writing B low on the screen becomes an ink card; once the pen has left,
     auto-answer asks about it (POST /kobo/ask with "canvas": true and the
     card's PNG) and the answer page streams into a new card in the free
     region beside it (from = B, D15);
  2. writing A higher up, a word and then a second word on the same line
     (one ink card, eink.canvas.inkcard); its answer goes into the region
     right of A, which ends above B's answer; the answer is longer than
     that, so when it is whole B's answer card is pushed down (D5);
  3. carry mode: a finger held 0.7 s on A, then moved: A and its answer are
     picked up and move together (D15) and stay up when the finger lifts; a
     finger drag on empty canvas pans and they travel with the view; a
     single tap does nothing; a finger double tap puts them down (off any
     card they cover) with one flashing refresh of the view;
  4. the pen tip held still 1.1 s on A's answer card picks it up (D4); the
     pen then drags it alone, and a pen double tap puts it down;
  5. the pen writes in the answer card's text box (field ink, as on paper),
     then a word on the card above its form (free ink), and taps its
     Send button at once: the press is the next turn (an ask with the
     action), and that answer goes beside the answer card (from = it); the
     writing the press sent is not asked about again by itself (the double
     ask, Kobo log 14 Dec: one ask, no HTTP 409 on the status line);
  6. close and open again: cards, places, links and the field ink come back;
  7. D20: the view is moved to empty canvas and E is written near the
     screen's right edge and low on it; its answer starts on the screen
     beside E (at the place its spinner held, even after a pan while it
     waits) but keeps its full width and height from the free canvas, so it
     reaches past the screen's right and bottom edges; a pan shows the rest.
     The spinner shot and the pan while waiting need a slow answer:
     FAKE_CLAUDE_DELAY_MS=3000 FAKE_CLAUDE_CHUNK=100000.
  8. delete (D18): E picked up shows the hand-drawn cross; a tap on it asks
     "Delete this card and its answer?" (the hand-drawn banner, as Clear's;
     the scenario taps its buttons); Delete: E and its answer go, one flash;
     the eraser over B's answer (no ink of the user there) asks; Keep:
     nothing changed; again, Delete: the answer goes, B stays;
  9. Clear: the header's Clear shows the hand-drawn banner; Keep: nothing
     changed; Clear: the canvas is empty and archived (the folder exists).

While each ask waits, the spinner (eink.canvas.spinner) shows where its
answer goes: spin() steps log it and take a shot while it shows (none when
it is not there). To see it longer, delay Claude's answer, for example
FAKE_CLAUDE_DELAY_MS=3000 FAKE_CLAUDE_CHUNK=100000 (the whole answer in one
piece, 3 s after the ask); the "after the spinner" checks must then show 0
pixels differing (the spinner left nothing behind).

After each motion app:check() compares the screen with the view bitmap and
the view with a fresh compose (seams, leftovers, a card left at its old
place would differ). fn steps log the cards (id, kind, box, link). The
refresh calls to the framebuffer are counted per mode; A2 frames must stay
inside the view on 16 px rows.
]]
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local H = dofile(here .. "/lib/steps.lua")
local S = require("eink.canvas.scene")
local C = require("eink.canvas.camera")
local Device = require("device")
local Screen = Device.screen
local time = require("ui/time")

local ids = {} -- names of the cards this scenario made: B, Bans, A, Aans

local counts, a2 = {}, { n = 0, gap = nil, last = nil, outside = 0, unaligned = 0, sizes = {} }
local function count_refreshes(app)
  local v = app.vrect
  for _, name in ipairs({ "refreshA2", "refreshFast", "refreshUI", "refreshPartial", "refreshFlashUI", "refreshFull" }) do
    local orig = Screen[name]
    Screen[name] = function(self, x, y, w, h, ...)
      counts[name] = (counts[name] or 0) + 1
      if name == "refreshA2" then
        local t = time.to_ms(time.now())
        if a2.last and (not a2.gap or t - a2.last < a2.gap) then a2.gap = t - a2.last end
        a2.last, a2.n = t, a2.n + 1
        if y < v.y or y + h > v.y + v.h or x < v.x or x + w > v.x + v.w then a2.outside = a2.outside + 1 end
        if y % 16 ~= 0 or h % 16 ~= 0 then a2.unaligned = a2.unaligned + 1 end
        local size = w .. "x" .. h
        a2.sizes[size] = (a2.sizes[size] or 0) + 1
      end
      return orig(self, x, y, w, h, ...)
    end
  end
  return string.format("counting framebuffer refreshes; view %d,%d %dx%d", v.x, v.y, v.w, v.h)
end
local function report()
  local t = {}
  for k, v in pairs(counts) do t[#t + 1] = k .. "=" .. v end
  table.sort(t)
  local sizes = {}
  for k, v in pairs(a2.sizes) do sizes[#sizes + 1] = k .. "=" .. v end
  table.sort(sizes)
  return string.format("framebuffer refreshes: %s; A2 frames %d, closest two %.0f ms apart, %d outside the view, "
    .. "%d not on 16 px rows; A2 sizes %s", table.concat(t, " "), a2.n, a2.gap or -1, a2.outside, a2.unaligned,
    table.concat(sizes, " "))
end

local function scene_line(app)
  local parts = {}
  for _, c in ipairs(app.store.scene.cards) do
    local name
    for k, v in pairs(ids) do if v == c.id then name = k end end
    parts[#parts + 1] = string.format("%s%s[%s%s] %d,%d %dx%d%s", c.id, name and ("=" .. name) or "",
      c.page and c.page.kind or "?", (c.page and c.page.answer) and ",answer" or "", c.x, c.y, c.w, c.h,
      c.from and (" from " .. c.from) or "")
  end
  return string.format("%d cards, camera %d,%d, selected %s: %s", #parts, app.cam.x, app.cam.y,
    tostring(app.viewer.selected), table.concat(parts, "; "))
end

-- The newest ink card, and the answer linked to card id.
local function newest_ink(app)
  local found
  for _, c in ipairs(app.store.scene.cards) do
    if c.page and c.page.kind == "blank" then
      local known = false
      for _, v in pairs(ids) do if v == c.id then known = true end end
      if not known then found = c.id end
    end
  end
  return found
end
local function answer_of(app, id) return id and S.linked(app.store.scene, id)[1] or nil end

-- A screen point at card-local x, y of card id.
local function screen_of(app, id, lx, ly)
  local c = S.get(app.store.scene, id)
  if not c then return nil end
  local sx, sy = C.to_screen(app.cam, c.x + lx, c.y + ly)
  return math.floor(sx), math.floor(sy)
end

local zigzag = H.zigzag

-- A pen held still at p for `s` seconds (one frame per 12 ms), then moved along `to`.
local function hold_then(p, s, to)
  local c = {}
  for _ = 1, math.floor(s / 0.012) do c[#c + 1] = { p[1], p[2] } end
  for _, q in ipairs(to) do c[#c + 1] = q end
  return c
end

-- Carry mode: what is picked up, its offset, and the delete mark.
local function carry_line(app)
  local d, x = app.viewer.drag, app.viewer.cross
  return string.format("carrying %s (offset %s), delete mark %s; %s", d and table.concat(d.ids, ",") or "nothing",
    d and (d.dx .. "," .. d.dy) or "-", x and string.format("%d,%d %dx%d", x.x, x.y, x.w, x.h) or "none",
    scene_line(app))
end

-- A screen point on empty canvas (no card, not the carried cards), or nil.
local function empty_at(app)
  local v = app.vrect
  for y = v.y + v.h - 200, v.y + 200, -48 do
    for x = v.x + 80, v.x + v.w - 80, 48 do
      if app.viewer:hit(x, y, function(px, py) return app:cardAt(px, py) end) == nil then return x, y end
    end
  end
end

-- Where double taps go (anywhere in the view puts a carried card down).
local DOUBLE_AT = { 40, 1500 }

-- The refreshes of the whole view after a drop or a delete (setting "full": flashui).
local flash0 = 0
local function flash_mark() flash0 = counts.refreshFlashUI or 0; return "flashui so far: " .. flash0 end
local function flash_since() return "flashui since the mark: " .. ((counts.refreshFlashUI or 0) - flash0) end

-- Moves the view so card id's top left shows at screen sx, sy.
local function bring(app, id, sx, sy)
  local x, y = screen_of(app, id, 0, 0)
  if not x then return "no card " .. tostring(id) end
  app.viewer:panBy(sx - x, sy - y)
  return string.format("brought %s to %d,%d", id, sx, sy)
end

local function centre(r) return { math.floor(r.x + r.w / 2), math.floor(r.y + r.h / 2) } end

-- The banner question the app shows (koreader.chrome ask), for steps.log.
local function question(app)
  local q = app.chrome.question
  return q and string.format("asked %q (%s / %s)", q.text, q.yes.label, q.no.label) or "no question up"
end

-- A finger tap on the banner's yes (Delete) or no (Keep) button.
local function answer(yes)
  return function(app)
    local q = app.chrome.question
    return q and centre(yes and q.yes or q.no) or nil
  end
end

local steps, at, check = H.timeline()
-- The spinner while an ask waits: its state, and a shot named `name` when it shows.
local function spin(t, name)
  at(t, { fn = function(app)
    local list = {}
    for k, e in pairs(app.spins or {}) do
      local sp = e.sp
      list[#list + 1] = string.format("%s %s tick %d at %d,%d %dx%d", k, sp.word, sp.tick, sp.x, sp.y, sp.w, sp.h)
    end
    if #list == 0 then return "no spinner, no shot " .. name end
    local f = (os.getenv("OPENUI_SCENARIO_OUT") or ".") .. "/" .. name .. ".png"
    Screen:shot(f)
    return "spinner " .. table.concat(list, "; ") .. "; shot " .. f
  end, label = "spinner" })
end

at(5, { fn = H.below_fixtures })
at(7, { fn = count_refreshes })
at(7.5, { fn = function()
  -- The plugin's Tools menu entries (D19: no "OpenUI paper").
  local repo = os.getenv("OPENUI_REPO") or "."
  local plugin = dofile(repo .. "/hosts/koreader/openui.koplugin/main.lua")
  local items = {}
  plugin.addToMainMenu(setmetatable({ path = repo .. "/hosts/koreader/openui.koplugin" }, { __index = plugin }), items)
  local names = {}
  for _, v in pairs(items) do names[#names + 1] = v.text end
  table.sort(names)
  return "Tools menu: " .. table.concat(names, ", ")
end, label = "menu" })
at(8, { fn = scene_line, label = "start" })
at(8.5, { shot = "01-start" })

-- 1. B, low on the screen; asked and answered beside it.
at(9, { pen = zigzag(120, 1250, 260, 70, 10), step = 8, label = "B: writing low on the screen" })
at(11.8, { fn = function(app) ids.B = newest_ink(app); return scene_line(app) end, label = "B is an ink card" })
spin(12.6, "02a-B-spinner")
spin(13.1, "02b-B-spinner")
at(13.3, { fn = function(app) return (app:check()) end, label = "while the spinner shows (it is in the view only)" })
at(13.6, { shot = "02-B-streaming" })
spin(14.2, "02c-B-spinner")
at(20, { fn = function(app) ids.Bans = answer_of(app, ids.B); return scene_line(app) end, label = "B answered" })
at(20.3, { shot = "03-B-answered" })
check(20.5, "after the spinner, B answered")

-- 2. A, higher up: two words on one line make one ink card; its answer pushes B's answer down.
at(21, { pen = zigzag(120, 760, 200, 70, 8), step = 8, label = "A: word 1" })
at(22.2, { pen = zigzag(370, 765, 150, 70, 6), step = 8, label = "A: word 2, same line" })
at(23.5, { fn = function(app) ids.A = newest_ink(app); return scene_line(app) end, label = "A is one ink card" })
at(24.5, { shot = "04-A-reading-sign" })
spin(25.6, "05a-A-spinner")
spin(26.2, "05b-A-spinner")
at(26.8, { shot = "05-A-streaming" })
at(33, { fn = function(app) ids.Aans = answer_of(app, ids.A); return scene_line(app) end, label = "A answered, B's answer pushed" })
at(33.3, { shot = "06-A-answered-pushed" })
check(33.6, "after the answers")

-- 3. Carry mode: a finger held on A, then moved: A and its answer are picked up together.
at(34, { drag = function(app)
  local x, y = screen_of(app, ids.A, 60, 50)
  return { { x, y }, { x + 30, y + 120 }, { x + 40, y + 200 } }
end, still = 0.7, frame = 0.02, label = "finger hold on A, then drag 40,200" })
at(35.6, { shot = "07-A-carried" })
at(36, { fn = carry_line, label = "after the finger lifted: still carried" })
at(36.3, { drag = function(app)
  local x, y = empty_at(app)
  if not x then return nil end
  return { { x, y }, { x, y - 80 }, { x, y - 160 } }
end, frame = 0.02, label = "finger drag on empty canvas while carrying: a pan" })
at(38, { fn = carry_line, label = "after the pan: the cards travelled with the view" })
at(38.2, { shot = "07b-A-carried-panned" })
at(38.5, { tap = DOUBLE_AT, label = "a single tap while carrying" })
at(39.4, { fn = carry_line, label = "after a single tap: still carried" })
at(39.6, { fn = flash_mark })
at(39.8, { tap = DOUBLE_AT })
at(40.0, { tap = DOUBLE_AT })
at(41.5, { fn = function(app) return carry_line(app) .. "; " .. flash_since() end, label = "finger double tap: put down" })
check(41.8, "after the finger double tap")
at(42, { shot = "08-A-dropped" })

-- 4. The pen tip held still on A's answer picks it up; the pen drags it alone; a pen double tap puts it down.
at(42.5, { pen = function(app)
  local x, y = screen_of(app, ids.Aans, 200, 30)
  return hold_then({ x, y }, 1.1, { { x + 30, y + 10 }, { x + 90, y + 20 }, { x + 140, y + 30 } })
end, step = 6, label = "pen tip held 1.1 s on A's answer, then dragged 140,30" })
at(45.5, { fn = carry_line, label = "after the pen drag: still carried" })
at(45.7, { fn = flash_mark })
at(45.9, { pen = function() return { DOUBLE_AT, { DOUBLE_AT[1] + 1, DOUBLE_AT[2] } } end, label = "pen tap 1" })
at(46.1, { pen = function() return { DOUBLE_AT, { DOUBLE_AT[1] + 1, DOUBLE_AT[2] } } end, label = "pen tap 2" })
at(47, { fn = function(app) return carry_line(app) .. "; " .. flash_since() end, label = "pen double tap: put down" })
check(47.3, "after the pen double tap")
at(47.6, { shot = "09-pen-dropped" })

-- 5. Handwriting in the answer's text box, then the pen taps Send: the next turn.
local function field_of(app)
  local s = app.live:sheetOf(ids.Aans)
  for _, item in ipairs(s and s.view.items or {}) do
    if item.tap == "write" then return item end
  end
end
at(48.3, { fn = function(app)
  local item = field_of(app)
  if not item then return "no text box" end
  local _, y = screen_of(app, ids.Aans, item.x, item.y)
  local want = app.vrect.y + 500
  app.viewer:panBy(0, want - y)
  return string.format("page button: the text box from y %d to %d", y, want)
end })
at(50.5, { pen = function(app)
  local s = app.live:sheetOf(ids.Aans)
  for _, item in ipairs(s and s.view.items or {}) do
    if item.tap == "write" then
      local x, y = screen_of(app, ids.Aans, item.x + 30, item.y + 20)
      return zigzag(x, y, 220, 40, 8)
    end
  end
  return nil
end, step = 8, label = "handwriting in the answer's text box" })
at(53, { fn = function(app)
  local c = S.get(app.store.scene, ids.Aans)
  local n = 0
  for _, f in pairs(c.page.fields or {}) do n = n + #f.strokes end
  local s = app.live:sheetOf(ids.Aans)
  local st = s and s:formState()
  return string.format("field ink strokes on A's answer: %d; form state %s", n, require("openui").json.encode(st))
end, label = "field ink" })
at(53.5, { shot = "10-field-ink" })
-- Every ask from here, as the bridge session sends it (the double ask: one, the press).
local sent = {}
at(53.52, { fn = function(app)
  local r = app.remote
  local ask = r.ask
  r.ask = function(self, o)
    sent[#sent + 1] = string.format("%s%s%s", o.page, o.action and " press" or "", o.auto and " auto" or "")
    return ask(self, o)
  end
  return "counting the asks from here"
end })
-- A short word on the answer's text above its form (free ink on the card, well outside
-- the text box's reach; the card starts near the screen's right edge, D20), the pen then
-- straight to Send.
at(53.55, { pen = function(app)
  local item = field_of(app)
  if not item then return nil end
  local x, y = screen_of(app, ids.Aans, 20, item.y - 130)
  return zigzag(x, y, 70, 30, 4)
end, step = 8, label = "a word above the form (free ink)" })
at(54, { pen = function(app)
  local s = app.live:sheetOf(ids.Aans)
  for _, item in ipairs(s and s.view.items or {}) do
    if item.tap == "press" then
      local x, y = screen_of(app, ids.Aans, item.x + item.w / 2, item.y + item.h / 2)
      return { { x, y }, { x + 2, y + 2 } }
    end
  end
  return nil
end, label = "pen tap on Send" })
spin(55.1, "11a-press-spinner")
-- A page-button jump while it shows: the spinner moves with the canvas.
at(55.5, { fn = function(app)
  app.viewer:panBy(0, -64)
  return "page jump by 64 px while the spinner shows"
end })
spin(56.4, "11b-press-spinner-moved")
at(57, { shot = "11-press-streaming" })
at(63.5, { fn = scene_line, label = "the press answered beside the answer" })
at(63.6, { fn = function(app)
  return string.format("asks since the free word: %d (%s); status line: %s", #sent, table.concat(sent, ", "),
    app:statusText())
end, label = "the double ask" })
at(63.8, { shot = "12-press-answered" })
check(63.95, "after the spinner, the press answered")
at(64.1, { fn = report })

-- 6. Close and open again.
at(65.5, { fn = scene_line, label = "before reopen" })
at(66, { reopen = true })
at(71.5, { fn = scene_line, label = "after reopen" })
at(71.7, { fn = function(app)
  local c = S.get(app.store.scene, ids.Aans)
  local n = 0
  for _, f in pairs(c and c.page.fields or {}) do n = n + #f.strokes end
  return "field ink strokes on A's answer after reopen: " .. n
end })
check(72, "after reopen")
at(72.5, { shot = "13-reopened" })

-- 7. D20: writing near the screen's right and bottom edges; the answer reaches past them.
local held -- the answer's place held while the spinner showed (koreader.canvas.answers held)
at(73.5, { fn = function(app)
  local b = S.bounds(app.store.scene)
  local dx = (b.x + b.w + 400) - app.cam.x
  app.viewer:panBy(-dx, 0)
  return string.format("moved the view right by %d to empty canvas: camera %d,%d", dx, app.cam.x, app.cam.y)
end, label = "edge: empty canvas" })
check(75, "edge: empty canvas")
at(75.5, { pen = zigzag(560, 1150, 260, 70, 10), step = 8, label = "E: writing near the right and bottom edges" })
at(78.3, { fn = function(app)
  ids.E = newest_ink(app)
  local r = ids.E and app.live:region(ids.E)
  local v = C.view(app.cam)
  local room = ids.E and app.live:space(ids.E)
  return string.format("%s; view %d,%d %dx%d; region %s %s/%s in view %s beyond %s box %d,%d %dx%d; room told: %s px "
    .. "wide, %s lines", scene_line(app), v.x, v.y, v.w, v.h, r and r.id or "-", r and r.kind or "-",
    r and r.side or "-", tostring(r and r.inview), tostring(r and r.beyond), r and r.box.x or 0, r and r.box.y or 0,
    r and r.box.w or 0, r and r.box.h or 0, tostring(room and room.width), tostring(room and room.lines))
end, label = "E is an ink card" })
at(78.9, { fn = function(app)
  local h = app.answers.held
  if h then held = { x = h.spot.x, y = h.spot.y, w = h.spot.size.max_w, how = h.spot.how } end
  return held and string.format("held place %d,%d, %d wide (%s)", held.x, held.y, held.w, held.how) or "no held place"
end, label = "edge: the place the spinner holds" })
spin(79.1, "15-edge-spinner")
-- A pan while the spinner shows: the answer still goes where the spinner held its place.
at(79.4, { fn = function(app)
  app.viewer:panBy(-96, -64)
  return string.format("panned by 96,64 while the spinner shows: camera %d,%d", app.cam.x, app.cam.y)
end, label = "edge: pan while waiting" })
at(86.5, { fn = function(app)
  ids.Eans = answer_of(app, ids.E)
  local c = ids.Eans and S.get(app.store.scene, ids.Eans)
  if not c then return "E has no answer: " .. scene_line(app) end
  local v = C.view(app.cam)
  local same = held and held.x == c.x and held.y == c.y
  return string.format("%s; answer %s at %d,%d, %dx%d (may be %d wide); at the held place: %s; top left on the "
    .. "screen: %s; past the right edge by %d px, past the bottom by %d px", scene_line(app), c.id, c.x, c.y, c.w, c.h,
    c.size and c.size.max_w or -1, tostring(same), tostring(c.pb.x >= v.x and c.pb.x < v.x + v.w
    and c.pb.y >= v.y and c.pb.y < v.y + v.h), c.pb.x + c.pb.w - (v.x + v.w), c.pb.y + c.pb.h - (v.y + v.h))
end, label = "E answered" })
at(86.8, { shot = "16-edge-answered" })
check(87.1, "edge: after the answer (it reaches past the screen)")
at(87.5, { fn = function(app)
  app.viewer:panBy(-500, -600)
  return string.format("panned to read the rest: camera %d,%d", app.cam.x, app.cam.y)
end, label = "edge: pan to read" })
check(89.5, "edge: after the pan")
at(89.8, { shot = "17-edge-panned" })
at(90.5, { fn = report })

-- 8. Delete with the cross: E and its answer go; the eraser over B's answer asks (Keep, then Delete).
at(91, { fn = function(app) return bring(app, ids.E, 200, app.vrect.y + 400) end, label = "delete: E in view" })
at(92.5, { drag = function(app)
  local x, y = screen_of(app, ids.E, 40, 40)
  return { { x, y }, { x, y } }
end, still = 0.8, label = "finger hold on E: picked up" })
at(94, { fn = carry_line, label = "delete: E carried, the mark shows" })
check(94.2, "delete: the mark is in the view and the fresh compose")
at(94.4, { shot = "18-delete-mark" })
at(94.6, { fn = flash_mark })
at(94.8, { tap = function(app) return centre(C.rect_to_screen(app.cam, app.viewer.cross)) end, label = "tap on the cross" })
at(95.8, { shot = "19-delete-question" })
at(95.9, { fn = question, label = "delete: the question" })
at(96, { tap = answer(true), label = "delete: Delete" })
at(97.5, { fn = function(app)
  return string.format("E %s, its answer %s; %s; %s", S.get(app.store.scene, ids.E) and "still there" or "gone",
    S.get(app.store.scene, ids.Eans or "") and "still there" or "gone", flash_since(), scene_line(app))
end, label = "delete: after Delete" })
check(97.8, "delete: after Delete (0 pixels: nothing left behind)")
at(98, { shot = "20-deleted" })

at(98.5, { fn = function(app) return bring(app, ids.Bans, 200, app.vrect.y + 300) end, label = "eraser: B's answer in view" })
at(100, { pen = function(app)
  local x, y = screen_of(app, ids.Bans, 60, 40)
  return zigzag(x, y, 240, 40, 6)
end, eraser = true, step = 8, label = "eraser over B's answer" })
at(102, { shot = "21-eraser-question" })
at(102.1, { fn = question, label = "eraser: the question" })
at(102.2, { tap = answer(false), label = "eraser: Keep" })
at(103.5, { fn = function(app)
  return string.format("B's answer %s; %s", S.get(app.store.scene, ids.Bans) and "kept" or "GONE", scene_line(app))
end, label = "eraser: after Keep" })
check(103.8, "eraser: after Keep (nothing changed)")
at(104.2, { pen = function(app)
  local x, y = screen_of(app, ids.Bans, 60, 40)
  return zigzag(x, y, 240, 40, 6)
end, eraser = true, step = 8, label = "eraser over B's answer again" })
at(106, { fn = flash_mark })
at(106.1, { fn = question, label = "eraser: the question again" })
at(106.2, { tap = answer(true), label = "eraser: Delete" })
at(107.7, { fn = function(app)
  return string.format("B's answer %s, B %s; %s; %s", S.get(app.store.scene, ids.Bans) and "STILL THERE" or "gone",
    S.get(app.store.scene, ids.B) and "kept" or "GONE", flash_since(), scene_line(app))
end, label = "eraser: after Delete" })
check(108, "eraser: after Delete")
at(108.3, { shot = "22-eraser-deleted" })

-- 9. Clear: the banner; Keep, then Clear (archived, empty).
at(109.5, { tap = function(app) return centre(app.chrome.clear_box) end, label = "the header's Clear" })
at(110.5, { fn = function(app)
  local q = app.chrome.question
  return q and string.format("banner %q / %q at %d,%d %dx%d", q.text, q.note, q.box.x, q.box.y, q.box.w, q.box.h)
    or "no banner"
end, label = "clear: the banner" })
at(110.7, { shot = "23-clear-banner" })
at(111, { tap = function(app) return centre(app.chrome.question.no) end, label = "clear: Keep" })
at(112, { fn = scene_line, label = "clear: after Keep" })
check(112.3, "clear: after Keep (nothing changed)")
at(112.6, { shot = "24-clear-kept" })
at(113, { tap = function(app) return centre(app.chrome.clear_box) end, label = "the header's Clear again" })
at(114, { tap = function(app) return centre(app.chrome.question.yes) end, label = "clear: Clear" })
at(116, { fn = function(app)
  local lfs = require("libs/libkoreader-lfs")
  local dir = app.store.store.dir .. "/archive"
  local names = {}
  if lfs.attributes(dir, "mode") == "directory" then
    for name in lfs.dir(dir) do
      if name ~= "." and name ~= ".." then names[#names + 1] = name end
    end
  end
  table.sort(names)
  local last = names[#names]
  local files = 0
  if last then
    for name in lfs.dir(dir .. "/" .. last) do if name ~= "." and name ~= ".." then files = files + 1 end end
  end
  return string.format("%s; archive folders %d, newest %s with %d files", scene_line(app), #names, tostring(last), files)
end, label = "clear: after Clear" })
check(116.3, "clear: after Clear (an empty canvas)")
at(116.6, { shot = "25-cleared" })
at(117, { fn = report })
at(118, { quit = true })
return steps
