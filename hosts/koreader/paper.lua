--[[
How the paper app's paper answers the user's writing, as pure
functions the paper app drives (hosts/koreader/asker.lua, paper_app.lua):

    local paper = require("koreader.paper")

    local a = paper.auto{ pause = 1.5, sign = 0.3, trigger = "underline" }
                         -- one per page on show; trigger "pause" (the default)
                         -- or "underline" (see "Answer when I")
    a:wrote(underline)   -- new free ink was kept (underline: it underlines the
                         -- writing, eink.pen underline); "cancel" when an ask
                         -- is on its way and no answer text came yet
    local act, sign = a:step(now, seen, busy)
                         -- act "ask": ask about the page now; sign: show
                         -- the reading sign (the pen scribble where the
                         -- answer will go)
    a:started()          -- the answer started (first text, or an agent took it)
    a:failed()           -- the ask failed before any answer
    a:active()           -- the host should keep calling step()

    paper.answer_top(ink_bottom, content_bottom, gap)  -- where an answer goes
    paper.space_left(top, bottom, line_height)          -- { px =, lines = }

    local live = paper.live(base)         -- an edit of program `base`, streaming
    local text = live:text(patch_so_far)  -- the program to show meanwhile

    paper.root_items(text)                -- the root's children as source
    paper.split(text, k, names)           -- two programs: children 1..k-1 and
                                          -- a "continued" note, then a note and
                                          -- children k..n
    paper.split_index(bottoms, limit, n)  -- the first child that does not fit
    paper.move_paths(list, k, key)        -- paths of the parts that moved

Auto-answer (paper.auto). The user writes on the page; when the pen has
left the screen (no pen frame at all, hovering included) for `pause`
seconds, the page is asked about, as the Ask control did. `seen` is the time
of the last pen frame (hosts/koreader/pen.lua, Pen:lastSeen), `now` the same
clock. Only new free ink counts (handwriting in a form's field never does:
the field's own press sends it): each wrote() is one revision, and a page is
asked about only when it has a revision newer than the last ask, its own or
a press's (covered(): the press sent the page with that writing). If the
user writes again before the answer's first text, the ask is cancelled
(wrote() says "cancel"; the host drops the request and the bridge stops
Claude) and asked again after the next pause. While an answer is on its way
or drawn (`busy`), nothing is asked; new writing waits for the next pause
after it. The reading sign shows `sign` seconds after the pen left, while a
page is about to be asked or the question is on its way, so the paper reacts
at once.

Answer when I (opts.trigger, the setting koreader.settings answerWhen).
With "pause" (the default here) the page is asked about as above. With
"underline", pauses never ask: the user writes as long as they like, and
only an underline (wrote(true): the host found that the new ink underlines
the writing above it) makes the page pending; it is asked about at the next
step() that is not busy (the pen up), without waiting for a pause, with all
the writing so far. More writing while that ask is on its way does not
cancel it; a new underline before the answer's first text does (wrote(true)
says "cancel") and asks again, with the newer writing. Writing during or
after an answer waits for the next underline; covered() and failed() work as
in pause mode.

Space left (answer_top, space_left). An answer appended to a page starts
below the user's lowest free ink (a gap below it) and below what the page
already holds; the room from there to the bottom of the page area, in
pixels and in lines of prose at the page's type size, goes to the bridge
with the ask, so Claude writes an answer that fits.

Live edit (paper.live). OpenUI merges an edit-mode patch only once it is
whole (spec 7). While the patch streams, the page shows a provisional
program: the page's program merged with the patch's complete statements
(openui.merge), then the statement still being written when its name is
new (merge would append it there too). The session reads it as a stream,
so names not written yet are `awaiting` (the layout keeps their place with
a pencil underdrawing) and the last statement shows line by line. When no
new statement is open, LIVE_TAIL ends the text so that every statement
before it counts as complete. The whole patch is then merged as the spec
says; that merge is what the page keeps.

Overflow (split). An answer that does not fit the page is not cut off: the
root container's children are split at the first one that does not fit
(split_index), and the rest move to a continuation page. Both programs are
the page's program with `root` re-declared and merged (openui.merge), so
each keeps the statements its children need, state statements included, and
drops the rest. The first ends with a small "continued on next page" note,
the second starts with "continued". root_items reads the root's children
from its source, so inline children move as written; a root whose children
cannot be read that way (not one array literal, or not matching the tree)
is not split. move_paths moves saved paths (removed parts, field ink,
pressed buttons) with their children.

Pure Lua: no host calls, no globals.
]]

local openui = require("openui")
local lexer = require("openui.lexer")
local parser = require("openui.parser")

local floor, max = math.floor, math.max
local byte, sub, find = string.byte, string.sub, string.find

local P = {}

P.PAUSE = 1.5            -- s without any pen frame before the page is asked about
P.SIGN = 0.3             -- s without any pen frame before the reading sign shows
P.TRIGGERS = { pause = true, underline = true } -- what asks about new writing (see "Answer when I")
P.TRIGGER = "pause"      -- without opts.trigger, as before the setting
P.LIVE_TAIL = "__openui_live_tail = 0" -- ends a provisional program (see "Live edit")
P.MORE = "continued on next page"      -- the note at the bottom of a page that continues
P.CONTINUED = "continued"              -- the note at the top of a continuation page
P.MORE_NAME = "continued_below"        -- statement names of the two notes
P.CONTINUED_NAME = "continued_above"
P.MAX_ITEMS = 500                      -- root children read by root_items

-- ---------------------------------------------------------------------------
-- Auto-answer
-- ---------------------------------------------------------------------------

local Auto = {}
Auto.__index = Auto

function P.auto(opts)
  opts = opts or {}
  local trigger = P.TRIGGERS[opts.trigger] and opts.trigger or P.TRIGGER
  -- due: the revision of the last underline (trigger "underline").
  return setmetatable({ pause = opts.pause or P.PAUSE, sign_after = opts.sign or P.SIGN, trigger = trigger, rev = 0,
    asked = 0, due = 0, asking = nil, sign = false }, Auto)
end

--- New free ink was kept on the page; `underline`: it underlines the
--- writing above it (only trigger "underline" reads it). Returns "cancel"
--- when an ask is on its way and no answer text came yet, and this ink asks
--- again (any writing with "pause", an underline with "underline"): the host
--- drops it, and the page is asked again.
function Auto:wrote(underline)
  self.rev = self.rev + 1
  local asks = self.trigger == "pause" or underline == true
  if underline == true then self.due = self.rev end
  if asks and self.asking and not self.asking.started then
    self.asking = nil
    return "cancel"
  end
  return nil
end

--- True while the page has writing it was not asked about (with trigger
--- "underline": an underline it was not asked about).
function Auto:pending()
  if self.trigger == "underline" then return self.due > self.asked end
  return self.rev > self.asked
end

--- The answer started: Claude writes, or an agent took the ask.
function Auto:started()
  if self.asking then self.asking.started = true end
end

--- The ask failed before any answer. The same writing is not asked about
--- again by itself; new writing is.
function Auto:failed() self.asking = nil end

--- The page went to Claude another way (a press on it, with its picture):
--- the writing so far went with that ask and is not asked about by itself;
--- newer writing is.
function Auto:covered() self.asked = self.rev end

--- The answer is whole (or the host gave up on it). step() also ends a
--- started ask by itself once the host is no longer busy with it.
function Auto:done() self.asking = nil end

--- Whether the host should keep calling step().
function Auto:active()
  return self:pending() or (self.asking ~= nil and not self.asking.started)
end

--- One look at the clock. `seen`: the time of the last pen frame, or nil;
--- `busy`: the pen is down, or an answer is on its way or being drawn.
--- Returns "ask" or nil, and whether the reading sign shows.
function Auto:step(now, seen, busy)
  local quiet = seen and (now - seen) or math.huge
  local act
  -- A started answer that the host no longer draws is whole: writing after
  -- it is asked about after the next pause.
  if self.asking and self.asking.started and not busy then self.asking = nil end
  if self.asking then
    self.sign = not self.asking.started
  elseif self:pending() and not busy and (self.trigger == "underline" or quiet >= self.sign_after) then
    self.sign = true
    if self.trigger == "underline" or quiet >= self.pause then
      act = "ask"
      self.asked = self.rev
      self.asking = { rev = self.rev, started = false }
    end
  else
    self.sign = false
  end
  return act, self.sign
end

-- ---------------------------------------------------------------------------
-- Space left
-- ---------------------------------------------------------------------------

--- Where an answer appended to the page starts: `gap` below the user's
--- lowest free ink and below the page's content (either may be nil).
function P.answer_top(ink_bottom, content_bottom, gap)
  gap = gap or 0
  local top
  if ink_bottom then top = ink_bottom + gap end
  if content_bottom then top = top and max(top, content_bottom + gap) or (content_bottom + gap) end
  return top
end

--- The room from `top` down to `bottom`: { px =, lines = } (lines of
--- `line_height` pixels; both whole numbers, never below 0).
function P.space_left(top, bottom, line_height)
  local px = (type(top) == "number" and type(bottom) == "number") and max(0, floor(bottom - top)) or 0
  local lines = (type(line_height) == "number" and line_height > 0) and floor(px / line_height) or 0
  return { px = px, lines = lines }
end

-- ---------------------------------------------------------------------------
-- Live edit
-- ---------------------------------------------------------------------------

--- The statement names of program text, as a set (top-level `name =` lines).
local function names_of(text)
  local set = {}
  for line in ("\n" .. text):gmatch("\n([^\n]*)") do
    local name = line:match("^%s*([%$%a_][%w_]*)%s*=")
    if name and not line:match("^%s*[%$%a_][%w_]*%s*==") then set[name] = true end
  end
  return set
end

local Live = {}
Live.__index = Live

--- A live edit of program `base` (the page's text, "" for a blank page).
function P.live(base)
  return setmetatable({ base = type(base) == "string" and base or "", complete = nil, merged = nil, names = nil },
    Live)
end

--- The patch so far split into its complete statements and the open tail.
function P.patch_parts(patch)
  local prepared = lexer.prepare(type(patch) == "string" and patch or "")
  local ranges, pending = parser.scan_statements(prepared, 1)
  local last = ranges[#ranges]
  local complete = last and sub(prepared, 1, last[2] - 1) or ""
  return complete, sub(prepared, pending)
end

--- The provisional program for the patch so far (see "Live edit").
function Live:text(patch)
  local complete, open = P.patch_parts(patch)
  if complete ~= self.complete then
    self.complete = complete
    self.merged = complete == "" and self.base or openui.merge(self.base, complete)
    self.names = names_of(self.merged)
  end
  local merged = self.merged
  local name = open:match("^%s*([%$%a_][%w_]*)%s*=")
  local out = merged
  if name and not self.names[name] then
    out = (merged ~= "" and (merged .. "\n") or "") .. open
  elseif merged ~= "" then
    out = merged .. "\n" .. P.LIVE_TAIL
  end
  return out
end

--- The whole patch merged into the page's program (spec 7): what the page keeps.
function Live:final(patch) return openui.merge(self.base, patch) end

-- ---------------------------------------------------------------------------
-- Overflow
-- ---------------------------------------------------------------------------

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

--- The last `root = ...` statement of `text` (prepared), or nil.
local function root_statement(text)
  local prepared = lexer.prepare(text)
  local ranges, pending = parser.scan_statements(prepared, 1)
  local found
  local function look(a, b)
    local raw = sub(prepared, a, b)
    if raw:match("^%s*root%s*=") then found = trim(raw) end
  end
  for _, r in ipairs(ranges) do look(r[1], r[2] - 1) end
  look(pending, #prepared)
  return found
end

--- The root's children as written: { head = "root = Card([", items = { "a",
--- 'TextContent("x")', ... }, tail = "])" }, or nil and a reason. Only a root
--- whose first argument is one array literal is read.
function P.root_items(text)
  if type(text) ~= "string" then return nil, "no text" end
  local raw = root_statement(text)
  if not raw then return nil, "no root statement" end
  local _, open_at = find(raw, "^root%s*=%s*[%a_][%w_]*%s*%(%s*%[")
  if not open_at then return nil, "the root's first argument is not an array" end
  local items, depth, start, i, n = {}, 0, open_at + 1, open_at + 1, #raw
  local close_at
  while i <= n do
    local c = byte(raw, i)
    if c == 34 or c == 39 then
      -- A string: skip to its end (backslash escapes).
      local j = i + 1
      while j <= n do
        local d = byte(raw, j)
        if d == 92 then j = j + 2 elseif d == c then break else j = j + 1 end
      end
      i = j + 1
    else
      if c == 40 or c == 91 or c == 123 then
        depth = depth + 1
      elseif c == 41 or c == 93 or c == 125 then
        if depth == 0 then
          if c ~= 93 then return nil, "unbalanced root" end
          close_at = i
          break
        end
        depth = depth - 1
      elseif c == 44 and depth == 0 then
        items[#items + 1] = trim(sub(raw, start, i - 1))
        start = i + 1
        if #items > P.MAX_ITEMS then return nil, "too many children" end
      end
      i = i + 1
    end
  end
  if not close_at then return nil, "the root's array is not closed" end
  local last = trim(sub(raw, start, close_at - 1))
  if last ~= "" then items[#items + 1] = last end
  for _, it in ipairs(items) do
    if it == "" then return nil, "an empty child" end
  end
  return { head = sub(raw, 1, open_at), items = items, tail = sub(raw, close_at) }
end

--- A statement name not used in `text`, from `base`.
local function free_name(text, base)
  local used = names_of(text)
  if not used[base] then return base end
  for i = 2, 99 do
    if not used[base .. i] then return base .. i end
  end
  return nil
end

local function quote(s) return '"' .. s:gsub('[\\"]', "\\%0") .. '"' end

--- Splits program `text` at root child `k` (1-based; k = 1 moves them all).
--- `names` (optional): the statement name of each root child in the tree,
--- or false for an inline child, to check that the source and the tree
--- agree. Returns the first page's program and the continuation's, or nil
--- and a reason.
function P.split(text, k, names)
  local r, why = P.root_items(text)
  if not r then return nil, why end
  local n = #r.items
  if type(k) ~= "number" or k < 1 or k > n then return nil, "nothing to move" end
  if names then
    if #names ~= n then return nil, "the tree and the source disagree" end
    for i, name in ipairs(names) do
      if name and r.items[i] ~= name then return nil, "the tree and the source disagree" end
    end
  end
  local more = free_name(text, P.MORE_NAME)
  local cont = free_name(text, P.CONTINUED_NAME)
  if not more or not cont then return nil, "no free name for the notes" end
  local first, second = {}, { cont }
  for i = 1, k - 1 do first[#first + 1] = r.items[i] end
  first[#first + 1] = more
  for i = k, n do second[#second + 1] = r.items[i] end
  local a = openui.merge(text, r.head .. table.concat(first, ", ") .. r.tail .. "\n"
    .. more .. " = TextContent(" .. quote(P.MORE) .. ', "small")')
  local b = openui.merge(text, r.head .. table.concat(second, ", ") .. r.tail .. "\n"
    .. cont .. " = TextContent(" .. quote(P.CONTINUED) .. ', "small")')
  return a, b
end

--- The first child (1-based) whose bottom is below `limit`, or nil when all
--- fit. `bottoms[i]` is child i's lowest y (nil: not drawn, it fits); `n`
--- the number of children (default #bottoms).
function P.split_index(bottoms, limit, n)
  for i = 1, n or #bottoms do
    local b = bottoms[i]
    if type(b) == "number" and b > limit then return i end
  end
  return nil
end

--- Splits saved entries by root child: those under children 1..k-1 stay,
--- those under k..n move to the continuation page (after its note, so child
--- i becomes i - k + 2). `key`: the field holding the path, or nil when the
--- entries are paths. Returns the kept list and the moved list.
function P.move_paths(list, k, key)
  local kept, moved = {}, {}
  for _, e in ipairs(type(list) == "table" and list or {}) do
    local path = key and type(e) == "table" and e[key] or e
    local head, rest = tostring(path):match("^(%d+)(.*)$")
    local i = tonumber(head)
    if not i or i < k then
      kept[#kept + 1] = e
    else
      local np = tostring(i - k + 2) .. rest
      if key then
        local c = {}
        for f, v in pairs(e) do c[f] = v end
        c[key] = np
        moved[#moved + 1] = c
      else
        moved[#moved + 1] = np
      end
    end
  end
  return kept, moved
end

return P
