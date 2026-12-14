-- Checks the canvas on disk: the canvas keys of hosts/koreader/doc.lua's index
-- (canvas.json: layout, camera, card boxes; plan §1.4) and
-- hosts/koreader/canvas/store.lua (open, save, reopen; cards added in
-- columns; the paper's pages copied with their ink moved to card
-- coordinates; the fixture pages), with an in-memory file system.
--
-- Usage: luajit tests/canvas_store.lua   or   lua tests/canvas_store.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/canvas_lib.lua")
package.path = L.ROOT .. "/hosts/?.lua;" .. package.path

local doc = require("koreader.doc")
local store = require("koreader.canvas.store")
local S = require("eink.canvas.scene")
local G = require("eink.canvas.geom")
local json = require("openui.json")

local T = L.suite("canvas_store")
local ok = T.ok

local function memfs()
  local files = {}
  local fs = { files = files }
  function fs.read(path, max)
    local d = files[path]
    if d and max and #d > max then return nil, path .. " is too large" end
    return d
  end
  function fs.write(path, data) files[path] = data; return true end
  function fs.remove(path) files[path] = nil; return true end
  function fs.rename(a, b) files[b], files[a] = files[a], nil; return true end
  function fs.mkdir() return true end
  function fs.list(dir)
    local out, seen = {}, {}
    for path in pairs(files) do
      local rest = path:sub(#dir + 2)
      if path:sub(1, #dir + 1) == dir .. "/" and rest ~= "" then
        local name = rest:match("^[^/]+")
        if not seen[name] then seen[name] = true; out[#out + 1] = name end
      end
    end
    table.sort(out)
    return out
  end
  return fs
end

local timers = {}
local function sched(s, fn) timers[#timers + 1] = fn end
local function unsched() end

do -- the doc index with canvas keys
  local d = doc.new("100", "canvas")
  ok("a new canvas", d.layout == "canvas" and type(d.boxes) == "table")
  local p = doc.add(d, { id = "a", kind = "claude" })
  doc.add(d, { id = "b", kind = "blank" })
  d.boxes.a = { x = -120.5, y = 40, w = 560, h = 812, rot = 3, from = "b", size = { w = 600, min_w = 320, max_w = 800 } }
  d.boxes.b = { x = 0 / 0, y = "x", w = 1 / 0, h = 10 }
  d.cam = { x = 10, y = -20, scale = 1 }
  local text = assert(doc.encode_index(d))
  local v = json.decode(text)
  ok("canvas.json says layout canvas", text:find('"layout":"canvas"', 1, true) ~= nil)
  local back = assert(doc.decode_index(text))
  ok("layout back", back.layout == "canvas")
  ok("camera back", back.cam and back.cam.x == 10 and back.cam.y == -20 and back.cam.scale == 1)
  local a = back.boxes.a
  ok("box back", a and a.x == -120.5 and a.y == 40 and a.w == 560 and a.h == 812 and a.rot == 3 and a.from == "b")
  ok("size back", a and a.size and a.size.w == 600 and a.size.max_w == 800)
  local b = back.boxes.b
  ok("bad numbers are not written", b and b.x == nil and b.y == nil and b.w == nil and b.h == 10)
  ok("pages back in order", #back.pages == 2 and back.pages[1].id == "a" and back.pages[2].kind == "blank")
  ok("the page file name kept", back.pages[1].file == p.file)
  -- The paper document stays as it was: no canvas keys written, none read.
  local paper = doc.new("200")
  doc.add(paper, { id = "x", kind = "claude" })
  local ptext = assert(doc.encode_index(paper))
  ok("paper: no layout, cam or box keys", not ptext:find("layout", 1, true) and not ptext:find('"cam"', 1, true)
    and not ptext:find('"x":', 1, true))
  local pback = assert(doc.decode_index(ptext))
  ok("paper: read back without canvas fields", pback.layout == nil and pback.boxes == nil)
  -- A canvas holds up to LIMITS.cards and refuses more (the paper drops the oldest).
  local full = doc.new("300", "canvas")
  for i = 1, doc.LIMITS.cards do doc.add(full, { id = "c" .. i, kind = "blank" }) end
  local extra, why = doc.add(full, { id = "more", kind = "blank" })
  ok("a full canvas refuses a card", extra == nil and why ~= nil and #full.pages == doc.LIMITS.cards)
  ok("and keeps the first one", full.pages[1].id == "c1")
  local big = assert(doc.encode_index(full))
  ok("2000 cards fit the canvas index limit", #big <= doc.LIMITS.canvas_index_bytes)
  ok("2000 cards read back", #assert(doc.decode_index(big)).pages == doc.LIMITS.cards)
  -- Untrusted boxes: junk is dropped, never raised.
  for _, junk in ipairs(L.JUNK) do
    local t = json.encode({ v = 1, epoch = "1", layout = "canvas", cam = { x = 1 }, pages = { { id = "a", kind = "claude",
      file = "p1-0001.json", x = type(junk) == "number" and junk or nil, size = { w = 5 } } } })
    local okd, r = pcall(doc.decode_index, t)
    if not okd then ok("junk box does not raise", false, r) end
  end
end

do -- load: a canvas folder and a paper folder do not mix
  local fs = memfs()
  local d = doc.new("5", "canvas")
  doc.add(d, { id = "a", kind = "claude" })
  assert(doc.save(d, "/c", fs))
  ok("saved as canvas.json", fs.files["/c/canvas.json"] ~= nil and fs.files["/c/doc.json"] == nil)
  local back = doc.load("/c", fs, "canvas")
  ok("loaded as a canvas", back.layout == "canvas" and #back.pages == 1)
  local paper = doc.load("/c", fs)
  ok("a paper load does not see canvas.json", paper.layout == nil and #paper.pages == 0)
  fs.files["/c/canvas.json"] = assert(doc.encode_index(doc.new("6")))
  local wrong, err = doc.load("/c", fs, "canvas")
  ok("a paper index in canvas.json: a new canvas, kept as .bad", wrong.layout == "canvas" and #wrong.pages == 0
    and err ~= nil and fs.files["/c/canvas.json.bad"] ~= nil)
end

local function open(fs)
  timers = {}
  return store.open{ dir = "/canvas", fs = fs, schedule = sched, unschedule = unsched, clock = function() return 0 end }
end

do -- store: add, save, reopen
  local fs = memfs()
  local st = open(fs)
  ok("an empty canvas", S.count(st.scene) == 0)
  local specs = {}
  for i = 1, 7 do specs[i] = { id = "s" .. i, kind = "claude", text = "root = TextContent(\"" .. i .. "\")", done = true } end
  local added = st:add(specs, function(c) return 400 + 10 * #c.id, 100 + 20 * tonumber(c.id:sub(2)) end)
  ok("seven cards added", #added == 7 and S.count(st.scene) == 7)
  ok("measured sizes used", added[3].w == 420 and added[3].h == 160)
  local overlap
  for i = 1, #added do
    for j = i + 1, #added do
      if G.overlaps(added[i].pb, added[j].pb, 0) then overlap = i .. "/" .. j end
    end
  end
  ok("no overlaps", overlap == nil, overlap)
  ok("cards hold their doc pages", added[1].page and added[1].page.text:find("TextContent") and added[1].page.file)
  ok("a save was scheduled", #timers > 0)
  local again = st:add({ { id = "s1", kind = "claude", text = "x" } })
  ok("an id already on the canvas is skipped", #again == 0 and S.count(st.scene) == 7)
  S.move(st.scene, "s2", -500, 900)
  st:flush({ x = 33, y = -44, scale = 1 })
  local st2 = open(fs)
  ok("reopened: seven cards", S.count(st2.scene) == 7)
  local s2 = S.get(st2.scene, "s2")
  ok("reopened: a moved card keeps its place", s2 and s2.x == -500 and s2.y == 900)
  ok("reopened: sizes", s2 and s2.w == 420 and s2.h == 140)
  ok("reopened: the camera", st2.cam.x == 33 and st2.cam.y == -44)
  ok("reopened: page text", s2 and s2.page.text:find("TextContent"))
  ok("reopened: z-order", st2.scene.cards[1].id == "s1" and st2.scene.cards[7].id == "s7")
  -- More cards go right of the others.
  local b = S.bounds(st2.scene)
  local more = st2:add({ { id = "t1", kind = "blank", ink = { { { x = 1, y = 2 }, { x = 30, y = 40, w = 4 } } } } },
    function() return 300, 200 end)
  ok("added right of everything", #more == 1 and more[1].pb.x >= b.x + b.w)
  st2:flush()
  local st3 = open(fs)
  local t1 = S.get(st3.scene, "t1")
  ok("a blank card's ink saved", t1 and #t1.page.ink == 1 and t1.page.ink[1][2].w == 4)
  -- A removed card's file goes.
  local gone = S.get(st3.scene, "s3").page.file
  S.remove(st3.scene, "s3")
  st3:flush()
  ok("a removed card's file is deleted", fs.files["/canvas/" .. gone] == nil)
  ok("and it is not on reopen", S.get(open(fs).scene, "s3") == nil)
end

do -- paper pages: copied, ink moved to card coordinates
  local fs = memfs()
  local pd = doc.new("9")
  local p = doc.add(pd, { id = "ab-1", kind = "claude", answer = true })
  p.text, p.done = "root = Card([t])\nt = TextContent(\"hi\")", true
  p.ink = { { { x = 148, y = 291, w = 3 }, { x = 200, y = 300 } } }
  p.fields = { ["1"] = { x = 48, y = 400, strokes = { { { x = 60, y = 410 } } } } }
  p.below = { { path = "2", y = 700 } }
  p.removed = { { path = "1", name = "t", type = "TextContent" } }
  local blank = doc.add(pd, { kind = "blank" })
  blank.ink = {}
  local empty = doc.add(pd, { id = "ab-2", kind = "claude" })
  empty.text = ""
  assert(doc.save(pd, "/paper", fs))
  local specs = store.paper_pages("/paper", fs, { x = 48, y = 191, width = 1168 })
  ok("pages with something on them only", #specs == 1)
  local s = specs[1]
  ok("id prefixed", s.id == "paper-ab-1")
  ok("text and answer kept", s.text == p.text and s.answer == true)
  ok("ink moved by the sheet's origin", s.ink[1][1].x == 100 and s.ink[1][1].y == 100 and s.ink[1][1].w == 3)
  ok("field box and ink moved", s.fields["1"].x == 0 and s.fields["1"].y == 209 and s.fields["1"].strokes[1][1].x == 12)
  ok("below moved", s.below[1].y == 509 and s.below[1].path == "2")
  ok("removed kept", s.removed[1].path == "1")
  ok("the paper's width", s.size.w == 1168)
  ok("the paper is not changed", fs.files["/paper/doc.json"] and doc.load_page(pd, p, "/paper", fs) and p.ink[1][1].x == 148)
  local st = open(fs)
  local added = st:add(specs)
  ok("a paper page becomes a card", #added == 1 and added[1].page.ink[1][1].x == 100 and added[1].size.w == 1168)
end

do -- fixture pages (the repository's)
  local fs = memfs()
  local real = doc.fs()
  fs.read = function(path, max) return real.read(path, max) end
  -- A listing without lfs (plain lua and luajit have none).
  fs.list = function(dir)
    local out = {}
    local pipe = io.popen("ls '" .. dir .. "' 2>/dev/null")
    if not pipe then return out end
    for name in pipe:lines() do out[#out + 1] = name end
    pipe:close()
    return out
  end
  do
    local specs = store.fixture_pages(L.ROOT, fs, 30)
    ok("30 fixture cards", #specs == 30)
    ok("ids fx-01..fx-30", specs[1].id == "fx-01" and specs[30].id == "fx-30")
    ok("fixture text", specs[1].text:find("root =", 1, true) ~= nil)
    local ids = {}
    for _, sp in ipairs(specs) do ids[sp.text] = true end
    local n = 0
    for _ in pairs(ids) do n = n + 1 end
    ok("all 14 fixture pages used", n == 14, n)
  end
  do -- keep(text) drops files before the repeat, so there are still n cards
    local specs = store.fixture_pages(L.ROOT, fs, 30, function(text) return text:find("Stack", 1, true) == nil end)
    ok("keep: still 30 cards", #specs == 30)
    local all, ids = true, {}
    for _, sp in ipairs(specs) do
      if sp.text:find("Stack", 1, true) then all = false end
      ids[sp.text] = true
    end
    local n = 0
    for _ in pairs(ids) do n = n + 1 end
    ok("keep: only accepted pages", all)
    ok("keep: fewer distinct pages", n < 14 and n > 0, n)
    ok("keep nothing: none", #store.fixture_pages(L.ROOT, fs, 5, function() return false end) == 0)
  end
  ok("no fixtures folder: none", #store.fixture_pages("/nowhere", memfs(), 5) == 0)
  do -- the gallery's pages (what the device has)
    local specs = store.fixture_pages(L.ROOT, fs, 30, nil, store.GALLERY)
    ok("gallery folder: 30 cards", #specs == 30)
    ok("gallery folder: its pages", specs[1].text:find("root =", 1, true) ~= nil)
  end
end

do -- Clear: the canvas is archived (moved, nothing deleted) and an empty one starts; a removed card is saved
  local fs = memfs()
  local st = open(fs)
  local specs = {}
  for i = 1, 3 do specs[i] = { id = "k" .. i, kind = "claude", text = "root = TextContent(\"" .. i .. "\")", done = true } end
  st:add(specs, function() return 400, 120 end)
  st.store.doc.have, st.store.doc.reset = "ab-7", "tok-1"
  st:remove("k2")
  st:flush({ x = 5, y = 6, scale = 1 })
  ok("remove: saved (the card is gone on reopen)", S.get(open(fs).scene, "k2") == nil and S.count(open(fs).scene) == 2)
  local files = {}
  for _, c in ipairs(st.scene.cards) do files[#files + 1] = c.page.file end
  local info, why = st:archive({ x = 70, y = 80, scale = 1 })
  ok("archive: info with the folder", info and info.dir and info.dir:find("^/canvas/archive/") ~= nil, why)
  ok("archive: the scene is empty, the camera reset", S.count(st.scene) == 0 and st.cam.x == nil)
  local moved = info ~= nil
  for _, f in ipairs(files) do
    if not (info and fs.files[info.dir .. "/" .. f] and not fs.files["/canvas/" .. f]) then moved = false end
  end
  ok("archive: every card file moved into the archive folder", moved and #files == 2)
  ok("archive: the old index is in the archive", info and fs.files[info.dir .. "/canvas.json"] ~= nil)
  local again = open(fs)
  ok("archive: reopened, an empty canvas", S.count(again.scene) == 0 and again.cam.x == nil)
  ok("archive: have and reset kept (the bridge's place)", again.store.doc.have == "ab-7" and again.store.doc.reset == "tok-1")
  local old = store.open{ dir = info.dir, fs = fs, schedule = sched, unschedule = unsched }
  ok("archive: the archived canvas opens with its cards", S.count(old.scene) == 2 and old.cam.x == 70)
  local add = st:add({ { id = "n1", kind = "claude", text = "x" } }, function() return 300, 100 end)
  ok("after archive: new cards go on the empty canvas", #add == 1 and S.count(st.scene) == 1)
end

T.done()
