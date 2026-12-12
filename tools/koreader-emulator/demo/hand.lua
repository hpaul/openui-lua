--[[
Emulator demo of the e-ink adapter: an example answer streamed into an
openui.session at a model-like speed and drawn in the hand-drawn style
(adapters/eink/, hosts/koreader/paint.lua).

Five examples; tap the title line to switch:
  - remote (first): pages from an agent through the bridge's tablet MCP
    server (tools/bridge/, protocol in tools/bridge/src/kobo.ts). The demo
    long-polls the bridge (hosts/koreader/stream.lua, stream.listen) and
    streams each page it gets into a new session, like the file examples.
    Every pen gesture goes back to POST /kobo/event, every OpenUI action
    (with the ink of each handwritten field as a PNG) to POST /kobo/action.
    The status line says whether the bridge is reachable. The bridge URL:
    OPENUI_BRIDGE_URL, else bridge-url.txt in the plugin folder (written by
    tools/kobo/install.sh), else http://127.0.0.1:8787 (the emulator).
    In the emulator, OPENUI_DEMO_REMOTE_SCRIPT=<seconds> answers each page
    by itself that long after it ends: it writes a sample into the first
    text field and taps the first button as the pen would.
    The remote example is a document, like paper (hosts/koreader/doc.lua):
      - every page from the bridge is added at the end and shown; the
        header says "page k of n",
      - the page buttons (KOReader RPgFwd/RPgBack, PageDown/PageUp in the
        emulator), a finger swipe left/right, or the < > in the header turn
        the pages; forward on the last page adds a blank page for your own
        drawing (the header shows + then), unless that page is a blank page
        still empty,
      - ink that means nothing stays on the page; a scribble over it or
        the eraser rubs it out; a strike through a text, card, callout or
        chart removes that component (and what is inside it) in place,
        without moving anything else (adapters/eink/pen.lua, "Removing"),
      - options, check boxes, fields, ink and removing work on every page;
        buttons and follow-ups answer only on the latest page from Claude,
        on older ones the status line says so,
      - an answer carries a PNG of the whole page as drawn; changes made on
        the tablet (a blank page, kept ink, removed parts) go to the bridge
        as POST /kobo/page with a PNG, REPORT_DELAY s after the last one,
      - the document is saved a few seconds after each change, under
        KOReader's data dir (openui-doc/, or OPENUI_DOC_DIR), and read again
        when the demo opens,
      - auto-answer: the paper answers the user's writing. Once the user
        wrote free ink on the page on show (ink that stays, not marks on
        components or handwriting in fields) and the pen has left the
        screen for AUTO_ASK_PAUSE s (no pen frame at all, hovering
        included: Pen:lastSeen), the page goes to Claude: its PNG as drawn,
        its form state, and the room left under the writing (lines of prose
        at the page's type size, and pixels) go to POST /kobo/ask
        (stream.ask) with "auto": true. READING_SIGN s after the pen left,
        the pen scribble starts where the answer will go, and the status
        line says "Claude is thinking…" while the question is on its way.
        If the user writes again before the answer's first text, the ask is
        dropped (the bridge stops Claude) and made again after the next
        pause; writing while an answer is drawn is asked about after it.
        Only new free ink is asked about (koreader.paper, paper.auto).
        AUTO_ASK = false, or OPENUI_DEMO_AUTO_ASK=0, turns it off. One ask
        at a time; the earlier asks and answers are the conversation (the
        bridge keeps it),
      - Claude's answer on the asked page (an edit) is drawn while Claude
        writes it, under the user's lowest ink: the parts whose statements
        are complete, a pencil underdrawing for the parts it named but has
        not written yet, text line by line, the pen scribble at the writing
        point, batched refreshes (beginLive; koreader.paper, "Live edit").
        Once the patch is whole it is merged as OpenUI's edit mode says
        (applyEdit below); that is what the page keeps,
      - an answer that does not fit the page is not cut off: the root's
        children from the first one that does not fit move to a new page
        right after it, under a "continued" note, and the page ends with
        "continued on next page" (fitPage; koreader.paper, "Overflow"),
      - a page answers whoever wrote it: a button or follow-up on Claude's
        answer page (the listen says X-OpenUI-Kind: answer; the page keeps
        `answer` in the document) is the next turn of that conversation,
        sent like an ask (POST /kobo/ask with the action, the form state and
        the page PNG), with the same mark, guard and status lines; on an
        agent's page it goes to POST /kobo/action as before,
      - an edit from the bridge (X-OpenUI-Edit: an agent's edit_page, or
        Claude answering on the asked page) changes its page in place: the
        patch is merged with openui.merge once whole (OpenUI spec 7), the
        page's session is updated (only the changed parts are refreshed),
        and what the user did follows its parts (doc.apply_edit: ink,
        handwriting, removed parts, pressed marks, form state). Parts the
        edit adds start below the user's lowest free ink (layout env.below),
        so an answer appended to the page comes under their writing. A
        blank page that gets an edit becomes a page with OpenUI (Claude's
        answer page when Claude wrote it). The merged text goes back to the
        bridge (POST /kobo/page with "edit" and "text"),
      - an ask may be answered by the agent in the user's session when one
        listens (the bridge answers "agent"): the status line says "Claude
        is thinking…" until a page or an edit comes, at most AGENT_WAIT s,
      - a finger held on the cross for NEW_DOC_HOLD s asks "Start a new
        document?" (Yes / No, pen or finger). Yes saves the document, moves
        its files to openui-doc/archive/<UTC time>/ (doc.archive; nothing
        is deleted) and starts an empty one that waits for Claude; the
        bridge hears of it (POST /kobo/new-document) and starts afresh. An
        agent's new_document reaches the tablet as a token on the listen
        (on_reset): the tablet archives the same way, then or on its next
        connect. A plain tap on the cross still closes the demo,
  - the gallery (examples/gallery/): every component the e-ink adapter
    draws, small, on three pages that turn by themselves,
  - the café lesson (examples/cafe/, official OpenUI library): a Portuguese
    lesson in four steps (try, compare, practice, review). Each step is the
    model's reply to the learner's answer, shown after "Check", one page
    per step, with the learner's own writing at the top,
  - examples/hotels.oui under a written question, compact: 4 hotel cards
    in a 2 x 2 grid,
  - examples/trip.oui, full size.
The question is drawn word by word with fast refreshes, as if just written.

Refresh policy (adapters/eink/batcher.lua):
  - the first visible content is drawn at once,
  - then one "ui" refresh per batch, at most every 1.5 s, of only the region
    that changed,
  - between batches a small pen scribble at the writing position steps on
    with "fast" refreshes,
  - one "full" refresh when the stream ends, to clear ghosting.

Tap the cross to close. With a finger (or the mouse), tap the input lines
to type sample values, tap a button to press it. A few seconds after the
stream ends, the demo presses a button (and in the trip example types into
People) by itself.

The pen (hosts/koreader/pen.lua, adapters/eink/pen.lua) writes live ink.
Tap or circle a button to press it; tap, circle or tick an option to choose
it; strike out a chosen option to unchoose it; tick or tap a check box; tap
along a slider; write in a field: the ink stays there and the field's value
becomes "(handwriting)"; scribble over it to rub it out. Other ink fades.
Side button held: pen-down acts as a tap at once. Eraser end: rubs out ink.
In the emulator the right mouse button draws as the pen
(OPENUI_DEMO_MOUSE_PEN=0 turns that off).

The stream speed is a simulation: OPENUI_DEMO_CPS characters per second
(default 120), after a 1.2 s "thinking" pause. Development tooling only.
]]

local REPO = (os.getenv("HOME") or "") .. "/source/openui-lua"
do
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  local found = path:match("^(.*)/tools/koreader%-emulator/demo/[^/]*$")
  if found then REPO = found end
end
local paths = REPO .. "/core/?.lua;" .. REPO .. "/core/?/init.lua;" .. REPO .. "/adapters/?.lua;"
  .. REPO .. "/hosts/?.lua;"
if not package.path:find(paths, 1, true) then package.path = paths .. package.path end
-- Hot reload: load the core, the adapter and the host module again.
for name in pairs(package.loaded) do
  if name == "openui" or name:sub(1, 7) == "openui." or name:sub(1, 5) == "eink." or name == "koreader.paint"
    or name == "koreader.pen" or name == "koreader.stream" or name == "koreader.doc" or name == "koreader.paper" then
    package.loaded[name] = nil
  end
end
local openui = require("openui")
local T = require("eink.tokens")
local hand = require("eink.hand")
local draw = require("eink.draw")
local layout = require("eink.layout")
local batcher = require("eink.batcher")
local paint = require("koreader.paint")
local kpen = require("koreader.pen")
local stream = require("koreader.stream")
local doc = require("koreader.doc")
local paper = require("koreader.paper")

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")
local Screen = Device.screen

local floor, min, max = math.floor, math.min, math.max

local CPS = tonumber(os.getenv("OPENUI_DEMO_CPS")) or 120
local TICK = 0.05
local THINK = 1.2
local SAMPLE_VALUES = { "3", "4", "Ana", "Rui" }
local RESEND = 30 -- seconds: after an answer is sent, further presses wait this long
local WORD = 0.12 -- seconds per word of the written question
local HANDWRITING = "(handwriting)" -- a field's value once it is written by hand, for now
local REMOTE_SCRIPT = tonumber(os.getenv("OPENUI_DEMO_REMOTE_SCRIPT") or "") -- emulator only, see above
local DOC_DIR = os.getenv("OPENUI_DOC_DIR") -- where the remote document is kept (default: see doc.default_dir)
local REPORT_DELAY = 4 -- seconds: a change on a page is reported to the bridge this long after the last one
local REPORT_MAX_WAIT = 30 -- seconds: while the pen is near, a report waits at most this long
-- Auto-answer (see the top of the file): the page is asked about by itself
-- once the user wrote free ink on it and the pen left the screen.
local AUTO_ASK = true -- false: no auto-answer (then nothing asks Claude about a page)
if os.getenv("OPENUI_DEMO_AUTO_ASK") == "0" then AUTO_ASK = false end -- emulator: OPENUI_DEMO_AUTO_ASK=0 turns it off
local AUTO_ASK_PAUSE = 1.5 -- s without any pen frame (hovering included) after new free ink, then the page is asked about
local READING_SIGN = 0.3 -- s after the pen left: the pen scribble starts where the answer will go
local AUTO_TICK = 0.1 -- s between looks at the pen while new writing waits to be asked about
local MAX_STATUS_ERROR = 90 -- characters of an error shown in the status line
local NEW_DOC_HOLD = 1.0 -- seconds: a finger held this long on the cross asks to start a new document
local NEW_DOC_TRIES = 5 -- tries of POST /kobo/new-document
local AGENT_WAIT = 300 -- seconds: an ask the agent took shows "Claude is thinking…" at most this long
local EDIT_WAIT = 600 -- seconds: Claude writing an edit of a page shows in the status line at most this long
local CONFIRM_TEXT = "Start a new document?"
local CONFIRM_NOTE = "The current one is archived."

local FIXTURE_LIB = "tests/fixtures/openui-1.0/library.json"
local CHAT_LIB = "examples/library/openui-chat.json"

-- `scale`: type size; `space`: spacing. Each turn is one model reply:
-- `prompt` is what the user wrote before it, `script` the input the demo
-- does by itself after the stream: { seconds, statement, component type,
-- value }. A value that is a Lua list becomes an array, a table with keys
-- an object. An action event moves on to the next turn.
local EXAMPLES = {
  -- `chrome`: the size of the header and status line (1 elsewhere).
  { name = "remote", library = CHAT_LIB, scale = 1.2, space = 0.85, chrome = 1.2, remote = true, turns = { {} } },
  { name = "gallery", library = CHAT_LIB, scale = 0.62, space = 0.45, turns = {
    { file = "gallery/1-text.oui", script = { { 5, "next", "Button" } } },
    { file = "gallery/2-forms.oui", script = { { 6, "form", "Button" } } },
    { file = "gallery/3-data.oui", script = { { 6, "next", "Button" } } },
    { file = "gallery/4-more-forms.oui", script = { { 6, "form", "Button" } } },
    { file = "gallery/5-lists.oui", script = { { 6, "next", "Button" } } },
    { file = "gallery/6-charts.oui", script = { { 6, "next", "Button" } } },
    { file = "gallery/7-shares.oui", script = { { 6, "next", "Button" } } },
    { file = "gallery/8-images.oui" },
  } },
  { name = "café lesson", library = CHAT_LIB, scale = 0.8, space = 0.55, turns = {
    { file = "cafe/1-try.oui", prompt = "Teach me to order a coffee in Portuguese",
      script = { { 3, "order", "TextArea", "Quero um café e um pastel." }, { 4, "sure", "Slider", { 2 } },
        { 6, "try", "Button" } } },
    { file = "cafe/2-compare.oui", prompt = "Quero um café e um pastel.",
      script = { { 7, "next", "Button" } } },
    { file = "cafe/3-practice.oui", prompt = "Next: practice",
      script = { { 3, "g1", "Input", "Queria" }, { 4, "g2", "Input", "conta" },
        { 5, "polite", "RadioGroup", "b" }, { 6, "known", "CheckBoxGroup", { cafe = true, conta = true } },
        { 8, "gaps", "Button" } } },
    { file = "cafe/4-review.oui", prompt = "Queria  /  conta  /  b" },
  } },
  { name = "hotels", library = FIXTURE_LIB, scale = 0.72, space = 0.6, turns = {
    { file = "hotels.oui", prompt = "Hotel in Funchal, 2 nights, near the sea?",
      script = { { 4, "rosas", "Button" } } },
  } },
  { name = "trip", library = FIXTURE_LIB, scale = 1, space = 1, turns = {
    { file = "trip.oui", script = { { 3, "people", "Input", "3" }, { 6, "book", "Button" } } },
  } },
}

--- The bridge for the remote example: OPENUI_BRIDGE_URL, else the plugin's
--- bridge-url.txt (REPO is the plugin's repo/ folder on the device), else
--- this machine (the emulator).
local function bridge_url()
  local url = os.getenv("OPENUI_BRIDGE_URL")
  if not url or url == "" then
    local f = io.open(REPO .. "/../bridge-url.txt", "rb")
    if f then
      url = (f:read("*l") or ""):match("^%s*(.-)%s*$")
      f:close()
    end
  end
  if not url or url == "" then url = "http://127.0.0.1:8787" end
  return (url:gsub("/+$", ""))
end

--- KOReader's hold delay in seconds: its "hold" gesture comes this long after the touch.
local function hold_interval()
  local gd = Device.input and Device.input.gesture_detector
  local iv = gd and gd.ges_hold_interval
  local ok, s = pcall(function() return iv and time.to_s(iv) end)
  return (ok and type(s) == "number") and s or 0.5
end

local function clip(message)
  message = tostring(message)
  if #message > MAX_STATUS_ERROR then message = message:sub(1, MAX_STATUS_ERROR) .. "..." end
  return message
end

--- A script value as an OpenUI value: a list becomes an array, a table
--- with keys an object.
local function to_value(v)
  if type(v) ~= "table" then return v end
  if #v > 0 then
    local a = {}
    for i, x in ipairs(v) do a[i] = x end
    return openui.js.array(a)
  end
  local o = openui.js.object()
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do openui.js.set(o, k, v[k]) end
  return o
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function now() return time.to_s(time.monotonic()) end

local function geom(r) return Geom:new{ x = floor(r.x), y = floor(r.y), w = math.ceil(r.w), h = math.ceil(r.h) } end

local function union(a, b)
  if not a then return b end
  if not b then return a end
  local x, y = min(a.x, b.x), min(a.y, b.y)
  return { x = x, y = y, w = max(a.x + a.w, b.x + b.w) - x, h = max(a.y + a.h, b.y + b.h) - y }
end

local function inside(p, r) return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h end

--- Emulator only: the right mouse button (KOReader's slot 1) draws as the
--- pen. One event adjust hook per process marks that slot as a pen tool
--- (1), so KOReader routes it to the stylus callback.
local function mouse_pen(input)
  if input.openui_mouse_pen or type(input.registerEventAdjustHook) ~= "function" then return end
  input.openui_mouse_pen = true
  local EV_ABS, ABS_MT_SLOT, ABS_MT_POSITION_X = 3, 0x2f, 0x35
  local slot_now
  input:registerEventAdjustHook(function(this, ev)
    if ev.type ~= EV_ABS then return end
    if ev.code == ABS_MT_SLOT then
      slot_now = ev.value
    elseif ev.code == ABS_MT_POSITION_X and slot_now == 1 then
      local slot = this.ev_slots and this.ev_slots[1]
      if slot then slot.tool = 1 end
    end
  end)
end

local Demo = InputContainer:extend{ covers_fullscreen = true }

function Demo:init()
  self.ges_events = {
    TapDemo = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
    SwipeDemo = { GestureRange:new{ ges = "swipe", range = function() return self.dimen end } },
    -- KOReader's "hold" comes after its hold delay; onHoldDemo waits the rest of NEW_DOC_HOLD.
    HoldDemo = { GestureRange:new{ ges = "hold", range = function() return self.dimen end } },
    HoldReleaseDemo = { GestureRange:new{ ges = "hold_release", range = function() return self.dimen end } },
  }
  -- The page buttons turn the document's pages (remote example only).
  local group = Device.input and Device.input.group
  if group and group.PgFwd and group.PgBack then
    self.key_events = { DocNext = { { group.PgFwd } }, DocPrev = { { group.PgBack } } }
  end
  self.libs = {}
  self.example, self.turn = 1, 1
  self.pen = kpen.new{
    widget = self,
    -- While the New document question is up, the pen acts on nothing under it.
    items = function() return (self.page and not self.confirm) and self.page.items or {} end,
    boxes = function() return (self.page and not self.confirm) and self.page.boxes or {} end,
    node = function(id) return self.session and self.session:node(id) end,
    on_action = function(action, g) self:onPen(action, g) end,
    keep = function(g) return self:keepInk(g) end,
    line_height = function(role) return self:lineHeight(role) end,
  }
  if Device:isEmulator() and os.getenv("OPENUI_DEMO_MOUSE_PEN") ~= "0" then mouse_pen(Device.input) end
  self.pen:start()
  self:layoutFrame()
  self:start()
end

--- The type size of the header and the status line for this example.
function Demo:chrome() return EXAMPLES[self.example].chrome or 1 end

function Demo:layoutFrame()
  local W, H = Screen:getWidth(), Screen:getHeight()
  self.dimen = Geom:new{ x = 0, y = 0, w = W, h = H }
  local M = T.space.l
  self.M = M
  self.frame_scale = self:chrome()
  paint.scale = self.frame_scale
  local lh = paint.line_height("label")
  self.header = { x = 0, y = 0, w = W - 3 * M, h = M + lh + T.space.s }
  self.close = { x = W - M - lh, y = M, w = lh, h = lh }
  -- The document's page arrows, left of the cross (remote example only).
  self.next_box = { x = self.close.x - T.space.m - 2 * lh, y = 0, w = 2 * lh, h = M + lh + T.space.s }
  self.prev_box = { x = self.next_box.x - 2 * lh, y = 0, w = 2 * lh, h = self.next_box.h }
  self.top0 = self.header.h + T.space.m
  self.top = self.top0
  local dlh = paint.line_height("data")
  paint.scale = 1
  self.status = { x = 0, y = H - M - dlh, w = W, h = dlh + M }
  self.bottom = self.status.y - T.space.m
  self.width = W - 2 * M
end

--- Places the written question (if any) and the answer below it.
function Demo:placePrompt()
  local turn = EXAMPLES[self.example].turns[self.turn]
  self.prompt = nil
  self.top = self.top0
  if not turn.prompt then return end
  local lh = paint.line_height("heading")
  local lines = draw.wrap(paint.env(self.M, self.top0, self.width), turn.prompt, "heading", self.width)
  local words, ops = 0, {}
  for i, line in ipairs(lines) do
    local x = self.M
    for word in line:gmatch("%S+") do
      words = words + 1
      ops[#ops + 1] = { text = word, x = x, y = self.top0 + (i - 1) * lh, role = "heading" }
      x = x + paint.text_width(word .. " ", "heading")
    end
  end
  local rule_y = self.top0 + #lines * lh + T.space.s
  self.prompt = { words = ops, shown = 0, rule_y = rule_y,
    rect = { x = self.M - 8, y = self.top0 - 8, w = self.width + 16, h = rule_y - self.top0 + 24 } }
  self.top = rule_y + T.space.m
end

--- Lays out the session's tree at this example's size.
function Demo:buildPage()
  local ex = EXAMPLES[self.example]
  paint.scale = ex.scale
  local env = paint.env(self.M, self.top, self.width)
  env.scale = ex.space
  env.whole = true
  env.selected = self.selected
  local cur = self:docMode() and self.opened
  -- Parts an edit added start under the user's ink (doc.apply_edit, layout "Below").
  if cur and cur.below and #cur.below > 0 then env.below = doc.below_ids(self.session:root(), cur.below) end
  -- An edit drawn while it streams: its new parts, and the names it still owes, start under the user's ink too.
  local L = self.live
  if L and L.y and self.session:root() then
    env.below = env.below or {}
    local stack = { self.session:root() }
    while #stack > 0 do
      local n = table.remove(stack)
      if not L.ids0[n.id] and (n.parent == nil or L.ids0[n.parent.id]) then
        env.below[n.id] = max(env.below[n.id] or 0, L.y)
      end
      for _, a in ipairs(n.awaiting or {}) do env.below["await:" .. a.name] = L.y end
      for _, c in ipairs(n.children) do stack[#stack + 1] = c end
    end
  end
  local page = layout.build(self.session:root(), env)
  paint.scale = 1
  -- A document page hides its removed components in place: no reflow.
  if cur and #cur.removed > 0 then
    local hidden = doc.hidden(self.session:root(), cur.removed)
    if next(hidden) then
      local items = {}
      for _, item in ipairs(page.items) do
        if not hidden[item.id] then items[#items + 1] = item end
      end
      page.items = items
      for id in pairs(hidden) do page.boxes[id] = nil end
    end
  end
  -- A field written by hand shows the ink, not its stand-in value.
  for _, item in ipairs(page.items) do
    if item.tap == "write" and self.pen:hasInk(item.id) then
      local kept = {}
      for _, op in ipairs(item.ops) do
        if not (op.op == "text" and op.text == HANDWRITING) then kept[#kept + 1] = op end
      end
      item.ops = kept
    end
  end
  return page
end

function Demo:library(path)
  local lib = self.libs[path]
  if not lib then
    lib = assert(openui.library(read(REPO .. "/" .. path)))
    self.libs[path] = lib
  end
  return lib
end

function Demo:start()
  self.generation = (self.generation or 0) + 1
  local ex = EXAMPLES[self.example]
  if self.frame_scale ~= self:chrome() then self:layoutFrame() end
  local turn = ex.turns[self.turn]
  local page -- the document page to show (remote example)
  if ex.remote then
    self.program = ""
    self:openStore()
    page = self.store:page(self.doc.pages[self.doc.current])
  else
    self:stopRemote()
    self.program = read(REPO .. "/examples/" .. turn.file)
      or ('root = Card([TextContent("examples/' .. turn.file .. ' is missing")])')
  end
  self:placePrompt()
  self.pen:clear()
  self.event = nil
  self.hint = nil -- a short note about the document in the status line
  self.sample = 0
  self.selected = {}
  self.marks = {} -- hand marks on pressed buttons, drawn over the page
  self.sent = page and page.sent_at or nil -- when the last answer went to the assistant
  self.cur, self.opened, self.unmapped = page, nil, {}
  self.session = openui.session{
    library = self:library(ex.library),
    on_action = function(ev) self:hostEvent(ev) end,
    on_error = function(list)
      for _, e in ipairs(list) do logger.warn("hand-demo: openui error", e.code, e.statementId, e.message) end
    end,
    state = page and page.state or nil,
  }
  self.batch = batcher.new{ interval = T.batch.interval }
  self.page = { items = {}, boxes = {}, skipped = {}, bottom = self.top }
  self.pos = 0
  self.writing = true
  self.pen_step = 0
  self.pen_rect = nil
  self.pen_ticking = false -- timers of the page before end with its generation
  self.reading, self.answer_y = false, nil -- the reading sign (updateReading)
  self.live = nil -- an edit of this page drawn while it streams (beginLive)
  -- Auto-answer: one state per page on show (koreader.paper).
  self.auto = (ex.remote and AUTO_ASK) and paper.auto{ pause = AUTO_ASK_PAUSE, sign = READING_SIGN } or nil
  self.auto_ticking = nil
  self.counts = { batches = 0, pen = 0, full = 0 }
  self.t0 = now()
  UIManager:setDirty(self, "full")
  if ex.remote then
    -- The page comes from the document; the bridge adds pages to it.
    self.writing = false
    self:startRemote()
    self:openDoc(page)
    return
  end
  local wait = 0
  if self.prompt then
    for i = 1, #self.prompt.words do
      self:after(i * WORD, function()
        self.prompt.shown = i
        local g = geom(self.prompt.rect)
        UIManager:setDirty(self, function() return "fast", g end)
      end)
    end
    wait = #self.prompt.words * WORD
  end
  self:after(wait + THINK, function() self:step() end)
  self.pen_ticking = true
  self:after(wait + T.batch.pen_tick, function() self:penTick() end)
end

--- An event for the assistant (from the session, or a follow-up tap): shown
--- in the status line and logged. The model's next reply is the next turn:
--- a new page.
function Demo:hostEvent(ev)
  -- One answer per page: repeat taps would send it again.
  if self.sent and now() - self.sent < RESEND then
    logger.info("hand-demo: event ignored, answer already sent:", ev.humanFriendlyMessage)
    return
  end
  if not self:mayAnswer() then return end
  -- A page answers whoever wrote it: on Claude's answer page the press is
  -- the next turn of that conversation, sent like an ask.
  if EXAMPLES[self.example].remote and self:answersClaude() then
    self:askClaude(ev)
    return
  end
  self.sent = now()
  if self:docMode() and self.cur then self.cur.sent_at = self.sent end
  self.event = "sent: " .. tostring(ev.humanFriendlyMessage)
  logger.info("hand-demo: event", ev.type, ev.humanFriendlyMessage, openui.json.encode(ev.formState))
  if EXAMPLES[self.example].remote then
    self:sendAction(ev)
    self:dirtyStatus()
    return
  end
  if EXAMPLES[self.example].turns[self.turn + 1] then
    self:after(1.2, function()
      self.turn = self.turn + 1
      self:start()
    end)
  end
end

--- A press: the button reacts at once, as on paper (a hand ring round it
--- and a tick beside it, with a fast refresh of that spot only), then the
--- press goes to the session. While an answer is on its way, presses only
--- log, so a slow reply is never sent twice.
function Demo:press(id)
  if self.sent and now() - self.sent < RESEND then
    logger.info("hand-demo: press ignored, answer already sent")
    return
  end
  if not self:mayAnswer() then return end
  if self:answersClaude() and self:claudeBusy() then
    logger.info("hand-demo: press ignored, Claude is busy")
    self.hint = "Claude is still answering"
    self:dirtyStatus()
    return
  end
  for _, item in ipairs(self.page.items) do
    if item.id == id and item.tap == "press" then
      self:markPressed(item)
      self:notePressed(id)
      break
    end
  end
  self:input(self.session:press(id))
end

--- `quiet`: no refresh (the page is drawn whole next).
function Demo:markPressed(item, quiet)
  local st, m = T.style("mark"), T.space.xs
  local key = "pressed/" .. tostring(item.id)
  local ops = {}
  for _, pts in ipairs(hand.ellipse(item.x + item.w / 2, item.y + item.h / 2, item.w / 2 + m, item.h / 2 + m,
    st, hand.seed(key))) do
    ops[#ops + 1] = { op = "stroke", pts = pts, pen = T.pen.medium }
  end
  local size = item.h * 0.8
  local tx = item.x + item.w + 2 * m
  for _, pts in ipairs(hand.tick(tx, item.y + item.h * 0.1, size, st, hand.seed(key .. "/tick"))) do
    ops[#ops + 1] = { op = "stroke", pts = pts, pen = T.pen.bold }
  end
  self.marks[#self.marks + 1] = { x = item.x, y = item.y, ops = ops }
  if quiet then return end
  local pad = 2 * m + 2 * T.pen.bold
  local g = geom({ x = item.x - pad, y = item.y - pad, w = item.w + 2 * pad + 2 * m + size, h = item.h + 2 * pad })
  UIManager:setDirty(self, function() return "fast", g end)
end

-- New document: a clean slate, the old document archived ------------------------

--- A finger held on the cross (remote example): NEW_DOC_HOLD s after the
--- touch, the New document question. KOReader's "hold" comes after its own
--- hold delay; the rest is waited here, and a release before ends it.
function Demo:onHoldDemo(_, ges)
  if self.closed or not self:docMode() or self.confirm or not (ges and ges.pos) then return false end
  if not inside({ x = ges.pos.x, y = ges.pos.y }, self.close) then return false end
  if self.pen:near() then return true end -- a resting hand
  local token = {}
  self.holding = token
  UIManager:scheduleIn(math.max(0, NEW_DOC_HOLD - hold_interval()), function()
    if self.holding ~= token or self.closed then return end
    self.holding = nil
    self:askNewDocument()
  end)
  return true
end

function Demo:onHoldReleaseDemo()
  if not self.holding then return false end
  self.holding = nil -- let go too soon: nothing happens
  return true
end

--- Shows the question: a small hand-drawn card in the middle of the page,
--- with Yes and No (onConfirm).
function Demo:askNewDocument()
  if self.confirm or self.closed or not self:docMode() then return end
  local W, H, M = self.dimen.w, self.dimen.h, self.M
  local plh, llh = paint.line_height("prose"), paint.line_height("label")
  local text_w = max(paint.text_width(CONFIRM_TEXT, "prose"), paint.text_width(CONFIRM_NOTE, "label"))
  local w = min(W - 2 * M, text_w + 2 * M)
  local bw = max(paint.text_width("Yes", "label"), paint.text_width("No", "label")) + 4 * T.space.m
  local bh = llh + 2 * T.space.s
  local h = M + plh + T.space.s + llh + T.space.l + bh + M
  local box = { x = floor((W - w) / 2), y = floor((H - h) / 2), w = w, h = h }
  local by = box.y + M + plh + T.space.s + llh + T.space.l
  local mid = box.x + w / 2
  self.confirm = {
    box = box, plh = plh,
    yes = { x = floor(mid - T.space.l - bw), y = by, w = bw, h = bh, label = "Yes" },
    no = { x = floor(mid + T.space.l), y = by, w = bw, h = bh, label = "No" },
  }
  logger.info("hand-demo: asking whether to start a new document")
  self:dirtyConfirm()
end

function Demo:dirtyConfirm()
  local c = self.confirm
  if not c or self.closed then return end
  local pad = 3 * T.rough.max_offset * T.unit + T.pen.bold
  local b = c.box
  local g = geom({ x = b.x - pad, y = b.y - pad, w = b.w + 2 * pad, h = b.h + 2 * pad })
  UIManager:setDirty(self, function() return "ui", g end)
end

--- A tap while the question is up: Yes starts a new document, No closes
--- the question; a tap elsewhere does nothing.
function Demo:onConfirm(p)
  local c = self.confirm
  if not c then return end
  local yes, no = inside(p, c.yes), inside(p, c.no)
  if not yes and not no then return end
  self:dirtyConfirm() -- the page comes back where the card was
  self.confirm = nil
  if yes then self:newDocument(nil) end
end

function Demo:paintConfirm(bb, x, y)
  local c, M = self.confirm, self.M
  local b = c.box
  bb:paintRect(x + b.x, y + b.y, b.w, b.h, Blitbuffer.COLOR_WHITE)
  for _, pts in ipairs(hand.box(b.x, b.y, b.w, b.h, T.style("frame"), 51)) do paint.stroke(bb, x, y, pts, T.pen.medium) end
  paint.text(bb, x, y, { text = CONFIRM_TEXT, x = b.x + M, y = b.y + M, role = "prose" })
  paint.text(bb, x, y, { text = CONFIRM_NOTE, x = b.x + M, y = b.y + M + c.plh + T.space.s, role = "label" })
  for i, r in ipairs({ c.yes, c.no }) do
    for _, pts in ipairs(hand.box(r.x, r.y, r.w, r.h, T.style("mark"), 52 + i)) do
      paint.stroke(bb, x, y, pts, T.pen.medium)
    end
    local tw = paint.text_width(r.label, "label")
    paint.text(bb, x, y, { text = r.label, x = r.x + (r.w - tw) / 2, y = r.y + T.space.s, role = "label" })
  end
end

--- Starts a new document: the current one is saved and archived (its files
--- move to openui-doc/archive/<UTC time>/, doc.archive; nothing is deleted)
--- and the remote example shows an empty document that waits for Claude.
--- `token` nil: the user's Yes; the bridge is told (POST /kobo/new-document)
--- and starts afresh too. `token`: the bridge's new_document; the tablet
--- remembers it and only reports its archive. An empty document is not
--- archived.
function Demo:newDocument(token)
  if not self:docMode() then return end
  local r = self.remote
  if self.confirm then
    self.confirm = nil
    UIManager:setDirty(self, "full")
  end
  self.report = nil
  if r and r.asking then
    r.asking.req:cancel()
    r.asking = nil
  end
  local n = #self.doc.pages
  local info
  if n > 0 then
    local err
    info, err = self.store:archive()
    if not info then
      logger.warn("hand-demo: the document could not be archived, it stays:", err)
      self.hint = "could not archive the document: " .. clip(err)
      self:dirtyStatus()
      return
    end
    logger.info(string.format("hand-demo: new document; %d pages archived to %s (%d files), %d archives kept",
      n, tostring(info.dir or info.name), info.moved or 0, info.archives or 0))
  else
    logger.info("hand-demo: new document; the document was empty, nothing archived")
  end
  self.doc = self.store.doc
  if token then
    self.doc.reset = token
    self.store:changed(nil)
  end
  self.sent = nil
  self.event = nil
  self:start()
  -- After start(), which clears the hint.
  self.hint = n > 0 and string.format("new document, %d pages archived", n) or "new document"
  self:dirtyStatus()
  if r then
    self:sendRemote("/kobo/new-document", {
      archived = n,
      archives = info and info.archives or nil,
      -- A retried POST for the same new document is a no-op on the bridge.
      doc = (n > 0 and not token) and self.doc.epoch or nil,
      reset = token,
    }, NEW_DOC_TRIES)
  end
end

-- Remote: pages from the bridge ------------------------------------------------

--- Starts listening to the bridge, once; it keeps listening across pages.
function Demo:startRemote()
  if self.remote then return end
  local base = bridge_url()
  local r = { base = base, state = "connecting", page = nil, have = nil }
  self.remote = r
  r.box = stream.outbox{
    on_error = function(message, again)
      logger.info("hand-demo: remote send failed:", message, again and "(will retry)" or "(dropped)")
    end,
  }
  r.listener = stream.listen{
    base = base,
    have = self.doc and self.doc.have or nil,
    reset = self.doc and self.doc.reset or nil,
    on_reset = function(token)
      if self.remote ~= r or self.closed then return end
      -- An agent's new_document: archive here too (the bridge has already started afresh).
      logger.info("hand-demo: remote, the bridge started a new document:", token)
      self:newDocument(token)
    end,
    on_status = function(state, message, wait)
      if self.remote ~= r then return end
      r.state, r.message, r.wait = state, message, wait
      logger.info("hand-demo: remote", state, message or "", wait or "")
      self:dirtyStatus()
    end,
    on_page = function(id, kind, edit)
      if self.remote ~= r or self.closed then return end
      r.waiting = nil -- the agent (or Claude) answered
      if edit then
        -- An edit of page `edit`: collected, then merged once whole (on_page_done).
        logger.info("hand-demo: remote edit", id, "of page", edit, kind or "")
        r.edit = { id = id, target = edit, kind = kind, text = "" }
        -- On show, the edit is drawn while it streams (a provisional program, beginLive).
        self:beginLive(r.edit)
        self:dirtyStatus()
        return
      end
      r.edit = nil
      logger.info("hand-demo: remote page", id, kind or "")
      r.page = id
      -- A new page goes at the end of the document; a page that comes again
      -- (after a cut) starts over in its place, keeping the user's ink.
      self:leavePage()
      local d = self.doc
      local i, page = doc.find(d, id)
      if page then
        self.store:page(page)
        page.text, page.done = "", false
      else
        page = doc.add(d, { id = id, kind = "claude", answer = kind == "answer" })
        i = #d.pages
      end
      -- Claude's answer to the user: presses on it go back to Claude.
      if kind == "answer" then page.answer = true elseif kind == "agent" then page.answer = nil end
      d.current = i
      self.store:changed(page)
      self:start()
    end,
    on_chunk = function(text, id)
      if self.remote ~= r or self.closed then return end
      local e = r.edit
      if e and e.id == id then
        if #e.text + #text <= doc.LIMITS.text then e.text = e.text .. text else e.too_long = true end
        if self.live and self.live.e == e and not e.too_long then self:liveChunk() end
        return
      end
      if r.page ~= id then return end
      local _, page = doc.find(self.doc, id)
      if not page or #page.text + #text > doc.LIMITS.text then return end
      page.text = page.text .. text
      if self.opened ~= page then return end -- the user turned to another page meanwhile
      self.program = page.text
      self.pos = #self.program
      self:input(self.session:push(text))
    end,
    on_page_done = function(id)
      if self.remote ~= r or self.closed then return end
      local e = r.edit
      if e and e.id == id then
        r.edit = nil
        self:applyEdit(e)
        self.doc.have = id
        self.store:changed(nil)
        return
      end
      if r.page ~= id then return end
      r.page, r.have = nil, id
      local _, page = doc.find(self.doc, id)
      if page then
        page.done = true
        self.doc.have = id
        self.store:changed(page)
      end
      if not page or self.opened ~= page then
        self:dirtyStatus()
        return
      end
      self.batch:add(self.session:finish())
      self.writing = false
      self:flush()
      self:restoreMarks()
      self:fitPage()
      self:updateReading()
      if REMOTE_SCRIPT and Device:isEmulator() then self:after(REMOTE_SCRIPT, function() self:remoteScript() end) end
    end,
    on_page_cut = function(id, message)
      if self.remote ~= r then return end
      if r.edit and r.edit.id == id then
        if self.live and self.live.e == r.edit then self:endLive(true) end
        r.edit = nil -- it comes again whole
        self:dirtyStatus()
        return
      end
      if r.page ~= id then return end
      -- The bridge sends the whole page again on the next connection.
      logger.info("hand-demo: remote page cut:", id, message)
      r.page = nil
      self.writing = false
      self:dirtyStatus()
    end,
  }
  logger.info("hand-demo: remote, listening to", base)
end

function Demo:stopRemote()
  local r = self.remote
  if not r then return end
  self.remote = nil
  r.listener:stop()
  r.box:stop()
  if r.asking then r.asking.req:cancel() end
end

--- True on Claude's answer page: its presses and follow-ups go to Claude.
function Demo:answersClaude()
  return self:docMode() and self.cur ~= nil and self.cur.answer == true
end

--- True while Claude answers (an ask on its way) or a page or an edit streams.
function Demo:claudeBusy()
  local r = self.remote
  return r ~= nil and (r.asking ~= nil or r.page ~= nil or r.editing ~= nil or r.edit ~= nil)
end

-- Auto-answer: the paper answers the user's writing ----------------------------

--- New free ink was kept on the page on show. An ask still waiting for its
--- first text is dropped (the bridge stops Claude); the page is asked about
--- again after the next pause.
function Demo:autoWrote()
  local a = self.auto
  if not a or not self:docMode() then return end
  if a:wrote() == "cancel" then
    local r = self.remote
    if r and r.asking and r.asking.auto then
      r.asking.req:cancel()
      r.asking = nil
      logger.info("hand-demo: auto-answer cancelled, the user writes more")
      self:dirtyStatus()
    end
  end
  self:autoArm()
  self:updateReading()
end

--- Looks at the pen every AUTO_TICK s while new writing waits to be asked about.
function Demo:autoArm()
  local a = self.auto
  if not a or self.auto_ticking == a then return end
  self.auto_ticking = a
  local function tick()
    if self.closed or self.auto ~= a then return end
    self:autoStep()
    if a:active() then
      UIManager:scheduleIn(AUTO_TICK, tick)
    else
      self.auto_ticking = nil
    end
  end
  UIManager:scheduleIn(AUTO_TICK, tick)
end

--- One look: asks once the pen has been away AUTO_ASK_PAUSE s (koreader.paper).
function Demo:autoStep()
  local a = self.auto
  if not a then return end
  local busy = self.pen.down ~= nil or self.confirm ~= nil or self.writing or self:claudeBusy()
    or (self.remote ~= nil and self.remote.waiting ~= nil) -- an agent took the ask and still answers
    or not self.remote or not self.cur or self.opened ~= self.cur
  local act = a:step(now(), self.pen:lastSeen(), busy)
  if act == "ask" then
    logger.info("hand-demo: auto-answer, the pen left", AUTO_ASK_PAUSE, "s ago: asking about page", self.cur.id)
    if not self:askClaude(nil, true) then a:failed() end
  end
  self:updateReading()
end

--- Where an answer appended to the page on show starts: under the user's
--- lowest free ink and under the page's content (koreader.paper).
function Demo:answerTop()
  local ex = EXAMPLES[self.example]
  local low = doc.ink_bottom({ ink = self.pen:freeInk() })
  local content = (self.opened and self.opened.text ~= "") and self.page.bottom or nil
  return paper.answer_top(low, content, math.floor(T.space.l * ex.space + 0.5)) or self.top
end

--- The room left under the user's writing: lines of prose at the page's type size and pixels.
function Demo:spaceLeft()
  local sp = paper.space_left(self:answerTop(), self.bottom, self:lineHeight("prose"))
  return { lines = sp.lines, px = sp.px, width = floor(self.width) }
end

--- The reading sign: the pen scribble where the answer will go, while the
--- page is about to be asked about or the question is on its way. The
--- answer's own writing takes over from it.
function Demo:updateReading()
  local r, a, cur = self.remote, self.auto, self.cur
  local on = false
  if self:docMode() and cur and self.opened == cur and not self.writing and not self.confirm then
    on = (a ~= nil and a.sign)
      or (r ~= nil and r.asking ~= nil and r.asking.page == cur.id and not r.asking.action)
      or (r ~= nil and r.waiting ~= nil and r.waiting.page == cur.id)
      or (r ~= nil and r.editing ~= nil and r.editing.page == cur.id)
  end
  on = on and true or false
  if on == (self.reading or false) then return end
  self.reading = on
  if on then
    self.answer_y = self:answerTop()
    local old = self.pen_rect
    self.pen_rect = self:penRect()
    if old then
      local g = geom(old)
      UIManager:setDirty(self, function() return "ui", g end)
    end
    self:startPenTick(true)
  else
    if not self.writing then self.answer_y = nil end
    local old = self.pen_rect
    if old and not self.writing then
      self.pen_rect, self.pen_step = nil, 0
      local g = geom(old)
      UIManager:setDirty(self, function() return "ui", g end)
    end
  end
end

--- The page on show goes to Claude, as a PNG with its form state (POST
--- /kobo/ask): by itself after the user wrote on it (`auto`, see
--- autoStep), or with `ev`, a press or follow-up on Claude's answer page,
--- the next turn of the conversation (its message, params and form state go
--- with it). The room left under the user's writing goes with it. Claude's
--- answer comes through the listen, as an edit of the page drawn while
--- Claude writes it, or as a new page. One ask at a time; a press is sent
--- once per page within RESEND s. Returns true when the ask went out.
function Demo:askClaude(ev, auto)
  local r, page = self.remote, self.opened
  if not self:docMode() or not r or not page or page ~= self.cur then return false end
  if r.asking or r.page or r.edit then
    logger.info("hand-demo: ask ignored, Claude is busy")
    if ev then
      self.hint = "Claude is still answering"
      self:dirtyStatus()
    end
    return false
  end
  if not auto and self.sent and now() - self.sent < RESEND then
    logger.info("hand-demo: ask ignored, this page was sent already")
    return false
  end
  -- A report still due for this page goes with the ask instead.
  local kinds = { [ev and "press" or "ask"] = true }
  if self.report and self.report.page == page then
    for k in pairs(self.report.kinds) do kinds[k] = true end
    self.report = nil
  end
  self:stashPage()
  local png, err = self:pagePNG()
  if not png then
    logger.warn("hand-demo: ask, no page PNG:", err)
    self.hint = "could not take a picture of the page"
    self:dirtyStatus()
    return false
  end
  local report = self:reportBody(page, kinds, png)
  -- An agent that listens gets the handwriting of each field too, as with an action.
  local ink = self:fieldInkList()
  if #ink > 0 then report.fieldInk = openui.js.array(ink) end
  if ev then
    report.action = { type = ev.type, humanFriendlyMessage = ev.humanFriendlyMessage, params = ev.params,
      formName = ev.formName }
    if ev.formState ~= nil then report.formState = ev.formState end
  end
  if auto then report.auto = true end
  local space = self:spaceLeft()
  report.space = space
  local ok, body = pcall(openui.json.encode, report)
  if not ok then
    logger.warn("hand-demo: ask, could not encode:", body)
    return false
  end
  -- A press waits RESEND s before it may be sent again; writing on the page never does.
  if not auto then
    self.sent = now()
    page.sent_at = self.sent
    self.store:changed(page)
  end
  self.hint, self.event = nil, ev and ("sent: " .. tostring(ev.humanFriendlyMessage)) or nil
  local a = { page = page.id, action = ev ~= nil, auto = auto == true }
  local state = self.auto
  r.asking = a
  a.req = stream.ask{
    base = r.base,
    body = body,
    on_started = function(id, how)
      if self.remote ~= r or r.asking ~= a then return end
      r.asking = nil
      if a.auto and self.auto == state and state then state:started() end
      if how == "agent" then
        -- The agent in the user's session answers, with a page or an edit.
        logger.info("hand-demo: ask, the agent that listens answers page", page.id)
        local w = { page = page.id }
        r.waiting = w
        UIManager:scheduleIn(AGENT_WAIT, function()
          if r.waiting == w then
            r.waiting = nil
            self:updateReading()
            self:dirtyStatus()
          end
        end)
      elseif how == "edit" then
        logger.info("hand-demo: ask, Claude writes an edit of page", id)
        local w = { page = id }
        r.editing = w
        UIManager:scheduleIn(EDIT_WAIT, function()
          if r.editing == w then
            r.editing = nil
            self:updateReading()
            self:dirtyStatus()
          end
        end)
      else
        logger.info("hand-demo: ask, Claude writes page", id)
        local _, answer = doc.find(self.doc, id)
        if answer and not answer.answer then
          answer.answer = true
          self.store:changed(nil)
        end
      end
      self:updateReading()
      self:dirtyStatus()
    end,
    on_error = function(message)
      if self.remote ~= r or r.asking ~= a then return end
      r.asking = nil
      if a.auto and self.auto == state and state then state:failed() end
      logger.warn("hand-demo: ask failed:", message)
      -- Nothing was answered: the page may be asked again at once.
      page.sent_at = nil
      if self.cur == page then self.sent = nil end
      self.event = nil
      self.hint = "Claude could not answer: " .. clip(message)
      self:updateReading()
      self:dirtyStatus()
    end,
  }
  logger.info("hand-demo: asked Claude about page", page.id, auto and "(auto)" or "",
    ev and ("(press: " .. tostring(ev.humanFriendlyMessage) .. ")") or "",
    string.format("space %d lines, %d px", space.lines, space.px), #body, "bytes")
  self:updateReading()
  self:dirtyStatus()
  return true
end

--- Posts JSON to the bridge, in order with the rest; `tries` > 1 for actions.
function Demo:sendRemote(path, value, tries)
  local r = self.remote
  if not r then return end
  local ok, body = pcall(openui.json.encode, value)
  if not ok then
    logger.warn("hand-demo: remote, could not encode:", body)
    return
  end
  r.box:push(r.base .. path, body, tries)
end

--- Every decided pen gesture, as the pen logs it ("openui pen: tap -> press 12").
function Demo:sendGesture(action, g)
  local target = action and (action.id or action.target)
  self:sendRemote("/kobo/event", {
    page = (self:docMode() and self.cur and self.cur.id) or (self.remote and (self.remote.page or self.remote.have)) or "",
    gesture = g and g.kind or "?",
    action = action and (action.tap or action.kind) or "nothing",
    target = target ~= nil and tostring(target) or nil,
  }, 1)
end

--- An OpenUI action for the agent, with the ink of every handwritten field.
function Demo:sendAction(ev)
  local r = self.remote
  if not r then return end
  local ink = self:fieldInkList()
  -- The whole page as drawn: OpenUI, ink and marks, removed parts left out.
  local page_png, perr = self:pagePNG()
  if not page_png then logger.warn("hand-demo: remote, no page PNG:", perr) end
  self:sendRemote("/kobo/action", {
    -- A continuation page answers as the page it continues (the agent's page).
    page = (self:docMode() and self.cur and (self.cur.cont or self.cur.id)) or r.page or r.have or "",
    type = ev.type,
    humanFriendlyMessage = ev.humanFriendlyMessage,
    params = ev.params,
    formName = ev.formName,
    formState = ev.formState,
    ink = openui.js.array(ink),
    pagePng = page_png,
  }, 3)
end

--- The handwriting of each field on show, as { id, name, png } (base64 PNG).
function Demo:fieldInkList()
  local ink, ids = {}, {}
  for id in pairs(self.session and self.session.nodes or {}) do
    if self.pen:hasInk(id) then ids[#ids + 1] = id end
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local png, err = self.pen:fieldPNG(id)
    local f = self.session:field(id)
    if png then
      ink[#ink + 1] = { id = id, name = f and f.name or nil, png = png }
    else
      logger.warn("hand-demo: remote, no PNG for field", id, err)
    end
  end
  return ink
end

--- An edit from the bridge (OpenUI edit mode, spec 7), whole: merged into
--- its page with openui.merge; the page changes in place (doc.apply_edit),
--- redrawn with only the changed parts refreshed when it is on show. The
--- merged text, or why there is none, goes back to the bridge.
function Demo:applyEdit(e)
  local d = self.doc
  local r = self.remote
  if r and r.editing and r.editing.page == e.target then r.editing = nil end
  -- The edit was drawn while it streamed: the spec's merge below is what the page keeps.
  local live = self.live and self.live.e == e and self.live or nil
  local i, page = doc.find(d, e.target)
  local function refuse(why)
    if live then self:endLive(true) end
    logger.warn("hand-demo: edit", e.id, "of page", e.target, "not applied:", why)
    self.hint = "an edit could not be applied: " .. clip(why)
    self:dirtyStatus()
    self:sendRemote("/kobo/page", { page = e.target, kind = page and page.kind or "claude", change = "edit", ink = false,
      removed = openui.js.array({}), edit = e.id, editError = why }, 3)
  end
  if not page then return refuse("the tablet has no such page") end
  self.store:page(page)
  if e.too_long then return refuse("the patch is too long") end
  if page.kind == "claude" and page.text == "" then return refuse("the tablet does not have this page's text") end
  local merged = openui.merge(page.text, e.text)
  if merged == "" then return refuse("the patch has no statements") end
  if #merged > doc.LIMITS.text then return refuse("the merged page is too large") end
  local ex = EXAMPLES[self.example]
  local on_show = self:docMode() and page == self.opened and page == self.cur and self.session ~= nil
  if live and not on_show then self:endLive(false) end
  live = on_show and live or nil
  if on_show and not live then self:stashPage() end
  -- Parts the edit adds start under the user's lowest free ink, a line gap below it (the page's own spacing).
  local low = doc.ink_bottom(page)
  local below = low and (low + math.floor(T.space.l * ex.space + 0.5)) or nil
  if live then below = live.y end -- where the parts were drawn while they streamed
  local ok, err = pcall(function()
    if live then
      -- The session shows the provisional program; the page's parts follow
      -- the edit from the page's own program, read in a scratch session.
      local free = {}
      for k, st in ipairs(self.pen:freeInk()) do free[k] = st end
      page.ink = free
      local s = openui.session{ library = self:library(ex.library), state = page.state }
      s:update(page.text, false)
      doc.apply_edit(page, merged, s, { below = below })
      self.live = nil
      self.writing = false
      self.answer_y = nil
      local ch = self.session:update(merged, false)
      self.program, self.pos = merged, #merged
      local root, fields = self.session:root(), {}
      self.unmapped = {}
      for path, f in pairs(page.fields) do
        local node = doc.node_at(root, path)
        if node then fields[node.id] = f else self.unmapped[path] = f end
      end
      self.pen:setInk(page.ink, fields)
      self.batch:add(ch)
      self:flush()
      self:restoreMarks()
    elseif on_show then
      local ch = doc.apply_edit(page, merged, self.session, { below = below })
      self.program, self.pos = merged, #merged
      -- The pen keeps field ink by node id: map the (followed) paths again.
      local root, fields = self.session:root(), {}
      self.unmapped = {}
      for path, f in pairs(page.fields) do
        local node = doc.node_at(root, path)
        if node then fields[node.id] = f else self.unmapped[path] = f end
      end
      self.pen:setInk(page.ink, fields)
      self.batch:add(ch)
      self:flush()
      self:restoreMarks()
    else
      local s = openui.session{ library = self:library(ex.library), state = page.state }
      s:update(page.text, false)
      doc.apply_edit(page, merged, s, { below = below })
    end
  end)
  if not ok then return refuse("applying it failed: " .. tostring(err)) end
  if page.kind == "blank" then
    -- A blank page the user wrote on now holds OpenUI: Claude's answer page when Claude wrote it.
    page.kind = "claude"
    page.answer = e.kind == "answer" or nil
    if on_show then UIManager:setDirty(self, "ui") end
  end
  self.store:changed(page)
  logger.info("hand-demo: edit", e.id, "applied to page", page.id, #merged, "bytes")
  self.hint = on_show and "Claude wrote on this page" or ("page " .. i .. " changed")
  self:dirtyStatus()
  local removed = {}
  for k, x in ipairs(page.removed) do removed[k] = { path = x.path, name = x.name, type = x.type } end
  local st = page.state
  if on_show then
    local oks, snap = pcall(self.session.state, self.session)
    if oks then st = snap end
  end
  local png
  if on_show then png = self:pagePNG() end
  self:sendRemote("/kobo/page", { page = page.id, kind = page.kind, change = "edit", number = i, count = #d.pages,
    ink = doc.has_ink(page), removed = openui.js.array(removed), formState = st, png = png, edit = e.id,
    text = merged }, 3)
  if on_show then self:fitPage() end
  self:updateReading()
end

--- An edit of the page on show starts streaming: it is drawn as it comes,
--- like a page (koreader.paper, "Live edit"): parts whose statements are
--- complete, placeholders for names still to come, text line by line, the
--- pen scribble at the writing point, batched refreshes. Its new parts start
--- under the user's lowest ink. applyEdit merges the whole patch at the end.
function Demo:beginLive(e)
  local page = self.opened
  if not self:docMode() or not page or page ~= self.cur or page.id ~= e.target or not self.session then return end
  if page.kind == "claude" and page.text == "" then return end -- applyEdit refuses it
  if self.live and self.live.e == e then return end
  self:stashPage()
  local ex = EXAMPLES[self.example]
  local low = doc.ink_bottom(page)
  local y = low and (low + math.floor(T.space.l * ex.space + 0.5)) or nil
  local ids0 = {}
  local stack = { self.session:root() }
  while #stack > 0 do
    local n = table.remove(stack)
    if n then
      ids0[n.id] = true
      for _, c in ipairs(n.children) do stack[#stack + 1] = c end
    end
  end
  self.live = { e = e, paper = paper.live(page.text), y = y, ids0 = ids0, shown = page.text }
  logger.info("hand-demo: drawing the edit of page", page.id, "while it streams")
  self.answer_y = y
  self.writing = true
  self:updateReading()
  self.pen_rect = self:penRect()
  self:startPenTick(true)
  self:dirtyStatus()
end

--- The streamed patch grew: the provisional program goes to the session.
function Demo:liveChunk()
  local L = self.live
  if not L then return end
  local ok, text = pcall(L.paper.text, L.paper, L.e.text)
  if not ok or text == L.shown then return end
  L.shown = text
  self.program, self.pos = text, #text
  self:input(self.session:update(text, true))
end

--- Stops drawing the streaming edit. `revert`: the page shows its own
--- program again (the edit was cut, or refused).
function Demo:endLive(revert)
  local L = self.live
  if not L then return end
  self.live = nil
  self.writing = false
  self.answer_y = nil
  local page = self.opened
  if revert and page and self.session then
    self.program, self.pos = page.text, #page.text
    self.batch:add(self.session:update(page.text, false))
    self:flush()
    self:restoreMarks()
  end
  self:updateReading()
  self:dirtyStatus()
end

--- An answer that does not fit the page on show continues on a new page
--- right after it (koreader.paper, "Overflow"): the root's children are
--- split at the first one that does not fit; that one and the rest move to
--- the continuation page, under a "continued" note, and this page ends
--- with "continued on next page". What the user did on the moved parts
--- (struck out, handwriting, pressed marks) and the form state go with
--- them; the free ink stays. Both pages go to the bridge (POST /kobo/page).
function Demo:fitPage()
  local page = self.opened
  if not self:docMode() or not page or page ~= self.cur or page.kind ~= "claude" or not page.done then return end
  if page.text == "" or self.live or self.writing then return end
  local r = self.remote
  if r and (r.page == page.id or (r.edit and r.edit.target == page.id)) then return end
  if (self.page.bottom or 0) <= self.bottom then return end
  local root = self.session:root()
  if not root or #root.children < 1 then return end
  -- Each root child's lowest drawn point.
  local function bottom_of(n)
    local b = self.page.boxes[n.id]
    local low = b and (b.y + b.h) or nil
    for _, c in ipairs(n.children) do
      local cb = bottom_of(c)
      if cb and (not low or cb > low) then low = cb end
    end
    return low
  end
  local bottoms, names, n = {}, {}, #root.children
  for k, c in ipairs(root.children) do
    bottoms[k] = bottom_of(c)
    names[k] = c.statement or false
  end
  -- Room for the note and the root's own frame under it.
  local limit = self.bottom - 2 * self:lineHeight("prose")
  local k = paper.split_index(bottoms, limit, n)
  if not k then return end
  local first, second = paper.split(page.text, k, names)
  if not first then
    logger.warn("hand-demo: the answer does not fit page", page.id, "and cannot be split:", second)
    return
  end
  self:stashPage()
  local d = self.doc
  local i = doc.find(d, page.id)
  if not i then return end
  local kept_removed, moved_removed = paper.move_paths(page.removed, k, "path")
  local kept_pressed, moved_pressed = paper.move_paths(page.pressed, k)
  local kept_below = paper.move_paths(page.below, k, "path")
  local flist = {}
  for path, f in pairs(page.fields) do flist[#flist + 1] = { path = path, f = f } end
  table.sort(flist, function(a, b) return a.path < b.path end)
  local kept_f, moved_f = paper.move_paths(flist, k, "path")
  local function fmap(list)
    local m = {}
    for _, x in ipairs(list) do m[x.path] = x.f end
    return m
  end
  local state
  if page.state ~= nil then
    local ok, copy = pcall(function() return openui.json.decode(openui.json.encode(page.state)) end)
    if ok then state = copy end
  end
  local cp = doc.add(d, { kind = "claude", answer = page.answer, cont = page.cont or page.id, after = i })
  cp.text, cp.done = second, true
  cp.removed, cp.pressed, cp.fields, cp.state = moved_removed, moved_pressed, fmap(moved_f), state
  page.text = first
  page.removed, page.pressed, page.below, page.fields = kept_removed, kept_pressed, kept_below, fmap(kept_f)
  logger.info(string.format("hand-demo: page %s does not fit; children %d..%d continue on page %d (%s)",
    page.id, k, n, i + 1, cp.id))
  -- This page without the moved parts.
  local ch = self.session:update(first, false)
  self.program, self.pos = first, #first
  local root2, fields = self.session:root(), {}
  self.unmapped = {}
  for path, f in pairs(page.fields) do
    local node = doc.node_at(root2, path)
    if node then fields[node.id] = f else self.unmapped[path] = f end
  end
  self.pen:setInk(page.ink, fields)
  self.batch:add(ch)
  self:flush()
  self:restoreMarks()
  self.store:changed(page)
  self.store:changed(cp)
  self.hint = "continued on page " .. (i + 1)
  self:dirtyStatus()
  local function removed_of(list)
    local out = {}
    for j, x in ipairs(list) do out[j] = { path = x.path, name = x.name, type = x.type } end
    return openui.js.array(out)
  end
  local pst
  local oks, snap = pcall(self.session.state, self.session)
  if oks then pst = snap end
  self:sendRemote("/kobo/page", { page = page.id, kind = "claude", change = "split", number = i, count = #d.pages,
    ink = doc.has_ink(page), removed = removed_of(page.removed), formState = pst, png = self:pagePNG(),
    text = first }, 3)
  self:sendRemote("/kobo/page", { page = cp.id, kind = "claude", change = "continued", number = i + 1,
    count = #d.pages, ink = false, removed = removed_of(cp.removed), formState = state, continues = page.id,
    text = second }, 3)
end

--- Emulator only: answers the page as a user would, through the same paths.
function Demo:remoteScript()
  local field, button
  local function walk(n)
    if not field and (n.type == "TextArea" or n.type == "Input") then field = n end
    if not button and n.type == "Button" then button = n end
    for _, c in ipairs(n.children) do walk(c) end
  end
  local root = self.session:root()
  if root then walk(root) end
  if field then self:input(self.session:write(field.id, "Quero um café")) end
  if button then self:onPen({ kind = "press", id = button.id }, { kind = "tap", x = 0, y = 0 }) end
end

function Demo:remoteText()
  local r = self.remote
  if not r then return "remote: starting" end
  if r.state == "retrying" then
    return string.format("remote: bridge unreachable, retrying in %d s (%s)", r.wait or 0, r.base)
  elseif r.state == "connecting" then
    return "remote: connecting to " .. r.base
  elseif r.page or (self.live and r.edit) then
    return "remote: Claude is writing"
  elseif r.asking or r.waiting then
    return "remote: Claude is thinking…"
  elseif r.editing or r.edit then
    local target = r.editing and r.editing.page or r.edit.target
    if self.cur and self.cur.id == target then return "remote: Claude is thinking…" end
    local i = doc.find(self.doc, target)
    return "remote: Claude is writing on " .. (i and ("page " .. i) or "a page") .. "…"
  end
  local note = self.hint or self.event
  note = note and ("  " .. note) or ""
  -- An empty document (a fresh install, or a new document) waits for Claude.
  if not (self.doc and #self.doc.pages > 0) then return "remote: connected, waiting for Claude" .. note end
  return "remote: connected" .. note
end

function Demo:dirtyStatus()
  if self.closed or not self.status then return end
  local st = geom(self.status)
  UIManager:setDirty(self, function() return "ui", st end)
end

--- After a resume or when Wi-Fi is back, reconnect at once.
function Demo:onResume()
  if self.remote then self.remote.listener:kick() end
end

function Demo:onNetworkConnected()
  if self.remote then self.remote.listener:kick() end
end

-- The document: the remote example's pages (hosts/koreader/doc.lua) ----------

--- True on the remote example once its document is open.
function Demo:docMode() return EXAMPLES[self.example].remote == true and self.doc ~= nil end

--- Opens the saved document, once. If that fails the document lives in
--- memory only, and the demo goes on.
function Demo:openStore()
  if self.store then return end
  local ok, store = pcall(doc.store, {
    dir = DOC_DIR,
    busy = function() return self.pen:near() end,
    before = function() self:stashPage() end,
    log = function(message) logger.warn("hand-demo:", message) end,
  })
  if not ok then
    logger.warn("hand-demo: the document cannot be opened, it is kept in memory only:", store)
    local d = doc.new()
    store = { doc = d, changed = function() end, flush = function() end, page = function(_, p) return p end,
      archive = function(st)
        local fresh = doc.new()
        fresh.have, fresh.reset = st.doc.have, st.doc.reset
        local n = #st.doc.pages
        st.doc = fresh
        return { pages = n, moved = 0, archives = 0, name = "(in memory only)" }
      end }
  end
  self.store, self.doc = store, store.doc
  logger.info("hand-demo: document with", #self.doc.pages, "pages, showing", self.doc.current)
end

--- Draws document page `page` into the new session start() made: its text,
--- its ink, its removed parts and pressed buttons.
function Demo:openDoc(page)
  if not page then return end
  local r = self.remote
  local live = r ~= nil and r.page == page.id and not page.done
  self.program, self.pos = page.text, #page.text
  if page.text ~= "" then self.batch:add(self.session:update(page.text, live)) end
  -- Field ink by path; a field not there (yet) keeps its ink for later.
  local root, fields = self.session:root(), {}
  for path, f in pairs(page.fields) do
    local node = doc.node_at(root, path)
    if node then fields[node.id] = f else self.unmapped[path] = f end
  end
  self.pen:setInk(page.ink, fields)
  self.opened = page
  self.writing = live
  if live then
    self:startPenTick()
  elseif page.text ~= "" then
    self:flush()
  else
    self.page = self:buildPage()
  end
  self:restoreMarks()
  -- An edit of this page still streaming is drawn as it comes; a whole page that does not fit continues on a new one.
  local e = r and r.edit
  if e and e.target == page.id and not e.too_long then
    self:beginLive(e)
    self:liveChunk()
  elseif not live then
    self:fitPage()
  end
  self:updateReading()
end

--- Puts the page on show (its ink and form state) into the document.
function Demo:stashPage()
  local page = self.opened
  if not page or page ~= self.cur or not self.session then return end
  local free = {}
  for i, st in ipairs(self.pen:freeInk()) do free[i] = st end
  page.ink = free
  local fields = {}
  for path, f in pairs(self.unmapped) do fields[path] = f end
  for id, f in pairs(self.pen:fieldInk()) do
    local node = self.session:node(id)
    local path = node and doc.path_of(node)
    if path and #f.strokes > 0 then fields[path] = { x = f.x, y = f.y, strokes = f.strokes } end
  end
  page.fields = fields
  local ok, st = pcall(self.session.state, self.session)
  if ok then page.state = st end
end

--- Before another page is shown: its pending report goes now, its ink and
--- state into the document.
function Demo:leavePage()
  if not self:docMode() or not self.opened then return end
  if self.report and self.report.page == self.opened then self:sendReport() end
  self:stashPage()
  self.store:changed(self.opened)
end

--- Turns `delta` pages; forward on the last page adds a blank page.
function Demo:flip(delta)
  if not self:docMode() then return false end
  local d = self.doc
  local to = d.current + delta
  if to < 1 then return true end
  if to > #d.pages then
    self:stashPage()
    local last = d.pages[#d.pages]
    if last and last.kind == "blank" and not doc.has_ink(last) then
      self.hint = "this blank page is still empty"
      self:dirtyStatus()
      return true
    end
    self:leavePage()
    local page = doc.add(d, { kind = "blank" })
    d.current = #d.pages
    self.store:changed(page)
    logger.info("hand-demo: blank page", page.id, "added,", #d.pages, "pages")
    self:start()
    self.report = { page = page, kinds = { blank = true }, since = now(), last = now() }
    self:sendReport()
    return true
  end
  self:leavePage()
  d.current = to
  self.store:changed(nil)
  self:start()
  return true
end

--- Answers (buttons, follow-ups) count only on the latest page from Claude.
function Demo:mayAnswer()
  if not self:docMode() then return true end
  local latest = doc.latest_claude(self.doc)
  if latest == self.cur then return true end
  -- An answer that continues on later pages answers on each of them.
  local first = self.cur and (self.cur.cont or self.cur.id)
  if latest and first and latest.cont == first then return true end
  logger.info("hand-demo: answer ignored, not the latest page from Claude")
  self.hint = "answers go on the latest page from Claude"
  self:dirtyStatus()
  return false
end

--- Pen ink that means nothing stays on a document page, inside the page area.
function Demo:keepInk(g)
  if self.confirm or not self:docMode() or not self.opened or not g or not g.box then return false end
  local y = g.box.y + g.box.h / 2
  return y >= self.top0 and y <= self.bottom
end

--- A text line's height as drawn on this example (for eink.pen's ctx).
function Demo:lineHeight(role)
  paint.scale = EXAMPLES[self.example].scale
  local ok, h = pcall(paint.line_height, role)
  paint.scale = 1
  return ok and h or nil
end

--- Remembers a pressed button on the document page (its mark comes back).
function Demo:notePressed(id)
  local page = self:docMode() and self.opened
  local node = page and self.session:node(id)
  local path = node and doc.path_of(node)
  if not path or #page.pressed >= doc.LIMITS.pressed then return end
  for _, p in ipairs(page.pressed) do
    if p == path then return end
  end
  page.pressed[#page.pressed + 1] = path
  self.store:changed(page)
end

--- The hand marks of the page's pressed buttons that are on show.
function Demo:restoreMarks()
  self.marks = {}
  local page = self:docMode() and self.opened
  local root = self.session and self.session:root()
  if not page or not root then return end
  for _, path in ipairs(page.pressed) do
    local node = doc.node_at(root, path)
    for _, item in ipairs(node and self.page.items or {}) do
      if item.id == node.id and item.tap == "press" then
        self:markPressed(item, true)
        break
      end
    end
  end
end

--- Hides component `id` and what is inside it, in place (a strike).
function Demo:removeComponent(id)
  local page = self.opened
  local node = page and self.session:node(id)
  local path = node and doc.path_of(node)
  if not path or path == "" or #page.removed >= doc.LIMITS.removed then return end
  for _, r in ipairs(page.removed) do
    if r.path == path then return end
  end
  local box = self.page.boxes[id]
  page.removed[#page.removed + 1] = { path = path, name = node.statement, type = node.type }
  logger.info("hand-demo: removed", node.type, node.statement or path, "from page", page.id)
  self.page = self:buildPage()
  self:restoreMarks()
  if box then
    local pad = 3 * T.rough.max_offset * T.unit + T.pen.bold
    local g = geom({ x = box.x - pad, y = box.y - pad, w = box.w + 2 * pad, h = box.h + 2 * pad })
    UIManager:setDirty(self, function() return "ui", g end)
  end
  self:pageChanged("remove")
end

--- A change the user made on the document page: saved, and reported.
function Demo:pageChanged(kind)
  if not self:docMode() or not self.opened then return end
  if self.hint then
    self.hint = nil
    self:dirtyStatus()
  end
  self.store:changed(self.opened)
  self:reportSoon(kind)
end

--- Reports the page to the bridge REPORT_DELAY s after its last change.
function Demo:reportSoon(kind)
  if not self.remote then return end
  local page = self.opened
  if self.report and self.report.page ~= page then self:sendReport() end
  local t = now()
  self.report = self.report or { page = page, kinds = {}, since = t }
  self.report.kinds[kind] = true
  self.report.last = t
  if self.report.timer then return end
  self.report.timer = true
  local rep = self.report
  local function due()
    if self.closed or self.report ~= rep then return end
    local wait = rep.last + REPORT_DELAY - now()
    if wait > 0.05 or (self.pen:near() and now() - rep.since < REPORT_MAX_WAIT) then
      UIManager:scheduleIn(math.max(wait, 1), due)
      return
    end
    self:sendReport()
  end
  UIManager:scheduleIn(REPORT_DELAY, due)
end

--- POST /kobo/page: the page as drawn (PNG), its form state, its removed
--- parts. Fire-and-forget, through the same outbox as the gestures.
function Demo:sendReport()
  local rep = self.report
  self.report = nil
  local page = rep and rep.page
  if not page or page ~= self.opened or not self.remote then return end
  self:stashPage()
  local png, err = self:pagePNG()
  if not png then logger.warn("hand-demo: remote, no page PNG:", err) end
  self:sendRemote("/kobo/page", self:reportBody(page, rep.kinds, png), 1)
end

--- A page report (POST /kobo/page, and POST /kobo/ask): `kinds` is a set of change names.
function Demo:reportBody(page, kinds, png)
  local list = {}
  for k in pairs(kinds) do list[#list + 1] = k end
  table.sort(list)
  local removed = {}
  for i, r in ipairs(page.removed) do removed[i] = { path = r.path, name = r.name, type = r.type } end
  local ok_state, st = pcall(self.session.state, self.session)
  return {
    page = page.id,
    kind = page.kind,
    change = table.concat(list, ","),
    number = self.doc.current,
    count = #self.doc.pages,
    ink = doc.has_ink(page),
    removed = openui.js.array(removed),
    formState = ok_state and st or nil,
    png = png,
  }
end

--- The whole screen as drawn now, as base64 PNG (kpen.pagePNG scales it).
function Demo:pagePNG()
  local W, H = self.dimen.w, self.dimen.h
  return kpen.pagePNG(W, H, function(bb)
    local x, y = self.dimen.x, self.dimen.y
    self:paintTo(bb, 0, 0)
    self.dimen.x, self.dimen.y = x, y
  end)
end

function Demo:after(seconds, fn)
  local token = self.generation
  UIManager:scheduleIn(seconds, function()
    if self.generation ~= token or self.closed then return end
    fn()
  end)
end

--- Streams the next chunk, then draws a batch if one is due.
function Demo:step()
  local s = self.session
  if self.pos < #self.program then
    local n = max(1, floor(CPS * TICK + 0.5))
    local chunk = self.program:sub(self.pos + 1, self.pos + n)
    self.pos = self.pos + #chunk
    self.batch:add(s:push(chunk))
    if self.batch:due(now()) then self:flush() end
    self:after(TICK, function() self:step() end)
  else
    self.batch:add(s:finish())
    self.writing = false
    self:flush()
    -- The scripted input stands in for a pen, so it runs only in the emulator.
    local script = Device:isEmulator() and EXAMPLES[self.example].turns[self.turn].script or {}
    for _, act in ipairs(script) do
      self:after(act[1], function()
        local node = self:find(act[2], act[3])
        if not node then return end
        if act[4] ~= nil then
          self:input(s:write(node.id, to_value(act[4])))
        else
          self:press(node.id)
        end
      end)
    end
  end
end

--- The first node of `type` at or under the node written as `statement`.
function Demo:find(statement, type)
  local function walk(n)
    if n.type == type then return n end
    for _, c in ipairs(n.children) do
      local hit = walk(c)
      if hit then return hit end
    end
    return nil
  end
  local top = self:byStatement(statement)
  return top and walk(top) or nil
end

function Demo:byStatement(name)
  for _, n in pairs(self.session.nodes) do
    if n.statement == name then return n end
  end
  return nil
end

function Demo:input(ch)
  self.batch:add(ch)
  if self.batch:due(now()) then self:flush() end
end

--- Where the pen mark sits: under the last drawn item, and never above
--- the place an answer to the user's writing starts (answer_y).
function Demo:penRect()
  local y = self.page.bottom + T.space.s
  if self.answer_y and self.answer_y > y then y = self.answer_y end
  y = min(y, self.bottom - 70)
  return { x = self.M, y = y, w = 170, h = 70 }
end

--- Starts the pen mark's steps, once; `now`: the first step at once.
function Demo:startPenTick(now_too)
  if self.pen_ticking then return end
  self.pen_ticking = true
  if now_too then
    self:penTick()
  else
    self:after(T.batch.pen_tick, function() self:penTick() end)
  end
end

--- Lays out the session's tree and refreshes what changed since the last
--- batch. The page is a snapshot: paintTo draws only what was flushed.
function Demo:flush()
  local t = now()
  local page = self:buildPage()
  local merged, final = self.batch:take(t, #page.items > 0)
  local region = batcher.region(self.page.boxes, page.boxes, merged, 3 * T.rough.max_offset * T.unit)
  self.page = page
  self.counts.batches = self.counts.batches + 1
  local old_pen = self.pen_rect
  self.pen_rect = (self.writing or self.reading) and self:penRect() or nil
  logger.info(string.format("hand-demo: batch %d at %.2fs  +%d ~%d -%d%s", self.counts.batches, t - self.t0,
    #merged.added, #merged.changed, #merged.removed, final and "  final" or ""))
  if final then
    self.counts.full = self.counts.full + 1
    UIManager:setDirty(self, "full")
    return
  end
  region = union(union(region, old_pen), self.pen_rect)
  if region then
    local g = geom(region)
    UIManager:setDirty(self, function() return "ui", g end)
  end
  local st = geom(self.status)
  UIManager:setDirty(self, function() return "ui", st end)
end

--- Steps the pen scribble on with a fast refresh of its small box only.
function Demo:penTick()
  if not (self.writing or self.reading) then
    self.pen_ticking = false
    return
  end
  self.pen_step = self.pen_step % T.batch.pen_steps + 1
  self.counts.pen = self.counts.pen + 1
  self.pen_rect = self.pen_rect or self:penRect()
  local g = geom(self.pen_rect)
  UIManager:setDirty(self, function() return "fast", g end)
  self:after(T.batch.pen_tick, function() self:penTick() end)
end

--- The close cross and the title line, for a finger or the pen.
function Demo:onChrome(p)
  -- The New document question takes every tap while it is up.
  if self.confirm then
    self:onConfirm(p)
    return true
  end
  if inside(p, self.close) then
    self.closed = true
    UIManager:close(self)
    return true
  end
  if self:docMode() then
    if inside(p, self.next_box) then return self:flip(1) end
    if inside(p, self.prev_box) then return self:flip(-1) end
  end
  if inside(p, self.header) then
    self.example, self.turn = self.example % #EXAMPLES + 1, 1
    self:start()
    return true
  end
  return false
end

--- Flips check box `name` of group `target`, or ticks it when `set`.
function Demo:toggle(target, name, set)
  local s = self.session
  local group = s:node(target)
  local old = group and group.value
  local v = openui.js.object()
  if openui.js.is_object(old) then
    for _, k in ipairs(old.keys) do openui.js.set(v, k, openui.js.get(old, k)) end
  end
  openui.js.set(v, name, set or not (openui.js.get(v, name) == true))
  self:input(s:write(target, v))
end

--- A tab name or carousel arrow: a page the host keeps, not OpenUI state.
function Demo:turnPage(key, page)
  self.selected[key] = page
  self.page = self:buildPage()
  local g = geom({ x = 0, y = self.top - 8, w = self.dimen.w, h = self.bottom - self.top + 16 })
  UIManager:setDirty(self, function() return "ui", g end)
end

--- OpenUI's FollowUpItem sends its text to the assistant. Session:press
--- sends a node's label, and a FollowUpItem has only text, so the demo
--- makes the event itself (and, like press, not while streaming).
function Demo:follow(text)
  if not self.writing then
    self:hostEvent({ type = "continue_conversation", humanFriendlyMessage = text,
      params = openui.js.object(), formState = openui.js.object() })
  end
end

function Demo:onTapDemo(_, ges)
  -- Palm rejection: the pen drops a finger tap while it is near, and holds
  -- the others back a moment in case the pen comes near (a palm often lands
  -- before the pen is detected).
  local p = { x = ges.pos.x, y = ges.pos.y }
  self.pen:fingerTap(function()
    if self.closed then return end
    if self:onChrome(p) then return end
    -- Later items lie on top: test them first.
    for i = #self.page.items, 1, -1 do
      local item = self.page.items[i]
      if item.tap and inside(p, item) then
        local s = self.session
        if item.tap == "press" then
          self:press(item.id)
        elseif item.tap == "choose" then
          self:input(s:write(item.target, item.value))
        elseif item.tap == "toggle" then
          self:toggle(item.target, item.name)
        elseif item.tap == "slide" then
          -- One step along the scale as the layout drew it; after the end, back to the start.
          local nxt = item.value + item.step
          if nxt > item.max then nxt = item.min end
          self:input(s:write(item.id, openui.js.array({ nxt })))
        elseif item.tap == "page" then
          self:turnPage(item.key, item.page)
        elseif item.tap == "follow" then
          self:follow(item.text)
        elseif item.tap == "write" then
          self.sample = self.sample % #SAMPLE_VALUES + 1
          self:input(s:write(item.id, SAMPLE_VALUES[self.sample]))
        end
        if item.tap == "choose" or item.tap == "toggle" or item.tap == "slide" or item.tap == "write" then
          self:pageChanged("form")
        end
        return
      end
    end
  end)
  return true
end

--- A finger swipe turns the document's pages (left: forward), not while
--- the pen is near (a resting hand).
function Demo:onSwipeDemo(_, ges)
  if not self:docMode() then return false end
  if self.pen:near() or self.confirm then return true end
  if ges.direction == "west" then
    self:flip(1)
  elseif ges.direction == "east" then
    self:flip(-1)
  end
  return true
end

--- The page buttons (RPgFwd/RPgBack on the Kobo, PageDown/PageUp in the emulator).
function Demo:onDocNext()
  if not self:docMode() then return false end
  if not self.confirm then self:flip(1) end
  return true
end

function Demo:onDocPrev()
  if not self:docMode() then return false end
  if not self.confirm then self:flip(-1) end
  return true
end

--- A pen action (adapters/eink/pen.lua). A pen tap that hits no item may
--- still hit the close cross or the title line.
function Demo:onPen(action, g)
  if self.closed then return end
  if self.confirm then
    -- Yes or No with the pen; any other ink fades (keepInk).
    if g and (g.kind == "tap" or g.kind == "hold") and g.x then self:onConfirm({ x = g.x, y = g.y }) end
    return
  end
  if self.remote then self:sendGesture(action, g) end
  if not action then
    if g and g.kind == "tap" then self:onChrome({ x = g.x, y = g.y }) end
    return
  end
  local s = self.session
  local k = action.kind
  if k == "press" then
    self:press(action.id)
  elseif k == "choose" then
    self:input(s:write(action.target, action.value))
  elseif k == "unchoose" then
    self:input(s:write(action.target, openui.js.null))
  elseif k == "toggle" then
    self:toggle(action.target, action.name, action.set)
  elseif k == "slide" then
    self:input(s:write(action.id, openui.js.array({ action.value })))
  elseif k == "page" then
    self:turnPage(action.key, action.page)
  elseif k == "follow" then
    self:follow(action.text)
  elseif k == "ink" then
    -- For now the field's value only says it was written by hand; the ink
    -- itself goes to the model as a PNG (pen:fieldPNG) in the next step.
    local node = s:node(action.id)
    if node and node.value ~= HANDWRITING then self:input(s:write(action.id, HANDWRITING)) end
  elseif k == "clear" then
    self:input(s:write(action.id, ""))
  elseif k == "remove" then
    -- Only a document page removes; elsewhere the strike fades as before.
    if self:docMode() then self:removeComponent(action.id) end
    return
  end
  -- New writing on the page (not a dot or a tap): asked about once the pen leaves.
  if k == "keep" and g and g.kind ~= "tap" and g.kind ~= "hold" then self:autoWrote() end
  -- keep, scrub, erase (hosts/koreader/pen.lua) and the form changes above.
  if k ~= "press" and k ~= "page" and k ~= "follow" then self:pageChanged(k) end
end

function Demo:onSetDimensions()
  self:layoutFrame()
  self:placePrompt()
  if self.prompt then self.prompt.shown = #self.prompt.words end
  self.page = self:buildPage()
  UIManager:setDirty("all", "full")
end

function Demo:onCloseWidget()
  self.closed = true
  self.confirm, self.holding = nil, nil
  if self:docMode() then
    self.report = nil
    self:stashPage()
    if self.opened then self.store:changed(self.opened) end
    self.store:flush()
  end
  self:stopRemote()
  self.pen:stop()
  UIManager:setDirty(nil, "full")
end

function Demo:statusText()
  if EXAMPLES[self.example].remote then return self:remoteText() end
  local c = self.counts
  if self.writing then
    return string.format("writing...  %d batches, %d pen steps", c.batches, c.pen)
  end
  local skipped = {}
  for name in pairs(self.page.skipped) do skipped[#skipped + 1] = name end
  local line = string.format("done  %d batches, %d pen steps, %d full refresh", c.batches, c.pen, c.full)
  if #skipped > 0 then line = line .. "  (skipped: " .. table.concat(skipped, ", ") .. ")" end
  if self.event then line = line .. "  " .. self.event end
  return line
end

function Demo:paintTo(bb, x, y)
  self.dimen.x, self.dimen.y = x, y
  local W, H = self.dimen.w, self.dimen.h
  bb:paintRect(x, y, W, H, Blitbuffer.COLOR_WHITE)

  local M = self.M
  local ex = EXAMPLES[self.example]
  paint.scale = self.frame_scale or 1 -- the header and the status line
  local title = "openui-lua: " .. ex.name
  if #ex.turns > 1 then title = title .. ", step " .. self.turn .. " of " .. #ex.turns end
  if self:docMode() then
    local d = self.doc
    title = ex.name .. ", page " .. math.max(d.current, 0) .. " of " .. #d.pages
    -- < and > (or + on the last page: a new blank page).
    local st, lh = T.style("mark"), self.close.h
    local cy, r = M + lh / 2, lh * 0.32
    local function chevron(cx, dir, seed)
      for _, pts in ipairs(hand.line(cx + dir * r, cy - r, cx - dir * r, cy, st, seed)) do
        paint.stroke(bb, x, y, pts, T.pen.medium)
      end
      for _, pts in ipairs(hand.line(cx - dir * r, cy, cx + dir * r, cy + r, st, seed + 1)) do
        paint.stroke(bb, x, y, pts, T.pen.medium)
      end
    end
    local pb, nb = self.prev_box, self.next_box
    if d.current > 1 then chevron(pb.x + pb.w / 2, 1, 31) end
    local nx = nb.x + nb.w / 2
    if d.current < #d.pages then
      chevron(nx, -1, 33)
    else
      for _, pts in ipairs(hand.line(nx - r, cy, nx + r, cy, st, 35)) do paint.stroke(bb, x, y, pts, T.pen.medium) end
      for _, pts in ipairs(hand.line(nx, cy - r, nx, cy + r, st, 36)) do paint.stroke(bb, x, y, pts, T.pen.medium) end
    end
  end
  local hint = "  (tap to switch)"
  -- On a document page the hint gives way to the page arrows when they would touch.
  if self:docMode() and M + paint.text_width(title .. hint, "label") > self.prev_box.x then hint = "" end
  paint.text(bb, x, y, { text = title .. hint, x = M, y = M, role = "label" })
  for _, pts in ipairs(hand.cross(self.close.x, self.close.y, self.close.w * 0.7, T.style("mark"), 11)) do
    paint.stroke(bb, x, y, pts, T.pen.medium)
  end
  local ry = self.header.h
  for _, pts in ipairs(hand.line(M, ry, W - M, ry, T.style("rule"), 12)) do
    paint.stroke(bb, x, y, pts, T.pen.fine)
  end
  paint.scale = 1

  local pr = self.prompt
  if pr then
    for i = 1, pr.shown do paint.text(bb, x, y, pr.words[i]) end
    if pr.shown == #pr.words then
      for _, pts in ipairs(hand.line(M, pr.rule_y, W - M, pr.rule_y, T.style("rule"), 14)) do
        paint.stroke(bb, x, y, pts, T.pen.fine)
      end
    end
  end

  paint.scale = EXAMPLES[self.example].scale
  paint.draw(bb, x, y, self.page.items, self.bottom)
  paint.draw(bb, x, y, self.marks)
  paint.scale = 1
  self.pen:paintTo(bb, x, y)

  if (self.writing or self.reading) and self.pen_rect and self.pen_step > 0 then
    local r = self.pen_rect
    for _, pts in ipairs(hand.scribble(r.x + 8, r.y + 8, r.w - 16, r.h - 16, self.pen_step, T.batch.pen_steps, 21)) do
      paint.stroke(bb, x, y, pts, T.pen.medium)
    end
  end

  local s = self.status
  for _, pts in ipairs(hand.line(M, s.y - T.space.xs, W - M, s.y - T.space.xs, T.style("rule"), 13)) do
    paint.stroke(bb, x, y, pts, T.pen.fine)
  end
  paint.scale = self.frame_scale or 1
  paint.text(bb, x, y, { text = self:statusText(), x = M, y = s.y, role = "data" })
  paint.scale = 1
  if self.confirm then self:paintConfirm(bb, x, y) end
end

return {
  new = function() return Demo:new{} end,
}
