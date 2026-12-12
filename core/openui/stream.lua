-- openui.stream: parsing text that arrives a chunk at a time.
--
-- Spec (spec/language.md): 4 streaming (rule 1 statement completion, rule 2
-- the pending tail with implicit closing, rule 3 pending does not overwrite
-- completed, rule 4 reconciliation, rule 7 the host ends the stream and the
-- final redefinition wins), "streaming equals parsing".
--
-- Finished statements are parsed once and kept. On every chunk the prepared
-- text (fences, comments, trimming; spec 1.2) is recomputed, the scan for
-- statement ends continues from the last finished statement, and only the
-- open tail is closed and parsed again. A batch parse is a stream of one
-- chunk that ends at once, so the two cannot disagree on boundaries.
-- Each result also has `pending_ids`: the names of the statements that come
-- from the unfinished tail (empty once the stream ends).
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local lexer = require("openui.lexer")
local parser = require("openui.parser")
local program = require("openui.program")
local errors = require("openui.errors")

local stream = {}

local sub, find = string.sub, string.find

local Stream = {}
Stream.__index = Stream

--- Creates a streaming parser for a compiled library.
--- opts: limits (see openui.errors.LIMITS).
function stream.new(lib, opts)
  local self = setmetatable({ lib = lib, opts = opts or {} }, Stream)
  self.limits = errors.limits(self.opts.limits)
  self:reset()
  return self
end

--- Forgets everything: the next chunk starts a new stream.
function Stream:reset()
  self.buf = ""
  self.cleaned = ""
  self.completed_end = 0 -- bytes of `cleaned` that hold finished statements
  self.order = {}        -- finished statement names, first position kept
  self.by_id = {}        -- name -> finished statement (the last definition)
  self.cut_ids = {}       -- finished statements cut at the depth limit
  self.ended = false
  self.last = nil
end

local function add(order, by_id, st)
  if by_id[st.id] == nil then order[#order + 1] = st.id end
  by_id[st.id] = st
end

function Stream:_parse_opts()
  return { max_depth = self.limits.max_depth, number_to_string = js.number_to_string }
end

-- Parses one finished statement range and keeps its statements.
function Stream:_complete(text, cut_ids)
  local t = js.trim(text)
  if t == "" then return end
  local sts, cut = parser.parse_statements(t, self:_parse_opts())
  for i = 1, #sts do add(self.order, self.by_id, sts[i]) end
  if cut then
    for i = 1, #cut do cut_ids[#cut_ids + 1] = cut[i] end
  end
end

--- A `$name` at the very end of the raw text may still be growing (`$d` of
--- `$dishes`): it is not auto-declared until the stream ends or the name
--- appears in full earlier in the pending text.
local function partial_name(buf, pending)
  local tail = buf:match("%$[A-Za-z0-9_]+$")
  if not tail then return nil end
  if sub(pending, -#tail) ~= tail then return nil end
  local before = sub(pending, 1, #pending - #tail)
  local pos = 1
  while true do
    local s, e = find(before, tail, pos, true)
    if not s then return tail end
    local nb = before:byte(e + 1)
    local is_word = nb and ((nb >= 48 and nb <= 57) or (nb >= 65 and nb <= 90)
      or (nb >= 97 and nb <= 122) or nb == 95)
    if not is_word then return nil end
    pos = s + 1
  end
end

function Stream:_result(final)
  local nxt = lexer.prepare(self.buf)
  local done_end = self.completed_end
  if done_end > 0 and sub(nxt, 1, done_end) ~= sub(self.cleaned, 1, done_end) then
    -- Reconciliation (spec 4 rule 4): earlier text changed, start again.
    self.completed_end = 0
    self.order = {}
    self.by_id = {}
    self.cut_ids = {}
  end
  self.cleaned = nxt
  local ranges, pending_start = parser.scan_statements(nxt, self.completed_end + 1)
  for i = 1, #ranges do
    local r = ranges[i]
    self:_complete(sub(nxt, r[1], r[2] - 1), self.cut_ids)
    self.completed_end = r[2]
  end

  local order, by_id = {}, {}
  for i = 1, #self.order do
    local id = self.order[i]
    order[i] = id
    by_id[id] = self.by_id[id]
  end
  local pending = js.trim(sub(nxt, pending_start))
  local incomplete = false
  local pending_set = {}
  local pending_ids = {}
  local cut_ids = {}
  for i = 1, #self.cut_ids do cut_ids[i] = self.cut_ids[i] end
  if pending ~= "" then
    local closed
    closed, incomplete = parser.auto_close(pending)
    local sts, cut = parser.parse_statements(closed, self:_parse_opts())
    for i = 1, #sts do
      local st = sts[i]
      -- Spec 4 rule 3; at stream end the final redefinition wins (rule 7).
      if not (incomplete and not final and self.by_id[st.id] ~= nil) then
        if by_id[st.id] == nil then order[#order + 1] = st.id end
        by_id[st.id] = st
        pending_set[st] = true
        if not final then pending_ids[st.id] = true end
      end
    end
    if cut then
      for i = 1, #cut do cut_ids[#cut_ids + 1] = cut[i] end
    end
  end

  local statements = {}
  for i = 1, #order do statements[i] = by_id[order[i]] end
  local partial_ref = nil
  if not final and pending ~= "" then
    local name = partial_name(self.buf, pending)
    if name then partial_ref = { name = name, stmts = pending_set } end
  end
  local result = program.build(statements, self.lib, {
    incomplete = incomplete, limits = self.limits, partial_ref = partial_ref, streaming = not final,
  })
  for i = 1, #cut_ids do
    errors.push(result.errors, self.limits, "x-limit-exceeded", {
      statementId = cut_ids[i], limit = "max_depth",
    })
  end
  if final and #statements == 0 and nxt ~= "" then
    errors.push(result.errors, self.limits, "parse-failed", {})
  end
  result.text = nxt
  result.pending_ids = pending_ids
  return result
end

local function failed(err, limits)
  local e = errors.new("parse-exception", { detail = tostring(err) })
  return {
    errors = { e }, unresolved = {}, orphans = {}, incomplete = false,
    state = js.object(), queries = {}, mutations = {}, query_map = {}, mutation_map = {},
    statements = {}, lib = nil, limits = limits,
  }
end

--- Adds a chunk and returns the program as it stands (a valid render after
--- every chunk, spec 4). Errors are meant for display only at stream end.
function Stream:push(chunk)
  if self.ended then self:reset() end
  if type(chunk) ~= "string" then chunk = "" end
  self.buf = self.buf .. chunk
  local ok, res = pcall(self._result, self, false)
  if not ok then res = failed(res, self.limits) end
  res.lib = res.lib or self.lib
  self.last = res
  return res
end

--- Ends the stream (spec 4 rule 7) and returns the final program, which
--- equals a batch parse of the whole text.
function Stream:finish()
  local ok, res = pcall(self._result, self, true)
  if not ok then res = failed(res, self.limits) end
  res.lib = res.lib or self.lib
  self.ended = true
  self.last = res
  return res
end

--- Parses complete text at once: a stream of one chunk that ends.
function stream.parse(text, lib, opts)
  local s = stream.new(lib, opts)
  s.buf = type(text) == "string" and text or ""
  return s:finish()
end

return stream
