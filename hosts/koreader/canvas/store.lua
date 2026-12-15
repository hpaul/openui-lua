--[[
The canvas on disk (plan §1.4): the same files as the paper document
(hosts/koreader/doc.lua), in their own folder, openui-canvas/ in KOReader's
data dir. The index is canvas.json: doc.json's shape plus "layout": "canvas",
the camera, and each card's box (x, y, w, h, rot, from, size). Card files are
doc page files. Saving is the document store's: debounced, written to a
temporary file and renamed, never while the pen is down.

    local store = require("koreader.canvas.store")
    local st = store.open{ dir =, fs =, busy =, log =, schedule =, unschedule = }
    st.scene, st.cam        -- eink.canvas.scene (cards hold their doc pages),
                            -- and the saved camera fields { x, y, scale } (may be empty)
    st:changed(page)        -- a card's page (or nil: only boxes or the camera) changed
    st:flush(cam)           -- save now
    st:add(specs, measure)  -- new cards from page specs, in columns right of the
                            -- canvas; measure(card) -> w, h lays one out
    st:addCard(spec)        -- one new card at its place (phase P5: an ink card,
                            -- an answer); spec = a page spec plus x, y, w, h,
                            -- size, bleed, from; returns the card, or nil, why
    st:remove(id)           -- a card leaves the canvas (its page file goes)
    st:archive(cam)         -- Clear: the canvas is saved, its files move to
                            -- <dir>/archive/<UTC time>/ (doc.archive: nothing is
                            -- deleted), and an empty canvas starts (no cards, no
                            -- camera; `have` and `reset` kept). Returns
                            -- { name =, dir =, pages =, moved = }, or nil, why
    st:inkId()              -- a fresh id for an ink card ("ink-<epoch>-<n>": never
                            -- one of the paper's "kobo-<n>" ids the bridge knows)
    store.paper_pages(dir, fs, origin)     -- the paper document's pages as specs
    store.fixture_pages(repo, fs, n, keep, folder) -- n cards from the .oui files
                                           -- under repo/folder (default FIXTURES,
                                           -- tests/fixtures/pages; GALLERY on the device);
                                           -- keep(text): only files it accepts
    store.default_dir()

A page spec is a doc page's fields: { id, kind, answer, cont, text, done,
ink, fields, removed, pressed, below, state, selected, size }. Paper pages are copied
(the paper document is only read): their ids get the prefix "paper-", and
their ink, field boxes and `below` move from the paper page's coordinates
(the sheet's top left, `origin`) to card coordinates. A paper page keeps the
paper's layout width (size.w), so its ink stays where it was written.

Only doc.store and default_dir touch KOReader (and only when called), so
tests run this with an in-memory fs and a fake scheduler.
]]

local doc = require("koreader.doc")
local S = require("eink.canvas.scene")
local A = require("eink.canvas.arrange")
local bleed = require("eink.bleed")

local floor = math.floor

local M = {}

M.FOLDER = "openui-canvas"
M.FIXTURES = "tests/fixtures/pages" -- under the repository (the emulator; not installed on the device)
M.GALLERY = "hosts/koreader/gallery" -- the component gallery's pages (installed on the device)
M.FIXTURE_CARDS = 30
M.COLS = 3
M.PAPER_PREFIX = "paper-"

function M.default_dir()
  local DataStorage = require("datastorage")
  return DataStorage:getDataDir() .. "/" .. M.FOLDER
end

local Store = {}
Store.__index = Store

local CONTENT = { "text", "done", "ink", "fields", "removed", "pressed", "below", "state", "selected" }

function M.open(opts)
  opts = opts or {}
  local self = setmetatable({ opts = opts }, Store)
  self.store = doc.store{
    dir = opts.dir or M.default_dir(), layout = "canvas", fs = opts.fs, busy = opts.busy, log = opts.log,
    schedule = opts.schedule, unschedule = opts.unschedule, clock = opts.clock,
    before = opts.before,
  }
  local d = self.store.doc
  local entries = {}
  for i, p in ipairs(d.pages) do
    self.store:page(p)
    local b = d.boxes and d.boxes[p.id] or {}
    entries[i] = { id = p.id, x = b.x, y = b.y, w = b.w, h = b.h, rot = b.rot, from = b.from, size = b.size, page = p }
  end
  local scene, cam, dropped = S.decode({ cards = entries, cam = d.cam })
  self.scene, self.cam, self.dropped = scene, cam, dropped
  if #dropped > 0 and opts.log then opts.log("canvas: " .. #dropped .. " cards dropped: " .. table.concat(dropped, "; ")) end
  return self
end

--- The scene's order and boxes and the camera, into the document.
function Store:sync(cam)
  local d = self.store.doc
  local enc = S.encode(self.scene, cam)
  local pages, boxes = {}, {}
  for i, c in ipairs(self.scene.cards) do
    if c.page then
      pages[#pages + 1] = c.page
      boxes[c.id] = enc.cards[i]
    end
  end
  for _, p in ipairs(d.pages) do
    if not boxes[p.id] then d.trash[#d.trash + 1] = p.file end
  end
  d.pages, d.boxes = pages, boxes
  if enc.cam then d.cam = enc.cam end
  d.current = #pages
  d.dirty = true
end

--- A card's page changed (page), or only the boxes or the camera (nil).
function Store:changed(page, cam)
  if cam then self.cam_now = cam end
  self:sync(self.cam_now)
  self.store:changed(page)
end

function Store:flush(cam)
  if cam then self.cam_now = cam end
  self:sync(self.cam_now)
  self.store:flush()
end

--- Adds cards for page specs in columns right of the canvas. measure(card)
--- lays a card out and returns its w, h (nil: keep the spec's size); it may
--- also set card.bleed (its paint margins), which the columns respect. Specs
--- whose id is on the canvas already are skipped. Returns the cards added.
function Store:add(specs, measure, opts)
  opts = opts or {}
  local d = self.store.doc
  local fresh = {}
  for _, sp in ipairs(specs) do
    if type(sp) == "table" and sp.id and not S.get(self.scene, sp.id) then
      local tmp = S.card({ id = sp.id, size = sp.size, w = sp.w, h = sp.h, page = sp })
      if tmp then
        if measure then
          local ok, w, h = pcall(measure, tmp)
          if ok and w and h then tmp.w, tmp.h = w, h end
        end
        fresh[#fresh + 1] = tmp
      end
    end
  end
  local x0, y0 = A.right_of(self.scene, bleed.CARD_GAP)
  local spots = A.columns(fresh, { x = opts.x or x0, y = opts.y or y0, cols = opts.cols or M.COLS })
  local added = {}
  for i, tmp in ipairs(fresh) do
    local sp = tmp.page
    local page = doc.add(d, { id = sp.id, kind = sp.kind, answer = sp.answer })
    if not page then break end
    page.cont = sp.cont
    for _, k in ipairs(CONTENT) do
      if sp[k] ~= nil then page[k] = sp[k] end
    end
    page.text = type(page.text) == "string" and page.text or ""
    local c = S.add(self.scene, { id = page.id, x = spots[i].x, y = spots[i].y, w = tmp.w, h = tmp.h,
      size = tmp.size, bleed = tmp.bleed, page = page })
    if c then
      added[#added + 1] = c
    else
      table.remove(d.pages)
      d.trash[#d.trash + 1] = page.file
    end
  end
  if #added > 0 then
    for _, c in ipairs(added) do c.page.dirty = true end
    self:changed(nil)
  end
  return added
end

--- One new card at its place (see the header).
function Store:addCard(spec)
  if type(spec) ~= "table" then return nil, "no spec" end
  local d = self.store.doc
  if spec.id and S.get(self.scene, spec.id) then return nil, "duplicate id" end
  local page, why = doc.add(d, { id = spec.id, kind = spec.kind, answer = spec.answer })
  if not page then return nil, why end
  for _, k in ipairs(CONTENT) do
    if spec[k] ~= nil then page[k] = spec[k] end
  end
  page.text = type(page.text) == "string" and page.text or ""
  local c, err = S.add(self.scene, { id = page.id, x = spec.x, y = spec.y, w = spec.w, h = spec.h,
    size = spec.size, bleed = spec.bleed, from = spec.from, page = page })
  if not c then
    table.remove(d.pages)
    d.trash[#d.trash + 1] = page.file
    return nil, err
  end
  page.dirty = true
  self:changed(page)
  return c
end

function Store:remove(id)
  local c = S.remove(self.scene, id)
  if c then self:changed(nil) end
  return c
end

function Store:archive(cam)
  if cam then self.cam_now = cam end
  self:sync(self.cam_now)
  local info, why = self.store:archive()
  if not info then return nil, why end
  self.scene = S.new()
  self.cam, self.cam_now, self.dropped = {}, nil, {}
  return info
end

function Store:inkId()
  local d = self.store.doc
  local n = d.seq + 1
  local id = ("ink-" .. tostring(d.epoch) .. "-" .. n):sub(1, doc.LIMITS.id)
  while S.get(self.scene, id) do
    n = n + 1
    id = ("ink-" .. tostring(d.epoch) .. "-" .. n):sub(1, doc.LIMITS.id)
  end
  return id
end

-- Seeds -------------------------------------------------------------------------------------

local function shift_strokes(strokes, dx, dy)
  local out = {}
  for i, s in ipairs(type(strokes) == "table" and strokes or {}) do
    local n = {}
    for j, p in ipairs(type(s) == "table" and s or {}) do n[j] = { x = p.x + dx, y = p.y + dy, w = p.w } end
    out[i] = n
  end
  return out
end

local function copy_map(t)
  if type(t) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function copy_list(t)
  local out = {}
  for i, v in ipairs(type(t) == "table" and t or {}) do
    if type(v) == "table" then
      local c = {}
      for k, x in pairs(v) do c[k] = x end
      out[i] = c
    else
      out[i] = v
    end
  end
  return out
end

--- The paper document's pages (in `dir`, read only) as card specs.
--- origin = { x, y, width }: where the paper app draws a page (its sheet's
--- left, top and layout width).
function M.paper_pages(dir, fs, origin)
  local pd = doc.load(dir, fs)
  local ox, oy = origin.x or 0, origin.y or 0
  local specs = {}
  for _, p in ipairs(pd.pages) do
    doc.load_page(pd, p, dir, fs)
    if p.text ~= "" or doc.has_ink(p) then
      local id = (M.PAPER_PREFIX .. p.id):sub(1, doc.LIMITS.id)
      local fields = {}
      for path, f in pairs(p.fields or {}) do
        fields[path] = { x = (f.x or 0) - ox, y = (f.y or 0) - oy, strokes = shift_strokes(f.strokes, -ox, -oy) }
      end
      local below = copy_list(p.below)
      for _, b in ipairs(below) do
        if type(b.y) == "number" then b.y = b.y - oy end
      end
      specs[#specs + 1] = {
        id = id, kind = p.kind, answer = p.answer, text = p.text, done = true,
        cont = p.cont and (M.PAPER_PREFIX .. p.cont):sub(1, doc.LIMITS.id) or nil,
        ink = shift_strokes(p.ink, -ox, -oy), fields = fields, removed = copy_list(p.removed),
        pressed = copy_list(p.pressed), below = below, state = p.state,
        selected = copy_map(p.selected),
        size = { w = origin.width },
      }
    end
  end
  return specs
end

--- n card specs from the fixture pages under repo (the emulator's test
--- canvas), in file order, repeated until there are n. keep(text), when
--- given, drops the files it returns false for (pages written for another
--- component library than the app's).
function M.fixture_pages(repo, fs, n, keep, folder)
  n = n or M.FIXTURE_CARDS
  local root = repo .. "/" .. (folder or M.FIXTURES)
  local files = {}
  local function walk(dir)
    for _, name in ipairs(fs.list and fs.list(dir) or {}) do
      local path = dir .. "/" .. name
      if name:match("%.oui$") then
        files[#files + 1] = path
      elseif not name:match("%.") then
        walk(path)
      end
    end
  end
  walk(root)
  table.sort(files)
  local texts = {}
  for _, path in ipairs(files) do
    local text = fs.read(path, doc.LIMITS.text)
    if text and (not keep or keep(text)) then texts[#texts + 1] = text end
  end
  local specs = {}
  if #texts == 0 then return specs end
  for i = 1, n do
    specs[i] = { id = string.format("fx-%02d", i), kind = "claude", text = texts[(i - 1) % #texts + 1], done = true }
  end
  return specs
end

return M
