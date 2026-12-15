-- Checks the pure parts of hosts/koreader/doc.lua, the remote example's
-- document: pages that add up, component paths, the page and index files,
-- loading and saving through an in-memory file system, and files that are
-- missing, cut short or wrong. No KOReader.
--
-- Usage: luajit tests/doc.lua   or   lua tests/doc.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local TESTS = L.TESTS
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. TESTS .. "/../hosts/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local js, json = openui.js, openui.json
local doc = require("koreader.doc")
local LIM = doc.LIMITS

local CHAT = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
local CAFE = harness.read(harness.ROOT .. "/tests/fixtures/pages/cafe/1-try.oui")

local S = L.suite("doc")
local ok = S.ok

--- A file system in memory, with switches to make it fail.
local function memfs()
  local fs = { files = {}, dirs = {}, fail_write = false, fail_mkdir = false, fail_rename = false, writes = 0 }
  function fs.read(path, max)
    local data = fs.files[path]
    if data == nil then return nil end
    if max and #data > max then return nil, path .. " is too large" end
    return data
  end
  function fs.write(path, data)
    if fs.fail_write then return nil, "disk full" end
    fs.writes = fs.writes + 1
    fs.files[path] = data
    return true
  end
  function fs.remove(path) fs.files[path] = nil return true end
  function fs.rename(a, b)
    if fs.fail_rename or fs.files[a] == nil then return nil, a .. ": cannot rename" end
    fs.files[b], fs.files[a] = fs.files[a], nil
    return true
  end
  function fs.mkdir(dir)
    if fs.fail_mkdir then return nil, "read-only" end
    fs.dirs[dir] = true
    return true
  end
  --- The names right inside `dir`: files and folders.
  function fs.list(dir)
    local seen, out = {}, {}
    local function take(path)
      local rest = path:sub(1, #dir + 1) == dir .. "/" and path:sub(#dir + 2) or nil
      local name = rest and rest:match("^[^/]+")
      if name and not seen[name] then
        seen[name] = true
        out[#out + 1] = name
      end
    end
    for path in pairs(fs.files) do take(path) end
    for path in pairs(fs.dirs) do take(path) end
    table.sort(out)
    return out
  end
  return fs
end

local function stroke(x, y, n, w)
  local s = {}
  for i = 1, n do s[i] = { x = x + i * 1.4, y = y + (i % 3) * 0.6, t = i / 257, w = w, p = 0.5 } end
  return s
end

local function session(text, chunk)
  local s = openui.session{ library = CHAT }
  if chunk then
    for i = 1, #text, chunk do s:push(text:sub(i, i + chunk - 1)) end
    s:finish()
  else
    s:update(text, false)
  end
  return s
end

local function by_statement(s, name)
  for _, n in pairs(s.nodes) do
    if n.statement == name then return n end
  end
end

-- The document: pages add up ---------------------------------------------------
do
  local d = doc.new("123")
  ok("a new document is empty", #d.pages == 0 and d.current == 0 and d.have == "" and d.epoch == "123")
  local p1 = doc.add(d, { id = "ab-1", kind = "claude" })
  local p2 = doc.add(d, { kind = "blank" })
  local p3 = doc.add(d, { id = "ab-2", kind = "claude" })
  ok("pages are added at the end", #d.pages == 3 and d.pages[1] == p1 and d.pages[3] == p3)
  ok("a blank page gets a kobo id and is done", p2.id == "kobo-2" and p2.kind == "blank" and p2.done)
  ok("a Claude page waits for its text", p1.done == false and p1.text == "")
  ok("page files are numbered in the epoch", p1.file == "p123-0001.json" and p3.file == "p123-0003.json", p3.file)
  ok("find gives the index and the page", select(1, doc.find(d, "ab-2")) == 3 and select(2, doc.find(d, "ab-2")) == p3)
  ok("find of an unknown id is nil", doc.find(d, "nope") == nil)
  local latest, at = doc.latest_claude(d)
  ok("the latest Claude page", latest == p3 and at == 3)
  local odd = doc.add(d, { id = 7, kind = "poem" })
  ok("an odd spec still makes a page", odd.kind == "claude" and odd.id == "kobo-4")
  ok("a page id over the limit is not used", doc.add(d, { id = string.rep("x", LIM.id + 1) }).id:match("^kobo%-") ~= nil)

  local full = doc.new("9")
  for i = 1, LIM.pages do doc.add(full, { id = "p" .. i }) end
  full.current = 5
  local _, dropped = doc.add(full, { id = "last" })
  ok("past LIMITS.pages the oldest page goes", #full.pages == LIM.pages and dropped and dropped.id == "p1"
    and full.pages[1].id == "p2" and full.pages[#full.pages].id == "last")
  ok("the dropped page's file is removed at the next save", full.trash[1] == dropped.file)
  ok("the page on show stays the same page", full.current == 4)

  ok("no ink on a new page", not doc.has_ink(p1))
  p1.fields["1/2"] = { x = 0, y = 0, strokes = { stroke(0, 0, 3) } }
  ok("handwriting in a field is ink", doc.has_ink(p1))
  p2.ink = { stroke(0, 0, 3) }
  ok("free ink is ink", doc.has_ink(p2))
  ok("has_ink of nothing is false", not doc.has_ink(nil) and not doc.has_ink({ ink = "x", fields = 3 }))
end

-- Strokes ----------------------------------------------------------------------
do
  local strokes = { stroke(10.4, 20.6, 4, 3), stroke(-5, 7, 2), { { x = 1, y = 2 }, { x = "a", y = 1 }, "?" }, "bad" }
  local list, left = doc.encode_strokes(strokes, 10, 1000)
  ok("strokes encode as one string each", #list == 3 and type(list[1]) == "string", #list)
  ok("points are whole pixels with their width", list[1]:match("^12,21,3 13,22,3 ") ~= nil, list[1])
  ok("a point without a width writes 0", list[2]:match(",0$") ~= nil, list[2])
  ok("negative coordinates are kept", list[2]:match("^%-4,") ~= nil, list[2])
  ok("bad points are left out", list[3] == "1,2,0", list[3])
  ok("the budget counts points", left == 1000 - 7, left)
  local back = doc.decode_strokes(list, 10, 1000)
  ok("strokes come back", #back == 3 and #back[1] == 4 and back[1][1].x == 12 and back[1][1].y == 21
    and back[1][1].w == 3 and back[2][1].w == nil)
  local capped = doc.encode_strokes({ stroke(0, 0, 5), stroke(0, 0, 5), stroke(0, 0, 5) }, 2, 1000)
  ok("max_strokes caps the strokes", #capped == 2)
  capped = doc.encode_strokes({ stroke(0, 0, 5), stroke(0, 0, 5) }, 10, 7)
  ok("the budget caps the points", #capped == 2 and select(2, capped[2]:gsub(" ", "")) == 1, capped[2])
  local long = doc.encode_strokes({ stroke(0, 0, LIM.points + 50) }, 10, 1e9)
  ok("one stroke keeps at most LIMITS.points", select(2, long[1]:gsub(" ", "")) == LIM.points - 1)
  local junk = doc.decode_strokes({ "", "x,y,z", "1,2", "3,4,5 nonsense 6,7,8", 42, { "1,1,1" } }, 10, 100)
  ok("junk strings give no strokes, good points survive", #junk == 1 and #junk[1] == 2 and junk[1][2].x == 6)
  ok("decode of a non-list is empty", #doc.decode_strokes("1,2,3", 10, 100) == 0
    and #doc.decode_strokes(js.object(), 10, 100) == 0)
  local wide = doc.decode_strokes({ "1,2,500" }, 10, 100)
  ok("an absurd width falls back to the default", wide[1][1].w == nil)
end

-- Component paths ----------------------------------------------------------------
do
  local s = session(CAFE)
  local root = s:root()
  local order = by_statement(s, "order")
  local path = doc.path_of(order)
  ok("a node has a path", type(path) == "string" and path:match("^%d+[/%d]*$") ~= nil, path)
  ok("the path leads back to the node", doc.node_at(root, path) == order)
  ok("the root's path is empty", doc.path_of(root) == "" and doc.node_at(root, "") == root)
  ok("a bad path is nil", doc.node_at(root, "x") == nil and doc.node_at(root, "1/99") == nil
    and doc.node_at(root, "1//2") == nil and doc.node_at(nil, "1") == nil and doc.node_at(root, 3) == nil)
  ok("a path over the limit is nil", doc.node_at(root, string.rep("1/", LIM.path)) == nil)
  ok("a node outside a tree has no path", doc.path_of({ parent = { children = {} } }) == nil and doc.path_of(5) == nil)

  -- The same text streamed in small pieces gives the same paths.
  local streamed = session(CAFE, 7)
  local again = by_statement(streamed, "order")
  ok("paths are the same when the text was streamed", doc.path_of(again) == path)
  ok("the path finds the same component in the other session", doc.node_at(streamed:root(), path) == again)

  local form = by_statement(s, "try")
  local hidden = doc.hidden(root, { { path = doc.path_of(form) } })
  ok("removing a form hides it", hidden[form.id] == true)
  ok("and everything inside it", hidden[order.id] == true)
  local head = by_statement(s, "head")
  ok("and nothing else", hidden[head.id] == nil and hidden[root.id] == nil)
  hidden = doc.hidden(root, { { path = "" }, { path = "9/9" }, "?", { path = 4 } })
  ok("the root and bad entries hide nothing", next(hidden) == nil)
  ok("hidden of nothing is empty", next(doc.hidden(nil, {})) == nil and next(doc.hidden(root, "x")) == nil)
end

-- Page files ---------------------------------------------------------------------
do
  local s = session(CAFE)
  s:write(by_statement(s, "order").id, "(handwriting)")
  local d = doc.new("5")
  local page = doc.add(d, { id = "ab-1", kind = "claude" })
  page.text, page.done = CAFE, true
  page.ink = { stroke(100, 200, 30, 4), stroke(300, 400, 10) }
  page.fields["4/1/1"] = { x = 48, y = 930, strokes = { stroke(5, 6, 20, 3) } }
  page.removed = { { path = "2", name = "plan", type = "Steps" } }
  page.pressed = { "4/2/1" }
  page.state = s:state()
  local text = assert(doc.encode_page(page))
  ok("a page encodes as JSON", type(json.decode(text)) == "table")
  local back = assert(doc.decode_page(text))
  ok("the page's id, kind and text come back", back.id == "ab-1" and back.kind == "claude" and back.text == CAFE
    and back.done == true)
  ok("free ink comes back", #back.ink == 2 and #back.ink[1] == 30 and back.ink[1][1].w == 4)
  ok("field ink comes back by path", back.fields["4/1/1"] and back.fields["4/1/1"].x == 48
    and #back.fields["4/1/1"].strokes[1] == 20)
  ok("removed components come back", back.removed[1].path == "2" and back.removed[1].name == "plan"
    and back.removed[1].type == "Steps")
  ok("pressed buttons come back", back.pressed[1] == "4/2/1")
  ok("the form state comes back", js.is_object(back.state) and json.encode(back.state) == json.encode(s:state()))

  -- The state restores a new session.
  local s2 = openui.session{ library = CHAT, state = back.state }
  s2:update(back.text, false)
  ok("a session from the saved state has the field's value",
    by_statement(s2, "order").value == "(handwriting)", tostring(by_statement(s2, "order").value))

  -- Limits on writing.
  page.ink = {}
  for i = 1, LIM.strokes + 10 do page.ink[i] = stroke(i, i, 2) end
  back = doc.decode_page(assert(doc.encode_page(page)))
  ok("at most LIMITS.strokes free strokes are written", #back.ink == LIM.strokes)
  page.ink = {}
  for i = 1, 60 do page.ink[i] = stroke(i, i, 5000) end
  back = doc.decode_page(assert(doc.encode_page(page)))
  local points = 0
  for _, st in ipairs(back.ink) do points = points + #st end
  for _, f in pairs(back.fields) do for _, st in ipairs(f.strokes) do points = points + #st end end
  ok("at most LIMITS.page_points points are written", points <= LIM.page_points, points)
  page.ink = {}
  page.text = string.rep("x", LIM.text + 1)
  ok("a text over the limit is not written", doc.encode_page(page) == nil)
  page.text = CAFE

  -- The canvas: writing that was answered stays answered after a reopen (it then takes no new writing).
  back = doc.decode_page(assert(doc.encode_page(page)))
  ok("not answered: nothing written", back.answered == nil)
  page.answered = true
  back = doc.decode_page(assert(doc.encode_page(page)))
  ok("answered is kept in the page file", back.answered == true)
  page.answered = nil

  -- The page each Tabs or Carousel shows and the open item of each fold (user,
  -- 15 Dec), by layout key: kept in the page file, so a reopened page shows them.
  page.selected = { tabs = 2, acc = 0, ["sb.2"] = 1 }
  back = doc.decode_page(assert(doc.encode_page(page)))
  ok("the pages and folds shown come back", back.selected and back.selected.tabs == 2 and back.selected.acc == 0
    and back.selected["sb.2"] == 1)
  page.selected = { good = 1, half = 1.5, neg = -1, word = "two", [7] = 1, [string.rep("k", LIM.name + 1)] = 1 }
  back = doc.decode_page(assert(doc.encode_page(page)))
  local n = 0
  for _ in pairs(back.selected or {}) do n = n + 1 end
  ok("only whole numbers from 0 under short string keys are kept", n == 1 and back.selected.good == 1, n)
  page.selected = {}
  for i = 1, LIM.selected + 10 do page.selected["k" .. i] = 1 end
  back = doc.decode_page(assert(doc.encode_page(page)))
  n = 0
  for _ in pairs(back.selected or {}) do n = n + 1 end
  ok("at most LIMITS.selected are kept", n == LIM.selected, n)
  page.selected = {}
  back = doc.decode_page(assert(doc.encode_page(page)))
  ok("none shown: nothing written", back.selected == nil and not assert(doc.encode_page(page)):find("selected"))
  page.selected = nil

  -- Files that are cut short or wrong.
  ok("no file is no page", doc.decode_page(nil) == nil)
  ok("half a file is no page", doc.decode_page(text:sub(1, math.floor(#text / 2))) == nil)
  ok("an array is no page", doc.decode_page("[1,2]") == nil)
  ok("a file over the limit is no page", doc.decode_page(string.rep(" ", LIM.page_bytes + 1) .. "{}") == nil)
  local wrong = doc.decode_page(json.encode({ id = 5, kind = "poem", text = 7, done = "yes", ink = "1,2,3",
    fields = { { path = 3, x = 1, y = 1 }, { path = "1", x = "a" }, { path = "2", x = 1, y = 2, ink = { "1,2,3" } },
      { path = "2", x = 9, y = 9, ink = { "4,5,6" } } },
    removed = { { path = 9 }, "x", { path = "1", name = 5 } }, pressed = { 4, "1" }, state = { 1, 2 } }))
  ok("wrong parts are left out, good ones kept", wrong and wrong.id == nil and wrong.kind == nil and wrong.text == ""
    and wrong.done == false and #wrong.ink == 0 and wrong.fields["2"] and wrong.fields["2"].x == 1
    and #wrong.removed == 1 and wrong.removed[1].name == nil and #wrong.pressed == 1 and wrong.state == nil)
  local empty = doc.decode_page("{}")
  ok("an empty object is an empty page", empty and empty.text == "" and #empty.ink == 0)
end

-- The index -------------------------------------------------------------------------
do
  local d = doc.new("77")
  doc.add(d, { id = "ab-1", kind = "claude" })
  doc.add(d, { kind = "blank" })
  d.current, d.have = 2, "ab-1"
  local back = assert(doc.decode_index(assert(doc.encode_index(d))))
  ok("the index comes back", back.epoch == "77" and back.seq == 2 and back.current == 2 and back.have == "ab-1"
    and #back.pages == 2 and back.pages[2].kind == "blank" and back.pages[2].file == d.pages[2].file)
  ok("pages of a read index are not read yet", back.pages[1].loaded == false and back.dirty == false)

  local function index(t) return doc.decode_index(json.encode(t)) end
  ok("an index without an epoch is refused", index({ pages = {} }) == nil)
  ok("an index that is not JSON is refused", doc.decode_index("{\"epoch\":") == nil and doc.decode_index(nil) == nil)
  ok("an index over the limit is refused", doc.decode_index(string.rep(" ", LIM.index_bytes + 1)) == nil)
  local odd = index({ epoch = "1", seq = 1, current = 99, pages = {
    { id = "a", kind = "claude", file = "../../etc/passwd" },
    { id = "b", kind = "claude", file = "p1-0001.json" },
    { id = "b", kind = "claude", file = "p1-0002.json" },
    { id = "c", kind = "poem", file = "p1-0003.json" },
    { id = 4, kind = "blank", file = "p1-0004.json" },
    { id = "e", kind = "blank", file = "p1-0042.json" },
    "x",
  } })
  ok("bad and doubled entries are left out", odd and #odd.pages == 2 and odd.pages[1].id == "b"
    and odd.pages[2].id == "e", odd and #odd.pages)
  ok("a current page out of range shows the last", odd.current == 2)
  ok("seq moves past the highest file number", odd.seq == 42)
end

-- Loading and saving ----------------------------------------------------------------
do
  local fs = memfs()
  local dir = "/doc"
  local d, err = doc.load(dir, fs)
  ok("no files: a new document, no message", #d.pages == 0 and err == nil)
  local p1 = doc.add(d, { id = "ab-1", kind = "claude" })
  p1.text, p1.done = CAFE, true
  p1.ink = { stroke(10, 10, 12, 3) }
  p1.removed = { { path = "1", name = "head", type = "CardHeader" } }
  local p2 = doc.add(d, { kind = "blank" })
  p2.ink = { stroke(50, 60, 8) }
  d.current, d.have = 2, "ab-1"
  ok("saving works", doc.save(d, dir, fs) == true)
  ok("the index and both pages are files", fs.files["/doc/doc.json"] and fs.files["/doc/" .. p1.file]
    and fs.files["/doc/" .. p2.file])
  ok("saved pages are clean", not p1.dirty and not p2.dirty and not d.dirty)
  local writes = fs.writes
  doc.save(d, dir, fs)
  ok("nothing changed, nothing written", fs.writes == writes)

  local again = doc.load(dir, fs)
  ok("the document loads", #again.pages == 2 and again.current == 2 and again.have == "ab-1")
  local q1 = again.pages[1]
  ok("a page reads its file when asked", doc.load_page(again, q1, dir, fs) and q1.text == CAFE and #q1.ink == 1
    and q1.removed[1].name == "head" and q1.loaded)
  ok("a blank page keeps its ink", doc.load_page(again, again.pages[2], dir, fs) and #again.pages[2].ink == 1
    and again.pages[2].done)
  local p3 = doc.add(again, { id = "ab-2", kind = "claude" })
  ok("new pages after a reload get new files", p3.file ~= p1.file and p3.file ~= p2.file, p3.file)

  -- A page file that is missing, cut short, or another page's.
  local broken = doc.load(dir, fs)
  fs.files["/doc/" .. p1.file] = fs.files["/doc/" .. p1.file]:sub(1, 40)
  local okp, perr = doc.load_page(broken, broken.pages[1], dir, fs)
  ok("a page file cut short leaves an empty page", okp == false and perr ~= nil and broken.pages[1].text == ""
    and broken.pages[1].loaded)
  fs.files["/doc/" .. p2.file] = nil
  okp = doc.load_page(broken, broken.pages[2], dir, fs)
  ok("a missing page file leaves an empty page", okp == false and #broken.pages[2].ink == 0)
  fs.files["/doc/" .. p1.file] = fs.files["/doc/" .. p3.file] or json.encode({ id = "other" })
  local other = doc.load(dir, fs)
  okp, perr = doc.load_page(other, other.pages[1], dir, fs)
  ok("another page's file is not taken", okp == false and other.pages[1].text == "", perr)

  -- A broken index starts a new document and keeps the old one aside.
  fs.files["/doc/doc.json"] = '{"v":1,"epoch":"5","pages":[{"id":'
  local fresh, ferr = doc.load(dir, fs)
  ok("a broken index starts a new document", #fresh.pages == 0 and ferr ~= nil)
  ok("the broken index is kept as doc.json.bad", fs.files["/doc/doc.json.bad"] ~= nil and fs.files["/doc/doc.json"] == nil)

  -- Writes that fail are reported, never raised, and tried again later.
  local d2 = doc.new("8")
  local pg = doc.add(d2, { kind = "blank" })
  fs.fail_write = true
  local saved, serr = doc.save(d2, dir, fs)
  ok("a failed write is reported", saved == false and serr == "disk full")
  ok("and the page stays dirty", pg.dirty and d2.dirty)
  fs.fail_write = false
  ok("the next save writes it", doc.save(d2, dir, fs) == true and not pg.dirty)

  -- Dropped pages lose their files.
  local d3 = doc.new("3")
  for i = 1, LIM.pages do doc.add(d3, { id = "q" .. i }) end
  doc.save(d3, dir, fs)
  local first_file = d3.pages[1].file
  doc.add(d3, { id = "one more" })
  doc.save(d3, dir, fs)
  ok("a dropped page's file is removed", fs.files["/doc/" .. first_file] == nil and #d3.trash == 0)
end

-- The store: saves after the last change, waits while the pen is busy ------------
do
  local fs = memfs()
  local timers, now, busy = {}, 0, false
  local logs = {}
  local before = 0
  local store = doc.store{
    dir = "/s", fs = fs,
    schedule = function(s, fn) timers[#timers + 1] = { at = now + s, fn = fn } end,
    unschedule = function(fn)
      for i = #timers, 1, -1 do
        if timers[i].fn == fn then table.remove(timers, i) end
      end
    end,
    clock = function() return now end,
    busy = function() return busy end,
    before = function() before = before + 1 end,
    log = function(m) logs[#logs + 1] = m end,
  }
  local function run(to)
    now = to
    local due = {}
    for i = #timers, 1, -1 do
      if timers[i].at <= now then
        due[#due + 1] = timers[i].fn
        table.remove(timers, i)
      end
    end
    for _, fn in ipairs(due) do fn() end
  end
  ok("the store opens an empty document", #store.doc.pages == 0 and #logs == 0)
  local page = doc.add(store.doc, { kind = "blank" })
  store:changed(page)
  store:changed(page)
  ok("changes wait for one save", #timers == 1 and fs.writes == 0)
  run(doc.SAVE_DELAY)
  ok("the save runs after the delay", fs.writes == 2 and before == 1, fs.writes)
  store:changed(page)
  busy = true
  run(doc.SAVE_DELAY * 2)
  ok("a busy pen holds the save back", fs.writes == 2 and #timers == 1)
  run(doc.SAVE_MAX_WAIT + doc.SAVE_DELAY * 3)
  ok("but not for longer than SAVE_MAX_WAIT", fs.writes == 4, fs.writes)
  busy = false
  fs.fail_write = true
  store:changed(page)
  store:flush()
  ok("a failed save is logged", #logs == 1 and logs[1]:match("disk full") ~= nil, logs[1])
  fs.fail_write = false
  local reopened = doc.store{ dir = "/s", fs = fs, schedule = function() end, unschedule = function() end }
  ok("a new store reads the saved document", #reopened.doc.pages == 1 and reopened.doc.pages[1].kind == "blank")
  ok("store:page reads a page's file", reopened:page(reopened.doc.pages[1]).loaded == true)
end

-- Answer pages and the reset token ---------------------------------------------------
do
  local d = doc.new("41")
  local a = doc.add(d, { id = "ab-1", kind = "claude", answer = true })
  local m = doc.add(d, { id = "ab-2", kind = "claude" })
  local b = doc.add(d, { kind = "blank", answer = true })
  ok("an answer page is marked", a.answer == true and m.answer == nil)
  ok("a blank page is never an answer", b.answer == nil)
  d.reset = "boot-n2"
  local back = assert(doc.decode_index(assert(doc.encode_index(d))))
  ok("the answer mark and the reset token come back from the index", back.pages[1].answer == true
    and back.pages[2].answer == nil and back.pages[3].answer == nil and back.reset == "boot-n2")
  local odd = doc.decode_index(json.encode({ epoch = "1", reset = string.rep("x", LIM.id + 1), pages = {
    { id = "a", kind = "claude", file = "p1-0001.json", answer = "yes" },
    { id = "b", kind = "blank", file = "p1-0002.json", answer = true } } }))
  ok("a bad reset token or answer mark is left out", odd.reset == "" and odd.pages[1].answer == nil
    and odd.pages[2].answer == nil)
  ok("an old index without them still loads", doc.decode_index('{"v":1,"epoch":"3","pages":[]}').reset == "")
end

-- Archiving: a new document, the old one's files moved, never deleted ---------------
do
  local T0 = 1797084245 -- 2026-12-12 14:04:05 UTC
  ok("an archive is named by the UTC time", doc.archive_name(T0) == "20261212T140405Z", doc.archive_name(T0))

  local fs = memfs()
  local dir = "/doc"
  local d = doc.new("100")
  local p1 = doc.add(d, { id = "ab-1", kind = "claude", answer = true })
  p1.text, p1.done = CAFE, true
  local p2 = doc.add(d, { kind = "blank" })
  p2.ink = { stroke(5, 5, 4) }
  d.current, d.have, d.reset = 2, "ab-1", "boot-n1"
  assert(doc.save(d, dir, fs))
  fs.files["/doc/p99-0007.json"] = "{}" -- a page file the index lost
  fs.files["/doc/notes.txt"] = "mine" -- not the document's
  local fresh, info = doc.archive(d, dir, fs, T0)
  ok("archiving gives a new, empty document", fresh and #fresh.pages == 0 and fresh.current == 0
    and fresh ~= d, info)
  ok("which keeps have and reset", fresh.have == "ab-1" and fresh.reset == "boot-n1")
  ok("and a new epoch", fresh.epoch == tostring(T0))
  local into = "/doc/archive/20261212T140405Z/"
  ok("the index and the pages moved to archive/<time>/", fs.files[into .. "doc.json"] ~= nil
    and fs.files[into .. p1.file] ~= nil and fs.files[into .. p2.file] ~= nil)
  ok("a lost page file moved too", fs.files[into .. "p99-0007.json"] == "{}")
  ok("nothing of the document is left", fs.files["/doc/doc.json"] == nil and fs.files["/doc/" .. p1.file] == nil
    and fs.files["/doc/" .. p2.file] == nil)
  ok("other files stay", fs.files["/doc/notes.txt"] == "mine")
  ok("the info counts pages, files and archives", info.pages == 2 and info.moved == 4 and info.archives == 1
    and info.name == "20261212T140405Z" and info.dir == "/doc/archive/20261212T140405Z")
  local archived = doc.load(into:sub(1, -2), fs)
  ok("the archived document still loads from its folder", #archived.pages == 2 and archived.pages[1].answer == true
    and doc.load_page(archived, archived.pages[1], into:sub(1, -2), fs) and archived.pages[1].text == CAFE)

  -- A second archive in the same second gets its own folder; the first stays.
  doc.add(fresh, { kind = "blank" }).ink = { stroke(1, 1, 3) }
  assert(doc.save(fresh, dir, fs))
  local third, info2 = doc.archive(fresh, dir, fs, T0)
  ok("a second archive in the same second is -2", third and info2.name == "20261212T140405Z-2" and info2.archives == 2,
    info2 and info2.name)
  ok("the first archive is untouched", fs.files[into .. "doc.json"] ~= nil and fs.files[into .. p1.file] ~= nil)

  -- An empty document that was never saved archives to an empty folder.
  local fs2 = memfs()
  local empty, info3 = doc.archive(doc.new("5"), "/e", fs2, T0)
  ok("an empty document archives without files", empty and info3.moved == 0 and info3.pages == 0)

  -- Failures leave everything in place.
  local fs3 = memfs()
  local d3 = doc.new("6")
  doc.add(d3, { kind = "blank" })
  assert(doc.save(d3, "/f", fs3))
  fs3.fail_mkdir = true
  local none, err = doc.archive(d3, "/f", fs3, T0)
  ok("no archive folder: nil, a message, files in place", none == nil and type(err) == "string"
    and fs3.files["/f/doc.json"] ~= nil, err)
  fs3.fail_mkdir, fs3.fail_rename = false, true
  none, err = doc.archive(d3, "/f", fs3, T0)
  ok("no file moved: nil and a message", none == nil and err:match("could not move") ~= nil, err)
  local nolist = memfs()
  nolist.list = nil
  ok("a file access that cannot list does not archive", doc.archive(d3, "/f", nolist, T0) == nil)
end

-- The store archives: saves first, then starts the new document on disk -------------
do
  local fs = memfs()
  local logs = {}
  local store = doc.store{ dir = "/s", fs = fs, schedule = function() end, unschedule = function() end,
    clock = function() return 1797084245 end, log = function(m) logs[#logs + 1] = m end }
  local page = doc.add(store.doc, { kind = "blank" })
  page.ink = { stroke(3, 3, 5) }
  store:changed(page) -- not saved yet: archive saves it first
  local old = store.doc
  local info = store:archive()
  ok("store:archive archives the saved document", info and info.pages == 1
    and fs.files["/s/archive/20261212T140405Z/" .. page.file] ~= nil, info)
  ok("store.doc is the new document, saved at once", store.doc ~= old and #store.doc.pages == 0
    and fs.files["/s/doc.json"] ~= nil and not store.doc.dirty)
  local reopened = doc.store{ dir = "/s", fs = fs, schedule = function() end, unschedule = function() end }
  ok("a new store opens the empty document", #reopened.doc.pages == 0)
  fs.fail_mkdir = true
  local none, err = store:archive()
  ok("a failed archive keeps the document", none == nil and err ~= nil and #store.doc.pages == 0)
end

-- Edits: the page changes in place, what the user did follows its parts ---------
do
  local layout = require("eink.layout")
  local OLD = table.concat({
    'root = Card([head, intro, form, note])',
    'head = CardHeader("Lunch", "Pick one")',
    'intro = TextContent("Soup or fish?")',
    'form = Form("lunch", btns, [FormControl("Notes", notes)])',
    'notes = TextArea("notes", "Write here", 2)',
    'btns = Buttons([Button("Send", Action([@ToAssistant("Go")]), "primary")])',
    'note = Callout("info", "Tip", "Be quick")',
  }, "\n")
  local s = session(OLD)
  local p = { id = "e-1", kind = "claude", text = OLD, ink = { stroke(10, 900, 4) }, fields = {}, removed = {},
    pressed = {}, below = {} }
  local intro, notes, note = by_statement(s, "intro"), by_statement(s, "notes"), by_statement(s, "note")
  local send
  for _, n in pairs(s.nodes) do if n.type == "Button" then send = n end end
  p.removed = { { path = doc.path_of(intro), name = "intro", type = "TextContent" },
    { path = doc.path_of(note), name = "note", type = "Callout" } }
  p.fields[doc.path_of(notes)] = { x = 40, y = 500, strokes = { stroke(50, 510, 5) } }
  p.pressed = { doc.path_of(send) }
  ok("edit: paths before", p.removed[1].path == "2" and p.removed[2].path == "4")
  local s_ink = #p.ink

  -- A new part before the others, the tip changed: paths move, the tip shows again.
  local patch = 'root = Card([head, reply, intro, form, note])\nreply = TextContent("Fish today")\nnote = Callout("info", "Tip", "Be quicker")'
  local merged = openui.merge(p.text, patch)
  local ch, info = doc.apply_edit(p, merged, s, { below = 950 })
  ok("edit: the page's text is the merged text", p.text == merged and merged:find("Fish today", 1, true) ~= nil)
  ok("edit: the struck intro moved with its node", #p.removed == 1 and p.removed[1].path == "3"
    and p.removed[1].name == "intro", p.removed[1] and p.removed[1].path)
  ok("edit: a struck part the edit changed shows again", info.unremoved == 1)
  local f3 = doc.node_at(s:root(), "4")
  local np = doc.path_of(notes)
  local count = 0
  for _ in pairs(p.fields) do count = count + 1 end
  ok("edit: field ink follows its field to its new path", np:sub(1, 2) == "4/" and p.fields[np] ~= nil and count == 1, np)
  ok("edit: the node at the new path is the same field", by_statement(s, "notes") == notes and f3 ~= nil)
  ok("edit: the pressed mark follows the button", p.pressed[1] == doc.path_of(send))
  ok("edit: the new part starts below the user's ink", #p.below == 1 and p.below[1].path == "2" and p.below[1].y == 950,
    p.below[1] and p.below[1].path)
  ok("edit: free ink stays as it was", #p.ink == s_ink)
  ok("edit: the changeset says what changed", #ch.added >= 1 and ch.stable == true)
  local reply = by_statement(s, "reply")
  ok("below_ids maps the entry to the node", doc.below_ids(s:root(), p.below)[reply.id] == 950)

  -- The layout puts the new part under y and moves what follows.
  local env = { x = 0, y = 0, width = 1000,
    text_width = function(t, role) return #t * 10 end, line_height = function() return 30 end }
  local plain = layout.build(s:root(), env)
  env.below = doc.below_ids(s:root(), p.below)
  local moved = layout.build(s:root(), env)
  ok("layout: the new part starts at its y", moved.boxes[reply.id].y >= 950, moved.boxes[reply.id].y)
  ok("layout: before it, nothing moves", moved.boxes[by_statement(s, "head").id].y == plain.boxes[by_statement(s, "head").id].y)
  ok("layout: after it, parts move down", moved.boxes[notes.id].y > plain.boxes[notes.id].y)
  ok("layout: without below the page is as before", layout.build(s:root(), { x = 0, y = 0, width = 1000,
    text_width = env.text_width, line_height = env.line_height }).boxes[reply.id].y == plain.boxes[reply.id].y)

  -- The field is deleted: its handwriting stays as free ink; the button goes with its mark.
  local merged2 = openui.merge(p.text, 'form = null\nroot = Card([head, reply, intro, note])')
  local _, info2 = doc.apply_edit(p, merged2, s)
  ok("edit: a deleted field leaves its ink as free ink", info2.freed == 1 and #p.ink == s_ink + 1 and next(p.fields) == nil)
  ok("edit: the pressed mark of a deleted button goes", #p.pressed == 0 and info2.dropped == 1)
  ok("edit: unchanged parts keep their removal", #p.removed == 1 and p.removed[1].path == "3")
  ok("edit: below follows its part", #p.below == 1 and p.below[1].path == "2")
  ok("edit: no below without opts.below", #info2.added == 0)

  -- A whole new type for a struck part drops the strike.
  local merged3 = openui.merge(p.text, 'intro = Callout("info", "Now", "a callout")')
  doc.apply_edit(p, merged3, s)
  ok("edit: a struck part that changes type is no longer removed", #p.removed == 0)

  -- A blank page: the whole program is new and starts below the question.
  local blank = { id = "kobo-3", kind = "blank", text = "", ink = { stroke(30, 400, 6) }, fields = {}, removed = {},
    pressed = {}, below = {} }
  local sb = session("")
  local low = doc.ink_bottom(blank)
  ok("ink_bottom is the lowest free ink", low and low >= 400 and low < 402, low)
  ok("ink_bottom of a page without ink is nil", doc.ink_bottom({ ink = {} }) == nil)
  local m = openui.merge("", '```openui-edit\nroot = Card([a])\na = TextContent("Answer")\n```')
  ok("a fenced openui-edit patch merges only its fence", m == 'root = Card([a])\na = TextContent("Answer")', m)
  local _, ib = doc.apply_edit(blank, m, sb, { below = low + 20 })
  ok("edit on a blank page: the root is the new part", #ib.added == 1 and ib.added[1] == "" and blank.below[1].path == "")
  local lb = layout.build(sb:root(), { x = 0, y = 100, width = 800, text_width = env.text_width,
    line_height = env.line_height, below = doc.below_ids(sb:root(), blank.below) })
  ok("layout: the answer starts under the question", lb.boxes[sb:root().id].y >= low + 20, tostring(lb.boxes[sb:root().id].y) .. " vs " .. tostring(low + 20))

  -- The page file keeps `below`.
  local again = doc.decode_page(assert(doc.encode_page(p)))
  ok("the page file keeps below", again and #again.below == 1 and again.below[1].path == "2" and again.below[1].y == 950)
  local bad = doc.decode_page('{"v":1,"id":"x","below":[{"path":3,"y":"a"},{"path":"1","y":5}]}')
  ok("bad below entries are left out", bad and #bad.below == 1 and bad.below[1].path == "1")
end

-- A continuation page goes right after the page it continues, and the index keeps `cont`.
do
  local d = doc.new("7")
  doc.add(d, { id = "a-1", kind = "claude", answer = true })
  doc.add(d, { id = "a-2", kind = "claude" })
  d.current = 2
  local c = doc.add(d, { id = "a-1c", kind = "claude", answer = true, cont = "a-1", after = 1 })
  ok("add after: the page goes right after it", d.pages[2] == c and d.pages[3].id == "a-2" and #d.pages == 3)
  ok("add after: the page on show stays the same page", d.pages[d.current].id == "a-2", d.current)
  ok("add after: the continuation remembers its first page", c.cont == "a-1" and c.answer == true)
  local back = doc.decode_index(assert(doc.encode_index(d)))
  ok("the index keeps cont", back and back.pages[2].cont == "a-1" and back.pages[1].cont == nil)
  local e = doc.add(d, { id = "a-3", after = 99 })
  ok("add after: an index past the end adds at the end", d.pages[#d.pages] == e)
end

do -- what the paper app and the canvas share: claude_page, removed_list, memory_fs, read_file
  local blank = { kind = "blank" }
  ok("claude_page: a blank page an answer wrote on is Claude's answer page",
    doc.claude_page(blank, "answer") == true and blank.kind == "claude" and blank.answer == true)
  local edited = { kind = "blank" }
  ok("claude_page: an agent's edit makes it Claude's page, no answer",
    doc.claude_page(edited, "edit") == true and edited.kind == "claude" and edited.answer == nil)
  local claude = { kind = "claude", answer = true }
  ok("claude_page: any other page stays as it is", doc.claude_page(claude, "edit") == false
    and claude.kind == "claude" and claude.answer == true)
  local list = doc.removed_list({ removed = { { path = "1/2", name = "b", type = "Button", note = "x" } } })
  ok("removed_list: path, name and type of each part, as a JSON array", js.is_array(list) and #list == 1
    and list[1].path == "1/2" and list[1].name == "b" and list[1].type == "Button" and list[1].note == nil)
  ok("removed_list: none is an empty JSON array", js.is_array(doc.removed_list({ removed = {} }))
    and json.encode(doc.removed_list({ removed = {} })) == "[]")
  local fs = doc.memory_fs()
  fs.write("/a", "x")
  fs.rename("/a", "/b")
  ok("memory_fs: keeps what is written, renames, lists nothing", fs.read("/a") == nil and fs.read("/b") == "x"
    and fs.mkdir("/d") == true and #fs.list("/") == 0)
  fs.remove("/b")
  ok("memory_fs: removes", fs.read("/b") == nil)
  ok("read_file: a missing file is nil, no message", select("#", doc.read_file(L.ROOT .. "/nowhere/x")) == 1
    and doc.read_file(L.ROOT .. "/nowhere/x") == nil)
  local text = doc.read_file(L.ROOT .. "/tests/layout_golden.txt")
  ok("read_file: the whole file", type(text) == "string" and text:find("901158147", 1, true) ~= nil)
  local none, why = doc.read_file(L.ROOT .. "/tests/layout_golden.txt", 10)
  ok("read_file: larger than max is refused with why", none == nil and type(why) == "string" and why:find("too large", 1, true))
end

S.done()
