-- Checks hosts/koreader/remote.lua, the bridge session, with a fake
-- koreader.stream (tests/fake_koreader.lua), no KOReader and no network:
-- pages and edits reach the app in the order of the protocol in
-- bridge/src/kobo.ts (a page or edit starts, its pieces, then whole
-- or cut; the edit collects its patch, up to doc.LIMITS.text; `have` is
-- the last page drawn whole; a reset token starts a new document);
-- nothing reaches a stopped session or a closed app; what goes out
-- (gestures, actions, page reports after REPORT_DELAY, asks and how they
-- are answered); the status line. Also hosts/koreader/settings.lua: where
-- the bridge address and the auto-answer setting come from.
--
-- Usage: luajit tests/remote.lua   or   lua tests/remote.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. TESTS .. "/../hosts/?.lua;" .. package.path

local K = require("fake_koreader").install()
local harness = require("harness")
local json = harness.openui.json
local doc = require("koreader.doc")
local remote = require("koreader.remote")
local settings = require("koreader.settings")

local S = L.suite("remote")
local ok = S.ok

--- A session with an app that records every call as a line.
local function make(o)
  o = o or {}
  K.reset()
  local calls = {}
  local function note(s) calls[#calls + 1] = s end
  local app = { closed = false, opened = o.opened, near = false, stashed = 0 }
  local A = {
    deliverPage = function(id, kind, piece, done)
      note(string.format("page %s %s %s %s", id, tostring(kind), piece and ("[" .. piece .. "]") or "-", tostring(done)))
    end,
    deliverEdit = function(e, piece, done)
      note(string.format("edit %s>%s %s %s", e.id, e.target, piece and ("[" .. piece .. "]") or "-", tostring(done)))
    end,
    reset = function(token) note("reset " .. token) end,
    status = function() note("status") end,
    reading = function() note("reading") end,
    png = function() return "PNG" end,
    opened = function() return app.opened end,
    stash = function() app.stashed = app.stashed + 1 end,
    info = function() return { number = 2, count = 5, state = nil } end,
    near = function() return app.near end,
    closed = function() return app.closed end,
  }
  local r = remote.new{ url = "http://h:1", have = "p0", reset = "tok0", app = A }
  return r, K.streams.listen.opts, calls, app
end

local function strip_status(calls)
  local out = {}
  for _, c in ipairs(calls) do if c ~= "status" then out[#out + 1] = c end end
  return table.concat(out, "\n")
end

-- The listen ------------------------------------------------------------------------------------
do
  local r, L, calls = make()
  ok("listen: the base url", L.base == "http://h:1")
  ok("listen: have and reset from the document", L.have == "p0" and L.reset == "tok0")
  L.on_status("connected")
  ok("status: connected", r.state == "connected" and calls[1] == "status")

  -- a page: start, pieces, whole
  L.on_page("a-1", "agent")
  L.on_chunk("root = ", "a-1")
  L.on_chunk("x", "other") -- a piece of another page is not this page's
  L.on_chunk("Card([])", "a-1")
  ok("page: streaming", r.page == "a-1")
  L.on_page_done("a-1")
  ok("page: whole, have", r.page == nil and r.have == "a-1")
  ok("page: delivery order", strip_status(calls) == table.concat({
    "page a-1 agent - false",
    "page a-1 nil [root = ] false",
    "page a-1 nil [Card([])] false",
    "page a-1 nil - true",
  }, "\n"), strip_status(calls))
end

do
  local r, L, calls = make()
  -- an edit of page a-1, in order with the pages
  L.on_page("a-e1", "answer", "a-1")
  ok("edit: collected", r.edit and r.edit.target == "a-1" and r.edit.kind == "answer")
  L.on_chunk("more = ", "a-e1")
  L.on_chunk("TextContent(\"x\")", "a-e1")
  ok("edit: the patch so far", r.edit.text == 'more = TextContent("x")')
  local e = r.edit
  L.on_page_done("a-e1")
  ok("edit: whole", r.edit == nil and e.text == 'more = TextContent("x")')
  ok("edit: delivery order", strip_status(calls) == table.concat({
    "edit a-e1>a-1 - false",
    "edit a-e1>a-1 [more = ] false",
    'edit a-e1>a-1 [TextContent("x")] false',
    "edit a-e1>a-1 - true",
  }, "\n"), strip_status(calls))
  ok("edit: have is the app's to set (the page it changed is not drawn anew)", r.have == nil)

  -- an edit that grows past the page limit
  L.on_page("a-e2", "answer", "a-1")
  L.on_chunk(string.rep("x", doc.LIMITS.text), "a-e2")
  L.on_chunk("y", "a-e2")
  ok("edit: too long is marked, the text stops growing", r.edit.too_long == true and #r.edit.text == doc.LIMITS.text)

  -- a cut edit, then a cut page
  local n = #calls
  L.on_page_cut("a-e2", "socket closed")
  ok("edit cut: dropped, it comes again whole", r.edit == nil and calls[n + 1] == "edit a-e2>a-1 - cut")
  L.on_page("a-2", "agent")
  L.on_page_cut("a-2", "socket closed")
  ok("page cut: dropped", r.page == nil and calls[#calls - 1] == "page a-2 nil - cut")

  -- a new page drops an edit still streaming
  L.on_page("a-e3", "agent", "a-1")
  L.on_page("a-3", "agent")
  ok("a page after an unfinished edit: the edit is gone", r.edit == nil and r.page == "a-3")

  L.on_reset("tok1")
  ok("reset: the app starts a new document", calls[#calls] == "reset tok1")
end

-- Nothing reaches a stopped session or a closed app ---------------------------------------------
do
  local r, L, calls, app = make()
  app.closed = true
  L.on_page("b-1", "agent")
  L.on_reset("t")
  ok("closed app: nothing delivered", #calls == 0)
  local r2, L2, calls2 = make()
  r2:stop()
  L2.on_page("b-1", "agent")
  L2.on_status("connected")
  ok("stopped: nothing delivered", #calls2 == 0)
  ok("stopped: the listen stopped", K.streams.stopped == 1)
  r2:send("/kobo/event", { a = 1 })
  ok("stopped: nothing sent", #K.streams.pushes == 0)
end

-- What goes out ---------------------------------------------------------------------------------
do
  local r, L = make()
  L.on_page("c-1", "agent")
  r:sendGesture({ kind = "press", id = 12 }, { kind = "tap" }, nil)
  local p = K.streams.pushes[1]
  local body = json.decode(p.body)
  ok("gesture: POST /kobo/event", p.url == "http://h:1/kobo/event" and p.tries == 1)
  ok("gesture: the streaming page when none is on show", harness.openui.js.get(body, "page") == "c-1")
  ok("gesture: what and on what", harness.openui.js.get(body, "action") == "press"
    and harness.openui.js.get(body, "target") == "12" and harness.openui.js.get(body, "gesture") == "tap")
  r:sendGesture(nil, nil, "shown")
  body = json.decode(K.streams.pushes[2].body)
  ok("gesture: nothing, on the page on show", harness.openui.js.get(body, "action") == "nothing"
    and harness.openui.js.get(body, "page") == "shown" and harness.openui.js.get(body, "gesture") == "?")

  r:sendAction({ type = "continue_conversation", humanFriendlyMessage = "Check", formName = "f" },
    { { id = 3, name = "order", png = "P" } }, "first")
  p = K.streams.pushes[3]
  body = json.decode(p.body)
  ok("action: POST /kobo/action, 3 tries", p.url == "http://h:1/kobo/action" and p.tries == 3)
  ok("action: the page it answers, the field ink and the page PNG",
    harness.openui.js.get(body, "page") == "first" and harness.openui.js.get(body, "pagePng") == "PNG"
    and #harness.openui.js.get(body, "ink") == 1)

  r:editRefused({ id = "e7", target = "p3" }, "blank", "no such field")
  p = K.streams.pushes[4]
  body = json.decode(p.body)
  local get = harness.openui.js.get
  ok("edit refused: POST /kobo/page, 3 tries", p.url == "http://h:1/kobo/page" and p.tries == 3)
  ok("edit refused: the page, its kind, the edit and why, no ink, nothing removed", get(body, "page") == "p3"
    and get(body, "kind") == "blank" and get(body, "change") == "edit" and get(body, "ink") == false
    and get(body, "edit") == "e7" and get(body, "editError") == "no such field" and #get(body, "removed") == 0)
end

-- Page reports --------------------------------------------------------------------------------------
do
  local page = { id = "d-1", kind = "claude", removed = { { path = "2", name = "t", type = "Callout" } },
    ink = { {} }, fields = {} }
  local r, _, _, app = make({ opened = page })
  r:reportSoon("keep")
  K.advance(remote.REPORT_DELAY - 1)
  r:reportSoon("erase")
  K.advance(remote.REPORT_DELAY - 0.5)
  ok("report: waits REPORT_DELAY after the last change", #K.streams.pushes == 0)
  K.advance(2)
  ok("report: sent once", #K.streams.pushes == 1)
  local p = K.streams.pushes[1]
  local body = json.decode(p.body)
  ok("report: POST /kobo/page", p.url == "http://h:1/kobo/page")
  ok("report: the changes, sorted", harness.openui.js.get(body, "change") == "erase,keep")
  ok("report: number and count", harness.openui.js.get(body, "number") == 2 and harness.openui.js.get(body, "count") == 5)
  ok("report: removed parts and ink", #harness.openui.js.get(body, "removed") == 1 and harness.openui.js.get(body, "ink") == true)
  ok("report: the page was stashed first", app.stashed == 1)

  -- the pen near: a report waits, at most REPORT_MAX_WAIT
  app.near = true
  r:reportSoon("keep")
  K.advance(remote.REPORT_DELAY + 5)
  ok("report: waits while the pen is near", #K.streams.pushes == 1)
  K.advance(remote.REPORT_MAX_WAIT)
  ok("report: but not longer than REPORT_MAX_WAIT", #K.streams.pushes == 2)

  -- taken by an ask, or now
  app.near = false
  r:reportSoon("form")
  local due = r:takeReport(page)
  ok("takeReport: the due report", due and due.kinds.form == true and r.report == nil)
  K.advance(remote.REPORT_DELAY + 1)
  ok("takeReport: nothing goes later", #K.streams.pushes == 2)
  r:reportNow(page, { blank = true })
  ok("reportNow: at once", #K.streams.pushes == 3)
  -- a report for a page no longer on show is dropped
  r:reportSoon("keep")
  app.opened = { id = "other" }
  K.advance(remote.REPORT_DELAY + 1)
  ok("report: not for a page no longer on show", #K.streams.pushes == 3)
end

-- Asks ------------------------------------------------------------------------------------------------
do
  local r, L, calls = make()
  local started, failed
  r:ask{ page = "e-1", action = false, auto = true, body = "{}",
    on_started = function(id, how) started = { id, how } end, on_error = function(m) failed = m end }
  ok("ask: on its way", r.asking ~= nil and r.asking.auto == true and r:busy())
  local a = K.streams.asks[1]
  ok("ask: POST /kobo/ask to the base", a.opts.base == "http://h:1" and a.opts.body == "{}")
  a.opts.on_started("e-1", "edit")
  ok("ask, edit: Claude writes an edit of the page", r.asking == nil and r.editing and r.editing.page == "e-1")
  ok("ask, edit: the app hears it", started and started[1] == "e-1" and started[2] == "edit")
  r:edited("e-1")
  ok("edited: no longer editing", r.editing == nil and not r:busy())

  r:ask{ page = "e-2", body = "{}", on_started = function(id, how) started = { id, how } end,
    on_error = function(m) failed = m end }
  K.streams.asks[2].opts.on_started(nil, "agent")
  ok("ask, agent: waiting for the agent", r.waiting and r.waiting.page == "e-2")
  local n = #calls
  K.advance(remote.AGENT_WAIT + 1)
  ok("ask, agent: stops waiting after AGENT_WAIT", r.waiting == nil and calls[n + 1] == "reading")

  r:ask{ page = "e-3", body = "{}", on_started = function() end, on_error = function(m) failed = m end }
  K.streams.asks[3].opts.on_error("HTTP 503")
  ok("ask, error: no longer asking, the app hears why", r.asking == nil and failed == "HTTP 503")

  r:ask{ page = "e-4", body = "{}", on_started = function() end, on_error = function() end }
  r:cancelAsk()
  ok("cancelAsk: the request is cancelled", r.asking == nil and K.streams.asks[4].cancelled)
  K.streams.asks[4].opts.on_started("x", "page")
  ok("a cancelled ask's answer is ignored", r.editing == nil)

  -- No Claude session is connected: the bridge queued the ask (user, 15 Dec).
  r:ask{ page = "e-5", body = "{}", on_started = function(id, how) started = { id, how } end,
    on_error = function(m) failed = m end }
  K.streams.asks[#K.streams.asks].opts.on_started(nil, "queued")
  L.on_status("connected")
  ok("ask, queued: waits for a Claude session", r.asking == nil and r.waiting and r.waiting.page == "e-5"
    and r.waiting.queued == true and started[2] == "queued")
  ok("ask, queued: the status line says so", r:statusText{ number = function() end } == remote.QUEUED_STATUS)
  ok("ask, queued: short enough for the status line", #remote.QUEUED_STATUS <= 70)
  L.on_page("e-q1", "agent", "e-5")
  ok("ask, queued: the session's answer ends the wait", r.waiting == nil)
  r:ask{ page = "e-6", body = "{}", on_started = function() end, on_error = function() end }
  K.streams.asks[#K.streams.asks].opts.on_started(nil, "queued")
  K.advance(remote.AGENT_WAIT + 1)
  ok("ask, queued: still waiting after AGENT_WAIT", r.waiting and r.waiting.queued)
  K.advance(remote.QUEUED_WAIT)
  ok("ask, queued: stops waiting after QUEUED_WAIT", r.waiting == nil)
end

-- A press while Claude still answers (user, 15 Dec): it waits and goes out once Claude is free ----
do
  local r, L = make()
  local failed
  local n0 = #K.streams.asks
  L.on_page("w-1", "answer") -- Claude writes a page
  ok("press waits: Claude is busy", r:busy())
  r:ask{ page = "w-0", action = true, wait = true, body = "{press}", on_started = function() end,
    on_error = function(m) failed = m end }
  ok("press waits: nothing is sent while the page streams", #K.streams.asks == n0)
  ok("press waits: kept as the ask (the spinner and \"thinking\" stay)", r.asking ~= nil and r.asking.action == true)
  ok("press waits: a second press is not taken", r:pressWaits() == true)
  K.advance(remote.BUSY_RETRY * 3)
  ok("press waits: still nothing while the page streams", #K.streams.asks == n0)
  L.on_page_done("w-1")
  K.advance(remote.BUSY_RETRY + 0.5)
  ok("press waits: sent once Claude is free", #K.streams.asks == n0 + 1 and K.streams.asks[n0 + 1].opts.body == "{press}")
  ok("press waits: once sent, a press no longer waits", r:pressWaits() == false and r.asking ~= nil)
  K.streams.asks[n0 + 1].opts.on_started("w-2", "page")
  ok("press waits: then it is an answer like any", r.asking == nil and failed == nil)

  -- Behind an ask still on its way: the press waits for it, then for its page.
  r:ask{ page = "w-3", action = false, auto = true, body = "{auto}", on_started = function() end,
    on_error = function() end }
  local n1 = #K.streams.asks
  r:ask{ page = "w-4", action = true, wait = true, body = "{press2}", on_started = function() end,
    on_error = function(m) failed = m end }
  ok("behind an ask: the press waits, the ask stays", r.asking and r.asking.page == "w-3" and r:pressWaits())
  r:cancelAsk() -- the user writes more: the waiting auto ask goes, the press stays
  ok("behind an ask: cancelAsk drops the auto ask, not the press", r.asking == nil and r:pressWaits() and r:busy())
  K.advance(remote.BUSY_RETRY + 0.5)
  ok("behind an ask: sent once nothing else is out", #K.streams.asks == n1 + 1
    and K.streams.asks[n1 + 1].opts.body == "{press2}" and r.asking and r.asking.page == "w-4")
  K.streams.asks[n1 + 1].opts.on_started("w-5", "page")

  -- Busy too long: it gives up after BUSY_WAIT s, with BUSY_MESSAGE.
  L.on_page("w-6", "answer")
  failed = nil
  r:ask{ page = "w-7", action = true, wait = true, body = "{late}", on_started = function() end,
    on_error = function(m) failed = m end }
  K.advance(remote.BUSY_WAIT + remote.BUSY_RETRY + 1)
  ok("press waits: gives up after BUSY_WAIT s", failed == remote.BUSY_MESSAGE and r.asking == nil
    and not r:pressWaits(), tostring(failed))
  L.on_page_done("w-6")
  -- A press that waits is dropped with the document (a new document).
  L.on_page("w-8", "answer")
  r:ask{ page = "w-9", action = true, wait = true, body = "{x}", on_started = function() end, on_error = function() end }
  r:dropPress()
  r:cancelAsk()
  ok("dropPress and cancelAsk: nothing waits", not r:pressWaits() and r.asking == nil)
  local n2 = #K.streams.asks
  L.on_page_done("w-8")
  K.advance(remote.BUSY_RETRY * 2)
  ok("a dropped press is never sent", #K.streams.asks == n2)
end

-- The status line ---------------------------------------------------------------------------------
do
  local r, L = make()
  local function st(o)
    o = o or {}
    o.number = o.number or function() return 3 end
    return r:statusText(o)
  end
  ok("status: connecting", st() == "remote: connecting to http://h:1")
  L.on_status("retrying", "refused", 4)
  ok("status: retrying", st() == "remote: bridge unreachable, retrying in 4 s (http://h:1)")
  L.on_status("connected")
  ok("status: empty document", st({ empty = true }) == "remote: connected, waiting for Claude")
  ok("status: a note", st({ note = "new document" }) == "remote: connected  new document")
  L.on_page("f-1", "agent")
  ok("status: a page streams", st() == "remote: Claude is writing")
  L.on_page_done("f-1")
  r.asking = {}
  ok("status: asking", st() == "remote: Claude is thinking…")
  r.asking = nil
  r.editing = { page = "f-2" }
  ok("status: Claude edits the page on show", st({ cur = "f-2" }) == "remote: Claude is thinking…")
  ok("status: Claude edits another page", st({ cur = "f-1" }) == "remote: Claude is writing on page 3…")
end

-- Settings: the bridge address and auto-answer -----------------------------------------------------
do
  local function store(t)
    t = t or {}
    return {
      readSetting = function(_, k) return t[k] end,
      saveSetting = function(_, k, v) t[k] = v end,
      delSetting = function(_, k) t[k] = nil end,
      t = t,
    }
  end
  local env = {}
  local files = {}
  local function make_s(st)
    return settings.new{ store = st, plugin_dir = "/plug", getenv = function(k) return env[k] end,
      read = function(p) return files[p] end }
  end
  local st = store()
  local s = make_s(st)
  ok("settings: the default bridge", s:bridgeUrl() == settings.DEFAULT_BRIDGE_URL)
  files["/plug/bridge-url.txt"] = " http://10.0.0.2:8787/ "
  ok("settings: bridge-url.txt from the install, trimmed, no trailing slash", s:bridgeUrl() == "http://10.0.0.2:8787")
  s:setBridgeUrl("http://10.0.0.3:9000")
  ok("settings: the saved address wins over the file", s:bridgeUrl() == "http://10.0.0.3:9000"
    and st.t[settings.KEYS.bridge_url] == "http://10.0.0.3:9000")
  env.OPENUI_BRIDGE_URL = "http://127.0.0.1:8797"
  ok("settings: OPENUI_BRIDGE_URL wins (development)", s:bridgeUrl() == "http://127.0.0.1:8797")
  env.OPENUI_BRIDGE_URL = nil
  s:setBridgeUrl("   ")
  ok("settings: an empty address clears the setting", st.t[settings.KEYS.bridge_url] == nil
    and s:bridgeUrl() == "http://10.0.0.2:8787")
  ok("settings: auto-answer is on by default", s:autoAsk() == true)
  s:setAutoAsk(false)
  ok("settings: auto-answer off is stored", s:autoAsk() == false and st.t[settings.KEYS.auto_ask] == false)
  s:setAutoAsk(true)
  ok("settings: auto-answer on removes the key", s:autoAsk() == true and st.t[settings.KEYS.auto_ask] == nil)
  env.OPENUI_AUTO_ASK = "0"
  ok("settings: OPENUI_AUTO_ASK=0 turns it off for a run", s:autoAsk() == false)
  env.OPENUI_AUTO_ASK = nil
  ok("settings: no document folder by default", s:docDir() == nil)
  env.OPENUI_DOC_DIR = "/tmp/doc"
  ok("settings: OPENUI_DOC_DIR", s:docDir() == "/tmp/doc")
  local bad = settings.new{ store = { readSetting = function() error("broken") end }, getenv = function() return nil end,
    read = function() return nil end }
  ok("settings: a broken store falls back to the defaults", bad:bridgeUrl() == settings.DEFAULT_BRIDGE_URL
    and bad:autoAsk() == true)
  files["/plug/bridge-url.txt"] = string.rep("x", settings.MAX_VALUE + 1)
  local s2 = make_s(store())
  ok("settings: an overlong address is ignored", s2:bridgeUrl() == settings.DEFAULT_BRIDGE_URL)
  ok("settings: pen tip long press selects, by default (D4)", s:penTipHold() == true)
  s:setPenTipHold(false)
  ok("settings: pen tip long press off is stored", s:penTipHold() == false and st.t[settings.KEYS.pen_tip_hold] == false)
  s:setPenTipHold(true)
  ok("settings: pen tip long press on removes the key", s:penTipHold() == true and st.t[settings.KEYS.pen_tip_hold] == nil)
  env.OPENUI_PEN_TIP_HOLD = "0"
  ok("settings: OPENUI_PEN_TIP_HOLD=0 turns it off for a run", s:penTipHold() == false)
  env.OPENUI_PEN_TIP_HOLD = nil
  -- Answer when I: underline (the default) or pause.
  ok("settings: answer when I underline, by default", s:answerWhen() == "underline")
  s:setAnswerWhen("pause")
  ok("settings: answer on a pause is stored", s:answerWhen() == "pause" and st.t[settings.KEYS.answer_when] == "pause")
  s:setAnswerWhen("underline")
  ok("settings: answer on an underline removes the key", s:answerWhen() == "underline"
    and st.t[settings.KEYS.answer_when] == nil)
  st.t[settings.KEYS.answer_when] = "sometimes"
  ok("settings: a bad stored answer mode is the default", s:answerWhen() == "underline")
  st.t[settings.KEYS.answer_when] = nil
  env.OPENUI_ANSWER_WHEN = "pause"
  ok("settings: OPENUI_ANSWER_WHEN for a run", s:answerWhen() == "pause")
  env.OPENUI_ANSWER_WHEN = nil
  -- The canvas when KOReader starts: on by default, once per launch, never in a book.
  ok("settings: the canvas opens at start, by default", s:canvasOnStart() == true and bad:canvasOnStart() == true)
  s:setCanvasOnStart(false)
  ok("settings: canvas on start off is stored", s:canvasOnStart() == false
    and st.t[settings.KEYS.canvas_on_start] == false)
  s:setCanvasOnStart(true)
  ok("settings: canvas on start on removes the key", s:canvasOnStart() == true
    and st.t[settings.KEYS.canvas_on_start] == nil)
  env.OPENUI_CANVAS_ON_START = "0"
  ok("settings: OPENUI_CANVAS_ON_START=0 turns it off for a run", s:canvasOnStart() == false)
  env.OPENUI_CANVAS_ON_START = nil
  local launch = {}
  ok("start: the first file browser of a launch opens the canvas", settings.open_on_start(launch, false, true) == true)
  ok("start: a later file browser (after a book, a re-init) does not",
    settings.open_on_start(launch, false, true) == false and settings.open_on_start(launch, false, true) == false)
  local booted = {}
  ok("start: KOReader opened a book directly: no canvas", settings.open_on_start(booted, true, true) == false)
  ok("start: nor in the file browser later in that launch", settings.open_on_start(booted, false, true) == false)
  local off = {}
  ok("start: the setting off: no canvas, and none later", settings.open_on_start(off, false, false) == false
    and settings.open_on_start(off, false, true) == false)
  ok("start: odd input opens nothing", settings.open_on_start(nil, false, true) == false
    and settings.open_on_start({}, false, "yes") == false)
  ok("settings: no seed card count by default", s:canvasCards() == nil)
  env.OPENUI_CANVAS_CARDS = "4"
  ok("settings: OPENUI_CANVAS_CARDS", s:canvasCards() == 4)
  env.OPENUI_CANVAS_CARDS = "lots"
  ok("settings: a bad OPENUI_CANVAS_CARDS is ignored", s:canvasCards() == nil)
  env.OPENUI_CANVAS_CARDS = nil
end

-- The user's new document: one flow for the paper's New document and the canvas's Clear --------
do
  K.reset()
  local r = make()
  r.report = { page = { id = "p1" }, kinds = { ink = true } }
  r.asking = { req = { cancel = function(a) a.cancelled = true end } }
  local req = r.asking.req
  local archived = 0
  local info, why = remote.new_document(r, { pages = 3,
    archive = function() archived = archived + 1; return { dir = "/d/archive/x", archives = 2 } end,
    doc = function() return { epoch = 1765 } end })
  ok("new document: archived once, its info returned", archived == 1 and info and info.dir == "/d/archive/x", why)
  ok("new document: the due report and the ask are dropped", r.report == nil and r.asking == nil and req.cancelled)
  local p = K.streams.pushes[#K.streams.pushes]
  local body = p and json.decode(p.body)
  local get = harness.openui.js.get
  ok("new document: the bridge is told", p and p.url == "http://h:1/kobo/new-document" and p.tries == remote.NEW_DOC_TRIES
    and get(body, "archived") == 3 and get(body, "archives") == 2 and get(body, "doc") == 1765 and get(body, "reset") == nil)
  K.reset()
  info, why = remote.new_document(r, { pages = 2, archive = function() return nil, "disk full" end,
    doc = function() return { epoch = 1 } end })
  ok("new document: a failed archive returns why, tells nothing", info == nil and why == "disk full" and #K.streams.pushes == 0)
  K.reset()
  info = remote.new_document(r, { pages = 0, token = "tok9", archive = function() error("not called") end,
    doc = function() return { epoch = 1 } end })
  body = json.decode(K.streams.pushes[1].body)
  ok("new document: an empty one is not archived; the bridge's token is acknowledged", info and next(info) == nil
    and get(body, "archived") == 0 and get(body, "doc") == nil and get(body, "reset") == "tok9")
  info = remote.new_document(nil, { pages = 0, doc = function() return {} end })
  ok("new document: no bridge", info ~= nil)
end

S.done()
