--[[
The document of the paper app (hosts/koreader/paper_app.lua), kept like a
notebook: every page Claude sends is added at the end, the user adds blank
pages of their own, and each page keeps what the user did on it (free ink,
handwriting in fields, removed components, pressed buttons, form state). It
is saved to files on every change (debounced) and read again when the app
opens.

    local doc = require("koreader.doc")
    local d = doc.new()                       -- an empty document
    local page = doc.add(d, { id = "ab-3", kind = "claude" })  -- at the end
                                 -- (answer = true: Claude's answer to the user)
    local i, page = doc.find(d, "ab-3")
    doc.path_of(node)            -- "2/1": child positions from the root
    doc.node_at(root, path)      -- the node at a path, or nil
    doc.hidden(root, page.removed) -- set of node ids: removed components
                                 -- and everything inside them
    doc.has_ink(page)            -- free ink or handwriting on the page
    doc.ink_bottom(page)         -- the lowest y of the page's free ink, or nil
    doc.apply_edit(page, merged, session, { below = y }) -- the page's text
                                 -- becomes `merged` (an edit, merged with
                                 -- openui.merge); its removed parts, field ink,
                                 -- pressed buttons and `below` follow their
                                 -- components (see "Edits")
    doc.below_ids(root, page.below) -- { [node id] = y } for layout's env.below
    doc.encode_page(page), doc.decode_page(text)   -- one page file
    doc.encode_index(d), doc.decode_index(text)    -- the index file
    doc.load(dir, fs)            -- the document in `dir` (pages not read yet)
    doc.load_page(d, page, dir, fs) -- reads one page's file, once
    doc.save(d, dir, fs)         -- writes the changed pages and the index
    doc.new(epoch, "canvas")     -- an empty canvas (layout "canvas", below)
    doc.archive(d, dir, fs, now) -- moves the document's files to
                                 -- dir/archive/<UTC time>/ and returns a new,
                                 -- empty document and what was moved

    local store = doc.store{ dir =, busy = function() return pen:near() end }
    store.doc                    -- the document, loaded from `dir`
    store:changed(page)          -- page (or nil: the index) changed; saved
                                 -- SAVE_DELAY seconds after the last change
    store:flush()                -- save now (on close)
    store:archive()              -- save, archive, start an empty document
                                 -- (store.doc is the new one)

A page in memory:

    { id = "ab-3",         -- the bridge's page id, or "kobo-<n>" for a blank page
      kind = "claude",     -- or "blank"
      answer = true,       -- a Claude page that is Claude's answer to the user
                           -- (an ask about the page, or a press on an answer page); nil for
                           -- a page from an agent
      cont = "ab-3",       -- the first page of the answer this page continues
                           -- (its overflow, hosts/koreader/paper.lua); nil
                           -- for any other page
      file = "p1765...-0003.json",
      text = "",           -- the page's OpenUI Lang
      done = false,        -- all of the text came
      ink = { stroke },    -- free ink, page coordinates; stroke = { { x =, y =, w = }, ... }
      fields = { [path] = { x =, y =, strokes = { stroke } } }, -- handwriting
                           -- of field `path`, relative to its box (x, y) when written
      removed = { { path =, name =, type = } }, -- removed components
      pressed = { path },  -- buttons pressed on this page (their hand marks)
      below = { { path =, y = } }, -- parts an edit added: drawn no higher than y
                           -- (under the user's lowest free ink when it came)
      state = nil,         -- the session's state snapshot (openui.js value)
      selected = nil,      -- { [layout key] = n }: the page each Tabs or Carousel
                           -- shows and the open item of each fold (eink.layout
                           -- env.selected; koreader.sheet turnPage), nil for none
      loaded = true, dirty = true }

Components are named by path, not by node id: ids depend on how the text
was parsed (streamed or whole), the tree does not. A path is the 1-based
position among the parent's children, from the root down, joined by "/";
the root is "".

Files, in `dir` (KOReader's data dir .. "/openui-doc" on the device):

    doc.json             the index:
      { "v": 1, "epoch": "1765...", "seq": 3, "current": 2, "have": "ab-3", "reset": "",
        "pages": [ { "id": "ab-1", "kind": "claude", "file": "p1765...-0001.json", "answer": true,
                     "cont": "ab-1" }, ... ] }
    p<epoch>-<seq>.json  one page:
      { "v": 1, "id": "ab-1", "kind": "claude", "done": true, "text": "root = ...",
        "ink": [ "x,y,w x,y,w ...", ... ],
        "fields": [ { "path": "2/1", "x": 48, "y": 930, "ink": [ "x,y,w ...", ... ] } ],
        "removed": [ { "path": "1", "name": "head", "type": "CardHeader" } ],
        "pressed": [ "3/2" ], "below": [ { "path": "3", "y": 940 } ], "state": { ... },
        "selected": { "tabs": 2, "acc": 0 } }

A canvas (hosts/koreader/canvas/, plan §1.4) is the same document with
layout "canvas": its index is canvas.json (in its own folder, openui-canvas/),
which adds "layout": "canvas", "cam": { "x", "y", "scale" } and per page
the card's box: "x", "y", "w", "h", and when set "rot", "from" and "size"
({ "w", "min_w", "max_w" }). They are read into d.cam and d.boxes[id] as
plain numbers, unchecked (eink.canvas.scene cleans them). A canvas holds up
to LIMITS.cards pages and refuses more instead of dropping the oldest. The
paper document never writes these keys and ignores them when it reads.

A stroke is one string of "x,y,w" points (whole pixels, w the ink width,
0 for the default) separated by spaces: compact, and quick to read back.
    archive/<UTC time>/  an archived document: the same files, moved there
                         when the user starts a new document (never deleted)

Edits (apply_edit). A page changes in place when an edit comes (OpenUI's edit
mode, spec 7: the caller merges the patch with openui.merge). The session
that shows the page's old text is updated to the merged text; the session
keeps a node when its statement name, type and parent stay (an inline
component: its place in its parent's props), and each path saved on the page
follows its node to its new place, so a part that only moves (a sibling
added before it) keeps what belongs to it. Then:
  - free ink stays where it is, in page coordinates, like ink on paper;
  - field ink follows its field; a field the edit deleted or turned into
    another type leaves its handwriting on the page as free ink, where it
    was written;
  - a removed (struck-out) part stays removed while it is the same part; an
    edit that deletes it, or changes the part itself (its props, or which
    children it has), drops the removal, so the new content shows;
  - pressed-button marks and `below` follow their nodes and go with them;
  - the form state is kept by name (session state), so a field the edit
    keeps keeps its value; a renamed field starts empty.
With opts.below = y, the parts the edit added (the topmost new nodes: a
statement name that was not there before, or an inline component under a
part that was) get a `below` entry: the layout draws them no higher than y,
so a reply appended to the page starts under the user's handwriting.

`have` is the last page that came whole from the bridge, so the listener
does not get it again. `reset` is the last new-document token from the
bridge that this tablet acted on (stream.listen, on_reset). A new document
after an archive keeps both, because the bridge already sent those. Each file is written to a temporary name and then
renamed, so a crash never leaves half a file; a file that cannot be read
(missing, too large, not JSON, wrong shapes) is skipped, never raised: a bad
index starts a new document (the old one is kept as doc.json.bad), a bad
page file leaves an empty page. Every count is capped by LIMITS.

The pure functions above take `fs`, the file access ({ read, write,
remove, rename, mkdir, list }; read(path, max) returns nil without a message for
a missing file; list(dir) the names in a folder, {} for a missing one); doc.fs() is the one for KOReader (io, os and
lfs), so tests use an in-memory one. Only doc.fs() and doc.store() touch
KOReader, and only when they are called.
]]

local json = require("openui.json")
local js = require("openui.js")
local pen = require("eink.pen")
local marks = require("eink.canvas.marks")

local floor, min = math.floor, math.min
local concat, insert = table.concat, table.insert
local tonumber, tostring, type, ipairs, pairs, pcall = tonumber, tostring, type, ipairs, pairs, pcall

local D = {}

D.VERSION = 1
D.INDEX = "doc.json"
D.CANVAS_INDEX = "canvas.json"

--- Limits on what one document holds and on the files read back.
D.LIMITS = {
  pages = 200,                   -- pages in a document; a new page past this drops the oldest
  cards = 2000,                  -- pages (cards) on a canvas; a new one past this is refused
  strokes = 2000,                -- free-ink strokes on one page
  points = pen.LIMITS.points,    -- points of one stroke
  page_points = 200000,          -- points on one page, free ink and fields together
  fields = 64,                   -- fields with handwriting on one page
  field_strokes = 2000,          -- strokes in one field
  removed = 256,                 -- removed components on one page
  below = 64,                    -- parts placed below the user's ink on one page
  pressed = 64,                  -- pressed buttons remembered on one page
  selected = 64,                 -- pages and folds shown remembered on one page
  text = 100000,                 -- bytes of one page's OpenUI text (the bridge sends at most 20000 characters)
  id = 64,                       -- bytes of a page id
  path = 128,                    -- bytes of a component path
  name = 200,                    -- bytes of a statement or type name
  depth = 200,                   -- levels of a component path
  hidden = 20000,                -- nodes hidden by the removed components of one page
  page_bytes = 4 * 1024 * 1024,  -- largest page file read or written
  index_bytes = 256 * 1024,      -- largest index file read or written (a document)
  canvas_index_bytes = 2 * 1024 * 1024, -- the same for a canvas (2000 cards with boxes)
}

D.ARCHIVE = "archive"  -- the folder, inside the document's, that keeps archived documents
D.ARCHIVE_NAMES = 50   -- names tried for one archive (several in one second get -2, -3, ...)

D.SAVE_DELAY = 2       -- s: a change is saved this long after the last one
D.SAVE_MAX_WAIT = 20   -- s: while the pen is busy a save waits, at most this long

local L = D.LIMITS
local KINDS = { claude = true, blank = true }

local num = js.is_finite

local function short_string(v, max)
  if type(v) ~= "string" or #v > max then return nil end
  return v
end

local function list(v)
  if js.is_array(v) or (type(v) == "table" and getmetatable(v) == nil) then return v end
  return nil
end

local function field_of(o, k)
  if js.is_object(o) then return js.get(o, k) end
  if type(o) == "table" and getmetatable(o) == nil then return o[k] end
  return nil
end

--- A page's `selected` (a plain table, or the object read from its file):
--- whole numbers from 0 under string keys up to LIMITS.name bytes, the
--- first LIMITS.selected keys in sorted order; nil when none is left.
local function selected_of(v)
  local keys = {}
  if js.is_object(v) then
    for _, k in ipairs(v.keys) do keys[#keys + 1] = k end
  elseif type(v) == "table" and getmetatable(v) == nil then
    for k in pairs(v) do
      if type(k) == "string" then keys[#keys + 1] = k end
    end
  else
    return nil
  end
  table.sort(keys)
  local out, n = {}, 0
  for _, k in ipairs(keys) do
    if n >= L.selected then break end
    local p = field_of(v, k)
    if short_string(k, L.name) and num(p) and p >= 0 and p == floor(p) then
      out[k] = p
      n = n + 1
    end
  end
  return n > 0 and out or nil
end

-- ---------------------------------------------------------------------------
-- The document
-- ---------------------------------------------------------------------------

--- An empty document. `epoch` (a string of digits) keeps its file names apart
--- from those of an earlier document in the same folder.
--- `layout` "canvas": an empty canvas (see "A canvas" at the top).
function D.new(epoch, layout)
  epoch = tostring(epoch or os.time()):gsub("%D", "")
  if epoch == "" then epoch = "0" end
  local d = { v = D.VERSION, epoch = epoch, seq = 0, current = 0, have = "", reset = "", pages = {}, dirty = true, trash = {} }
  if layout == "canvas" then
    d.layout, d.boxes = "canvas", {}
  end
  return d
end

--- The index file's name and size limit of document d.
local function index_of(d)
  if d and d.layout == "canvas" then return D.CANVAS_INDEX, L.canvas_index_bytes end
  return D.INDEX, L.index_bytes
end
D.index_of = index_of

local function new_page(d, id, kind, answer)
  d.seq = d.seq + 1
  return {
    id = id, kind = kind, answer = (answer == true and kind == "claude") or nil,
    file = string.format("p%s-%04d.json", d.epoch, d.seq),
    text = "", done = kind == "blank", ink = {}, fields = {}, removed = {}, pressed = {}, below = {},
    loaded = true, dirty = true,
  }
end

--- Adds a page at the end: { id =, kind = "claude" or "blank", answer = true
--- for Claude's answer to the user }. With `after` (an index), the page goes
--- right after that page instead, and `cont` names the page it continues (an
--- answer that did not fit). Returns the new page, and the page dropped to
--- stay within LIMITS.pages, if any.
function D.add(d, spec)
  local kind = KINDS[spec.kind] and spec.kind or "claude"
  local id = short_string(spec.id, L.id) or ("kobo-" .. (d.seq + 1))
  local page = new_page(d, id, kind, spec.answer)
  page.cont = short_string(spec.cont, L.id)
  local at = #d.pages + 1
  if num(spec.after) and spec.after >= 0 and spec.after < #d.pages then at = floor(spec.after) + 1 end
  local dropped
  if d.layout == "canvas" and #d.pages >= L.cards then
    d.seq = d.seq - 1
    return nil, "the canvas is full"
  end
  if d.layout ~= "canvas" and #d.pages >= L.pages then
    dropped = table.remove(d.pages, 1)
    d.trash[#d.trash + 1] = dropped.file
    if d.current > 1 then d.current = d.current - 1 end
    if at > 1 then at = at - 1 end
  end
  if at <= #d.pages and d.current >= at then d.current = d.current + 1 end
  table.insert(d.pages, at, page)
  d.dirty = true
  return page, dropped
end

--- The index and the page with id `id`, or nil.
function D.find(d, id)
  for i, p in ipairs(d.pages) do
    if p.id == id then return i, p end
  end
  return nil
end

--- The latest page from Claude, and its index.
function D.latest_claude(d)
  for i = #d.pages, 1, -1 do
    if d.pages[i].kind == "claude" then return d.pages[i], i end
  end
  return nil
end

function D.has_ink(page)
  if type(page) ~= "table" then return false end
  if type(page.ink) == "table" and #page.ink > 0 then return true end
  for _, f in pairs(type(page.fields) == "table" and page.fields or {}) do
    if type(f) == "table" and type(f.strokes) == "table" and #f.strokes > 0 then return true end
  end
  return false
end

--- After an edit wrote OpenUI on `page`: a blank page the user wrote on is
--- Claude's page now (its answer page when the edit answers an ask, edit
--- kind "answer"). True when the page was blank.
function D.claude_page(page, edit_kind)
  if page.kind ~= "blank" then return false end
  page.kind = "claude"
  page.answer = edit_kind == "answer" or nil
  return true
end

--- The parts struck out of `page`, as a page report lists them (POST
--- /kobo/page `removed`): a JSON array of { path, name, type }.
function D.removed_list(page)
  local out = js.array({})
  for i, r in ipairs(page.removed) do out[i] = { path = r.path, name = r.name, type = r.type } end
  return out
end

-- ---------------------------------------------------------------------------
-- Paths of components
-- ---------------------------------------------------------------------------

--- The path of a session node: its position among its parent's children,
--- from the root down ("" for the root), or nil.
function D.path_of(node)
  local parts, n = {}, node
  for _ = 1, L.depth do
    if type(n) ~= "table" then return nil end
    local p = n.parent
    if p == nil then return concat(parts, "/") end
    local at
    for i, c in ipairs(type(p.children) == "table" and p.children or {}) do
      if c == n then
        at = i
        break
      end
    end
    if not at then return nil end
    insert(parts, 1, tostring(at))
    n = p
  end
  return nil
end

--- The node at `path` under `root`, or nil.
function D.node_at(root, path)
  if type(root) ~= "table" or type(path) ~= "string" or #path > L.path then return nil end
  if path == "" then return root end
  local n = root
  for part in (path .. "/"):gmatch("([^/]*)/") do
    local i = part:match("^%d+$") and tonumber(part)
    local kids = type(n.children) == "table" and n.children or nil
    if not i or not kids or not kids[i] then return nil end
    n = kids[i]
  end
  return n
end

--- The ids of the nodes `removed` ({ { path = }, ... }) hides: each removed
--- component and everything inside it.
function D.hidden(root, removed)
  local set, count = {}, 0
  if type(root) ~= "table" or type(removed) ~= "table" then return set end
  for _, r in ipairs(removed) do
    local n = type(r) == "table" and D.node_at(root, r.path) or nil
    if n and n ~= root then
      local stack = { n }
      while #stack > 0 and count < L.hidden do
        local top = table.remove(stack)
        if top.id ~= nil and not set[top.id] then
          set[top.id] = true
          count = count + 1
          for _, c in ipairs(type(top.children) == "table" and top.children or {}) do stack[#stack + 1] = c end
        end
      end
    end
  end
  return set
end

--- The lowest y of the page's free ink, or nil when it has none.
function D.ink_bottom(page)
  local low
  for _, s in ipairs(type(page) == "table" and type(page.ink) == "table" and page.ink or {}) do
    for _, p in ipairs(type(s) == "table" and s or {}) do
      if type(p) == "table" and num(p.y) and (not low or p.y > low) then low = p.y end
    end
  end
  return low
end

--- { [node id] = y } for the page's `below` entries that are on show under `root`.
function D.below_ids(root, below)
  local out = {}
  for _, b in ipairs(type(below) == "table" and below or {}) do
    local n = type(b) == "table" and num(b.y) and D.node_at(root, b.path) or nil
    if n and n.id ~= nil then out[n.id] = b.y end
  end
  return out
end

-- ---------------------------------------------------------------------------
-- Edits (see "Edits" above)
-- ---------------------------------------------------------------------------

local function alive(s, n) return type(n) == "table" and s:node(n.id) == n end

--- Applies an edit: `s` shows page.text (whole); it is updated to `merged`.
--- Returns the changeset of that update and what happened to the page's
--- parts: { moved =, unremoved =, freed =, dropped =, added = { path } }.
function D.apply_edit(page, merged, s, opts)
  opts = opts or {}
  local root0 = s:root()
  -- Statement names before the edit, to tell new parts from old ones.
  local names = {}
  if root0 then
    local stack = { root0 }
    while #stack > 0 do
      local n = table.remove(stack)
      if n.statement then names[n.statement] = true end
      for _, c in ipairs(type(n.children) == "table" and n.children or {}) do stack[#stack + 1] = c end
    end
  end
  local function at(path) return root0 and D.node_at(root0, path) or nil end
  local removed, fields, pressed, below = {}, {}, {}, {}
  for i, r in ipairs(page.removed or {}) do removed[i] = { r, at(r.path) } end
  for path, f in pairs(page.fields or {}) do fields[#fields + 1] = { path, f, at(path) } end
  table.sort(fields, function(a, b) return a[1] < b[1] end)
  for i, p in ipairs(page.pressed or {}) do pressed[i] = { p, at(p) } end
  for i, b in ipairs(page.below or {}) do below[i] = { b, at(b.path) } end

  local ch = s:update(type(merged) == "string" and merged or "", false)
  local info = { moved = 0, unremoved = 0, freed = 0, dropped = 0, added = {} }
  local changed, added = {}, {}
  for _, id in ipairs(ch.changed or {}) do changed[id] = true end
  for _, id in ipairs(ch.added or {}) do added[id] = true end
  local function follow(old_path, n)
    local path = D.path_of(n)
    if path and path ~= old_path then info.moved = info.moved + 1 end
    return path
  end

  local out = {}
  for _, e in ipairs(removed) do
    local r, n = e[1], e[2]
    local path = alive(s, n) and not changed[n.id] and follow(r.path, n) or nil
    if path and path ~= "" then
      out[#out + 1] = { path = path, name = n.statement or r.name, type = n.type }
    else
      info.unremoved = info.unremoved + 1
    end
  end
  page.removed = out

  local fout = {}
  for _, e in ipairs(fields) do
    local path, f, n = e[1], e[2], e[3]
    if not n then
      fout[path] = f -- not on show before either: kept for later, as before
    else
      local np = alive(s, n) and follow(path, n) or nil
      if np then
        fout[np] = f
      else
        -- The field is gone: its handwriting stays on the page as free ink.
        page.ink = page.ink or {}
        for _, st in ipairs(type(f.strokes) == "table" and f.strokes or {}) do
          if #page.ink < L.strokes then page.ink[#page.ink + 1] = st end
        end
        info.freed = info.freed + 1
      end
    end
  end
  page.fields = fout

  local pout = {}
  for _, e in ipairs(pressed) do
    local np = alive(s, e[2]) and follow(e[1], e[2]) or nil
    if np then pout[#pout + 1] = np else info.dropped = info.dropped + 1 end
  end
  page.pressed = pout

  local bout = {}
  for _, e in ipairs(below) do
    local np = alive(s, e[2]) and follow(e[1].path, e[2]) or nil
    if np then bout[#bout + 1] = { path = np, y = e[1].y } end
  end

  -- The parts the edit added, topmost only.
  local function new_part(n)
    if not added[n.id] then return false end
    if n.statement then return not names[n.statement] end
    return n.parent ~= nil and not added[n.parent.id]
  end
  local root1 = s:root()
  if root1 then
    local stack = { root1 }
    while #stack > 0 do
      local n = table.remove(stack)
      if new_part(n) then
        local path = D.path_of(n)
        if path then
          info.added[#info.added + 1] = path
          if num(opts.below) and #bout < L.below then bout[#bout + 1] = { path = path, y = opts.below } end
        end
      else
        local kids = type(n.children) == "table" and n.children or {}
        for i = #kids, 1, -1 do stack[#stack + 1] = kids[i] end
      end
    end
  end
  page.below = bout
  page.text = type(merged) == "string" and merged or ""
  page.done = true
  return ch, info
end

-- ---------------------------------------------------------------------------
-- Strokes
-- ---------------------------------------------------------------------------

local function round(v) return floor(v + 0.5) end

--- Strokes as a list of "x,y,w x,y,w" strings, within `budget` points in
--- all (and LIMITS.points per stroke, `max_strokes` strokes). Returns the
--- list and the points left of the budget.
function D.encode_strokes(strokes, max_strokes, budget)
  local out = js.array({})
  if type(strokes) ~= "table" then return out, budget end
  for _, s in ipairs(strokes) do
    if #out >= max_strokes or budget <= 0 then break end
    if type(s) == "table" then
      local parts = {}
      local n = min(#s, L.points, budget)
      for i = 1, n do
        local p = s[i]
        if type(p) == "table" and num(p.x) and num(p.y) then
          local w = num(p.w) and p.w > 0 and round(p.w) or 0
          parts[#parts + 1] = round(p.x) .. "," .. round(p.y) .. "," .. w
        end
      end
      if #parts > 0 then
        out[#out + 1] = concat(parts, " ")
        budget = budget - #parts
      end
    end
  end
  return out, budget
end

--- Strokes from a list of strings, within the same limits; bad entries and
--- bad points are left out.
function D.decode_strokes(v, max_strokes, budget)
  local out = {}
  local items = list(v)
  if not items then return out, budget end
  for _, s in ipairs(items) do
    if #out >= max_strokes or budget <= 0 then break end
    if type(s) == "string" then
      local stroke = {}
      local cap = min(L.points, budget)
      for x, y, w in s:gmatch("(%-?%d+),(%-?%d+),(%d+)") do
        if #stroke >= cap then break end
        local wn = tonumber(w)
        stroke[#stroke + 1] = { x = tonumber(x), y = tonumber(y), w = (wn and wn > 0 and wn < 100) and wn or nil }
      end
      if #stroke > 0 then
        out[#out + 1] = stroke
        budget = budget - #stroke
      end
    end
  end
  return out, budget
end

-- ---------------------------------------------------------------------------
-- Page files
-- ---------------------------------------------------------------------------

--- One page as JSON text, within LIMITS. Returns the text, or nil and a message.
function D.encode_page(page)
  local budget = L.page_points
  local ink
  ink, budget = D.encode_strokes(page.ink, L.strokes, budget)
  local fields = js.array({})
  local paths = {}
  for path in pairs(type(page.fields) == "table" and page.fields or {}) do
    if type(path) == "string" and #path <= L.path then paths[#paths + 1] = path end
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    if #fields >= L.fields then break end
    local f = page.fields[path]
    if type(f) == "table" and num(f.x) and num(f.y) then
      local strokes
      strokes, budget = D.encode_strokes(f.strokes, L.field_strokes, budget)
      if #strokes > 0 then fields[#fields + 1] = { path = path, x = round(f.x), y = round(f.y), ink = strokes } end
    end
  end
  local removed = js.array({})
  for _, r in ipairs(type(page.removed) == "table" and page.removed or {}) do
    if #removed >= L.removed then break end
    if type(r) == "table" and short_string(r.path, L.path) then
      removed[#removed + 1] = { path = r.path, name = short_string(r.name, L.name), type = short_string(r.type, L.name) }
    end
  end
  local pressed = js.array({})
  for _, p in ipairs(type(page.pressed) == "table" and page.pressed or {}) do
    if #pressed >= L.pressed then break end
    if short_string(p, L.path) then pressed[#pressed + 1] = p end
  end
  local below = js.array({})
  for _, b in ipairs(type(page.below) == "table" and page.below or {}) do
    if #below >= L.below then break end
    if type(b) == "table" and short_string(b.path, L.path) and num(b.y) then below[#below + 1] = { path = b.path, y = round(b.y) } end
  end
  local text = type(page.text) == "string" and page.text or ""
  if #text > L.text then return nil, "the page's text is too long" end
  local ok, out = pcall(json.encode, {
    v = D.VERSION, id = page.id, kind = page.kind, done = page.done == true, text = text,
    ink = ink, fields = fields, removed = removed, pressed = pressed, below = #below > 0 and below or nil,
    state = page.state,
    selected = selected_of(page.selected),
    -- The canvas (phase P6): Claude's marks on the ink, the tilt a model asked for (the card was
    -- turned by it when placed), and whether writing was answered (it then takes no new writing).
    marks = type(page.marks) == "table" and #page.marks > 0 and marks.encode(page.marks) or nil,
    rot_hint = num(page.rot_hint) and page.rot_hint or nil,
    answered = page.answered == true or nil,
  })
  if not ok then return nil, "could not encode the page: " .. tostring(out) end
  if #out > L.page_bytes then return nil, "the page file would be too large" end
  return out
end

--- The parts of a page file: { id, kind, done, text, ink, fields, removed,
--- pressed, state, selected }, or nil and a message. Bad parts are left out.
function D.decode_page(text)
  if type(text) ~= "string" then return nil, "no page file" end
  if #text > L.page_bytes then return nil, "the page file is too large" end
  local v, err = json.decode(text)
  if not js.is_object(v) then return nil, "the page file is not a JSON object" .. (err and (": " .. err) or "") end
  local out = { fields = {}, removed = {}, pressed = {}, below = {} }
  out.id = short_string(js.get(v, "id"), L.id)
  local kind = js.get(v, "kind")
  out.kind = KINDS[kind] and kind or nil
  out.done = js.get(v, "done") == true
  local t = js.get(v, "text")
  out.text = (type(t) == "string" and #t <= L.text) and t or ""
  local budget = L.page_points
  out.ink, budget = D.decode_strokes(js.get(v, "ink"), L.strokes, budget)
  local n = 0
  for _, f in ipairs(list(js.get(v, "fields")) or {}) do
    if n >= L.fields then break end
    local path = short_string(field_of(f, "path"), L.path)
    local x, y = field_of(f, "x"), field_of(f, "y")
    if path and num(x) and num(y) and not out.fields[path] then
      local strokes
      strokes, budget = D.decode_strokes(field_of(f, "ink"), L.field_strokes, budget)
      if #strokes > 0 then
        out.fields[path] = { x = x, y = y, strokes = strokes }
        n = n + 1
      end
    end
  end
  for _, r in ipairs(list(js.get(v, "removed")) or {}) do
    if #out.removed >= L.removed then break end
    local path = short_string(field_of(r, "path"), L.path)
    if path then
      out.removed[#out.removed + 1] = { path = path, name = short_string(field_of(r, "name"), L.name),
        type = short_string(field_of(r, "type"), L.name) }
    end
  end
  for _, p in ipairs(list(js.get(v, "pressed")) or {}) do
    if #out.pressed >= L.pressed then break end
    if short_string(p, L.path) then out.pressed[#out.pressed + 1] = p end
  end
  for _, b in ipairs(list(js.get(v, "below")) or {}) do
    if #out.below >= L.below then break end
    local path, y = short_string(field_of(b, "path"), L.path), field_of(b, "y")
    if path and num(y) then out.below[#out.below + 1] = { path = path, y = y } end
  end
  local state = js.get(v, "state")
  if js.is_object(state) then out.state = state end
  out.selected = selected_of(js.get(v, "selected"))
  local m = js.get(v, "marks")
  if m ~= nil then out.marks = marks.decode(m) end
  local rot = js.get(v, "rot_hint")
  if num(rot) and math.abs(rot) <= 180 then out.rot_hint = rot end
  if js.get(v, "answered") == true then out.answered = true end
  return out
end

-- ---------------------------------------------------------------------------
-- The index
-- ---------------------------------------------------------------------------

local FILE = "^p%d+%-%d+%.json$"

-- The canvas keys of one page's index entry (see "A canvas"): finite numbers only.
local BOX_KEYS = { "x", "y", "w", "h", "rot" }
local SIZE_KEYS = { "w", "min_w", "max_w" }

local function box_entry(entry, b)
  if type(b) ~= "table" then return end
  for _, k in ipairs(BOX_KEYS) do
    if num(b[k]) then entry[k] = b[k] end
  end
  if type(b.from) == "string" and #b.from <= L.id then entry.from = b.from end
  if type(b.size) == "table" then
    local size, any = {}, false
    for _, k in ipairs(SIZE_KEYS) do
      if num(b.size[k]) then size[k], any = b.size[k], true end
    end
    if any then entry.size = size end
  end
end

function D.encode_index(d)
  local canvas = d.layout == "canvas"
  local pages = js.array({})
  for _, p in ipairs(d.pages) do
    local entry = { id = p.id, kind = p.kind, file = p.file, answer = p.answer == true or nil, cont = p.cont }
    if canvas then box_entry(entry, d.boxes and d.boxes[p.id]) end
    pages[#pages + 1] = entry
  end
  local top = {
    v = D.VERSION, epoch = d.epoch, seq = d.seq, current = d.current, have = d.have or "", reset = d.reset or "",
    pages = pages,
  }
  if canvas then
    top.layout = "canvas"
    local c = d.cam
    if type(c) == "table" and num(c.x) and num(c.y) then
      top.cam = { x = c.x, y = c.y, scale = num(c.scale) and c.scale or 1 }
    end
  end
  local ok, out = pcall(json.encode, top)
  if not ok then return nil, "could not encode the index: " .. tostring(out) end
  local _, max = index_of(d)
  if #out > max then return nil, "the index would be too large" end
  return out
end

--- The document an index file describes (its pages not read yet), or nil
--- and a message.
function D.decode_index(text)
  if type(text) ~= "string" then return nil, "no index" end
  if #text > L.canvas_index_bytes then return nil, "the index is too large" end
  local v, err = json.decode(text)
  if not js.is_object(v) then return nil, "the index is not a JSON object" .. (err and (": " .. err) or "") end
  local epoch = js.get(v, "epoch")
  if type(epoch) ~= "string" or not epoch:match("^%d+$") or #epoch > 20 then return nil, "the index has no epoch" end
  local canvas = js.get(v, "layout") == "canvas"
  if not canvas and #text > L.index_bytes then return nil, "the index is too large" end
  local d = D.new(epoch, canvas and "canvas" or nil)
  local cap = canvas and L.cards or L.pages
  if canvas then
    local c = js.get(v, "cam")
    local x, y, s = field_of(c, "x"), field_of(c, "y"), field_of(c, "scale")
    if num(x) and num(y) then d.cam = { x = x, y = y, scale = num(s) and s or 1 } end
  end
  d.dirty = false
  local seq = js.get(v, "seq")
  d.seq = (num(seq) and seq >= 0 and seq < 1e9) and floor(seq) or 0
  d.have = short_string(js.get(v, "have"), L.id) or ""
  d.reset = short_string(js.get(v, "reset"), L.id) or ""
  local seen = {}
  for _, e in ipairs(list(js.get(v, "pages")) or {}) do
    if #d.pages >= cap then break end
    local id = short_string(field_of(e, "id"), L.id)
    local kind = field_of(e, "kind")
    local file = field_of(e, "file")
    if id and not seen[id] and KINDS[kind] and type(file) == "string" and file:match(FILE) then
      seen[id] = true
      d.pages[#d.pages + 1] = {
        id = id, kind = kind, file = file, text = "", done = kind == "blank", ink = {}, fields = {}, removed = {},
        pressed = {}, below = {}, loaded = false, dirty = false,
        answer = (kind == "claude" and field_of(e, "answer") == true) or nil,
        cont = short_string(field_of(e, "cont"), L.id),
      }
      if canvas then
        local b = {}
        for _, k in ipairs(BOX_KEYS) do b[k] = field_of(e, k) end
        b.from = field_of(e, "from")
        local size = field_of(e, "size")
        if size ~= nil then
          b.size = {}
          for _, k in ipairs(SIZE_KEYS) do b.size[k] = field_of(size, k) end
        end
        local entry = {}
        box_entry(entry, b)
        d.boxes[id] = entry
      end
      -- File numbers above seq would be written over by the next pages.
      local n = tonumber(file:match("%-(%d+)%.json$"))
      if n and n > d.seq and n < 1e9 then d.seq = n end
    end
  end
  local current = js.get(v, "current")
  d.current = num(current) and floor(current) or #d.pages
  if d.current < 1 or d.current > #d.pages then d.current = #d.pages end
  return d
end

-- ---------------------------------------------------------------------------
-- Loading and saving
-- ---------------------------------------------------------------------------

local function join(dir, name) return dir .. "/" .. name end

--- The document in `dir`: a new one when there is none, or when the index
--- cannot be read (then the index is kept as doc.json.bad). Returns the
--- document and a message about what went wrong, if anything. `layout`
--- "canvas": the canvas in `dir` (canvas.json).
function D.load(dir, fs, layout)
  local name, max = index_of(layout == "canvas" and { layout = "canvas" } or nil)
  local data, rerr = fs.read(join(dir, name), max)
  if not data then
    -- No index (a first start) gives no message; an index that cannot be read does.
    return D.new(nil, layout), rerr
  end
  local d, err = D.decode_index(data)
  if d and (d.layout == "canvas") == (layout == "canvas") then return d end
  if d then err = layout == "canvas" and "it is not a canvas" or "it is a canvas" end
  pcall(fs.rename, join(dir, name), join(dir, name .. ".bad"))
  return D.new(nil, layout), "the index was unreadable (" .. tostring(err) .. "), a new document starts"
end

--- Reads page `page`'s file into it, once. A file that cannot be read
--- leaves the page empty and returns a message.
function D.load_page(_, page, dir, fs)
  if page.loaded then return true end
  page.loaded = true
  local data, rerr = fs.read(join(dir, page.file), L.page_bytes)
  if not data then return false, rerr or "no page file" end
  local p, err = D.decode_page(data)
  if not p then return false, err end
  if p.id ~= nil and p.id ~= page.id then return false, "the page file belongs to another page" end
  page.text, page.done = p.text, p.done or page.kind == "blank"
  page.ink, page.fields, page.removed, page.pressed, page.state = p.ink, p.fields, p.removed, p.pressed, p.state
  page.below, page.selected = p.below, p.selected
  page.marks, page.rot_hint, page.answered = p.marks, p.rot_hint, p.answered
  return true
end

--- Writes every changed page and the index, and removes the files of
--- dropped pages. Returns true, or false and the first message.
function D.save(d, dir, fs)
  local first
  local function note(err)
    if err and not first then first = err end
  end
  pcall(fs.mkdir, dir)
  for _, page in ipairs(d.pages) do
    if page.dirty and page.loaded then
      local text, err = D.encode_page(page)
      if text then
        local ok, werr = fs.write(join(dir, page.file), text)
        if ok then page.dirty = false else note(werr or "could not write " .. page.file) end
      else
        note(err)
      end
    end
  end
  if d.dirty then
    local text, err = D.encode_index(d)
    if text then
      local ok, werr = fs.write(join(dir, (index_of(d))), text)
      if ok then d.dirty = false else note(werr or "could not write the index") end
    else
      note(err)
    end
  end
  if not d.dirty then
    for _, file in ipairs(d.trash) do pcall(fs.remove, join(dir, file)) end
    d.trash = {}
  end
  if first then return false, first end
  return true
end

-- ---------------------------------------------------------------------------
-- Archiving: a new document, the old one kept
-- ---------------------------------------------------------------------------

--- The archive folder's name for a document archived at `now` (seconds
--- since the epoch), in UTC: "20261212T150405Z".
function D.archive_name(now)
  return os.date("!%Y%m%dT%H%M%SZ", floor(tonumber(now) or os.time()))
end

local KEPT = { [D.INDEX] = true, [D.INDEX .. ".bad"] = true,
  [D.CANVAS_INDEX] = true, [D.CANVAS_INDEX .. ".bad"] = true }

--- Moves the document's files (the index first, then every page file: the
--- document's, dropped ones, and any other page file left in `dir`) into
--- dir/archive/<archive_name(now)>/, by renaming; nothing is deleted, and
--- archives are never removed. Returns a new, empty document that keeps
--- `have` and `reset`, and { name =, dir =, pages =, moved =, archives = }
--- (archives: how many the archive folder holds now). Returns nil and a
--- message, with every file left in place, when no archive folder can be
--- made or no file of a document with pages could be moved.
function D.archive(d, dir, fs, now)
  if type(fs.list) ~= "function" then return nil, "the file access cannot list folders" end
  local root = join(dir, D.ARCHIVE)
  pcall(fs.mkdir, dir)
  pcall(fs.mkdir, root)
  local okl, names = pcall(fs.list, root)
  if not okl or type(names) ~= "table" then return nil, "cannot read " .. root end
  local taken = {}
  for _, n in ipairs(names) do taken[n] = true end
  local base = D.archive_name(now)
  local name = base
  for i = 2, D.ARCHIVE_NAMES do
    if not taken[name] then break end
    name = base .. "-" .. i
  end
  if taken[name] then return nil, "too many archives named " .. base end
  local target = join(root, name)
  local okm, made, merr = pcall(fs.mkdir, target)
  if not okm or not made then return nil, "cannot make " .. target .. ": " .. tostring(okm and merr or made) end

  -- The index goes first: from then on the folder holds no document, so a
  -- crash half way starts a new one and leaves the rest for the next archive.
  local files, seen = {}, {}
  local function add(f)
    if type(f) == "string" and not seen[f] then
      seen[f] = true
      files[#files + 1] = f
    end
  end
  add((index_of(d)))
  for _, p in ipairs(d.pages) do add(p.file) end
  for _, f in ipairs(d.trash) do add(f) end
  local okd, here = pcall(fs.list, dir)
  for _, f in ipairs(okd and type(here) == "table" and here or {}) do
    if KEPT[f] or f:match(FILE) then add(f) end
  end
  local moved = 0
  for _, f in ipairs(files) do
    local ok, r = pcall(fs.rename, join(dir, f), join(target, f))
    if ok and r then moved = moved + 1 end
  end
  if moved == 0 and #d.pages > 0 then return nil, "could not move the document's files to " .. target end

  local fresh = D.new(floor(tonumber(now) or os.time()), d.layout)
  fresh.have, fresh.reset = d.have or "", d.reset or ""
  local okc, all = pcall(fs.list, root)
  return fresh, { name = name, dir = target, pages = #d.pages, moved = moved,
    archives = okc and type(all) == "table" and #all or 0 }
end

--- File access in memory, the same calls as D.fs(): it keeps the files only
--- while the app runs (for a folder that cannot be used, and for tests).
--- list() finds nothing.
function D.memory_fs()
  local files = {}
  return {
    read = function(path) return files[path] end,
    write = function(path, data) files[path] = data; return true end,
    remove = function(path) files[path] = nil; return true end,
    rename = function(a, b) files[b], files[a] = files[a], nil; return true end,
    mkdir = function() return true end,
    list = function() return {} end,
  }
end

-- ---------------------------------------------------------------------------
-- KOReader (host only below this line)
-- ---------------------------------------------------------------------------

--- The whole file at `path`, or nil when it is missing (no message), or
--- nil and why when it is larger than `max` bytes (optional).
function D.read_file(path, max)
  local f = io.open(path, "rb")
  if not f then return nil end
  local size = f:seek("end")
  if size and max and size > max then
    f:close()
    return nil, path .. " is too large"
  end
  f:seek("set")
  local data = f:read("*a")
  f:close()
  return data
end

--- File access with io, os and lfs. `write` goes to a temporary file that
--- is then renamed over the old one.
function D.fs()
  local okl, lfs = pcall(require, "libs/libkoreader-lfs")
  if not okl then okl, lfs = pcall(require, "lfs") end
  local fs = {}
  fs.read = D.read_file
  function fs.write(path, data)
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return nil, "cannot write " .. tmp .. ": " .. tostring(err) end
    local ok, werr = f:write(data)
    local closed = f:close()
    if not ok or not closed then
      os.remove(tmp)
      return nil, "writing " .. tmp .. " failed: " .. tostring(werr)
    end
    local renamed, rerr = os.rename(tmp, path)
    if not renamed then return nil, "cannot rename " .. tmp .. ": " .. tostring(rerr) end
    return true
  end
  function fs.remove(path) return os.remove(path) end
  function fs.rename(a, b) return os.rename(a, b) end
  function fs.mkdir(dir)
    if okl and lfs and lfs.attributes(dir, "mode") ~= "directory" then return lfs.mkdir(dir) end
    return true
  end
  if okl and lfs then
    function fs.list(dir)
      if lfs.attributes(dir, "mode") ~= "directory" then return {} end
      local out = {}
      for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then out[#out + 1] = name end
      end
      table.sort(out)
      return out
    end
  end
  return fs
end

--- KOReader's folder for the document.
function D.default_dir()
  local DataStorage = require("datastorage")
  return DataStorage:getDataDir() .. "/openui-doc"
end

local Store = {}
Store.__index = Store

--- Opens the document in opts.dir (default_dir()) and saves its changes:
--- opts.fs (default D.fs()), opts.busy() (true while a save should wait,
--- for example while the pen writes), opts.schedule / opts.unschedule
--- (default UIManager), opts.log(message), opts.layout ("canvas": a canvas,
--- see "A canvas" at the top).
function D.store(opts)
  opts = opts or {}
  local self = setmetatable({ opts = opts }, Store)
  self.dir = opts.dir or D.default_dir()
  self.fs = opts.fs or D.fs()
  if opts.schedule then
    self.schedule, self.unschedule = opts.schedule, opts.unschedule or function() end
  else
    local UIManager = require("ui/uimanager")
    self.schedule = function(s, fn) UIManager:scheduleIn(s, fn) end
    self.unschedule = function(fn) UIManager:unschedule(fn) end
  end
  self.clock = opts.clock or os.time
  local d, err = D.load(self.dir, self.fs, opts.layout)
  self.doc = d
  if err then self:log("document: " .. err) end
  self.save_fn = function() self:due() end
  return self
end

function Store:log(message)
  if self.opts.log then pcall(self.opts.log, message) end
end

--- Reads a page's file if it was not read yet.
function Store:page(page)
  if page and not page.loaded then
    local ok, err = D.load_page(self.doc, page, self.dir, self.fs)
    if not ok then self:log("page " .. tostring(page.id) .. ": " .. tostring(err)) end
  end
  return page
end

--- Marks `page` (and the index) changed and saves soon.
function Store:changed(page)
  if page then page.dirty = true end
  self.doc.dirty = true
  self.first = self.first or self.clock()
  self.unschedule(self.save_fn)
  self.schedule(D.SAVE_DELAY, self.save_fn)
end

function Store:due()
  local busy = self.opts.busy and self.opts.busy()
  if busy and self.first and self.clock() - self.first < D.SAVE_MAX_WAIT then
    self.schedule(D.SAVE_DELAY, self.save_fn)
    return
  end
  self:flush()
end

--- Saves the document, moves its files to the archive (D.archive) and
--- starts an empty one, saved at once: store.doc is the new document.
--- Returns the archive's info, or nil and a message (the document stays).
function Store:archive()
  self:flush()
  local ok, fresh, info = pcall(D.archive, self.doc, self.dir, self.fs, self.clock())
  if not ok then return nil, tostring(fresh) end
  if not fresh then return nil, info end
  self.doc = fresh
  local saved, err = D.save(fresh, self.dir, self.fs)
  if not saved then self:log("document: saving the new document failed: " .. tostring(err)) end
  return info
end

--- Saves now. `before` (opts.before) runs first, to put the page on show
--- into the document.
function Store:flush()
  self.unschedule(self.save_fn)
  self.first = nil
  if self.opts.before then
    local ok, err = pcall(self.opts.before)
    if not ok then self:log("document: before saving: " .. tostring(err)) end
  end
  local ok, saved, err = pcall(D.save, self.doc, self.dir, self.fs)
  if not ok then
    self:log("document: saving failed: " .. tostring(saved))
  elseif not saved then
    self:log("document: saving failed: " .. tostring(err))
  end
end

return D
