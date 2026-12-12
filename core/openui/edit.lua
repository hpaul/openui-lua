-- openui.edit: merging an edit-mode patch into a program.
--
-- Spec (spec/language.md): 7 incremental editing. Patch statements replace
-- statements of the same name in place, new names are appended, a top-level
-- `name = null` deletes, the last definition of a name wins, and after
-- merging the value statements `root` cannot reach are removed (unless there
-- is no `root`). Both texts are read with the parser's own preparation (1.2)
-- and statement boundaries (1.4), so a fenced patch merges only its fence.
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local lexer = require("openui.lexer")
local parser = require("openui.parser")
local errors = require("openui.errors")

local edit = {}

local sub = string.sub

--- Statements of a text with their source: {id, kind, expr, raw}.
local function read_statements(text)
  local prepared = lexer.prepare(text)
  local out = {}
  local opts = { max_depth = errors.LIMITS.max_depth, number_to_string = js.number_to_string }
  local ranges, pending = parser.scan_statements(prepared, 1)
  local pieces = {}
  for i = 1, #ranges do pieces[#pieces + 1] = sub(prepared, ranges[i][1], ranges[i][2] - 1) end
  pieces[#pieces + 1] = sub(prepared, pending)
  for p = 1, #pieces do
    local piece = pieces[p]
    local sts = parser.parse_statements(piece, opts)
    for i = 1, #sts do
      local st = sts[i]
      local stop = st.stop or (#piece + 1)
      st.raw = (sub(piece, st.start, stop - 1):gsub("%s+$", ""))
      out[#out + 1] = st
    end
  end
  return out
end

local function refs_of(expr)
  local names = {}
  parser.walk(expr, function(n)
    if n.k == "Ref" then names[#names + 1] = n.n end
  end)
  return names
end

--- Merges `patch` into `existing` and returns the merged program text.
function edit.merge(existing, patch)
  local old = read_statements(type(existing) == "string" and existing or "")
  local new = read_statements(type(patch) == "string" and patch or "")
  if #old == 0 then
    local raws = {}
    for i = 1, #new do raws[i] = new[i].raw end
    return table.concat(raws, "\n")
  end
  if #new == 0 then return existing end

  local order, by_id = {}, {}
  for i = 1, #old do
    local st = old[i]
    if by_id[st.id] == nil then order[#order + 1] = st.id end
    by_id[st.id] = st
  end
  for i = 1, #new do
    local st = new[i]
    if st.expr.k == "Null" then
      if by_id[st.id] ~= nil then
        by_id[st.id] = nil
        for j = 1, #order do
          if order[j] == st.id then table.remove(order, j); break end
        end
      end
    else
      if by_id[st.id] == nil then order[#order + 1] = st.id end
      by_id[st.id] = st
    end
  end

  -- Remove what `root` cannot reach (spec 7, same reachability as orphans):
  -- reachability starts at `root` and at every state, query and mutation
  -- statement; only value statements are ever removed.
  if by_id.root then
    local reached, queue = {}, {}
    for i = 1, #order do
      local st = by_id[order[i]]
      if st.id == "root" or st.kind ~= "value" then
        reached[st.id] = true
        queue[#queue + 1] = st.id
      end
    end
    while #queue > 0 do
      local id = table.remove(queue)
      local st = by_id[id]
      if st then
        for _, name in ipairs(refs_of(st.expr)) do
          if not reached[name] and by_id[name] then
            reached[name] = true
            queue[#queue + 1] = name
          end
        end
      end
    end
    local kept = {}
    for i = 1, #order do
      if reached[order[i]] then kept[#kept + 1] = order[i] end
    end
    order = kept
  end

  local raws = {}
  for i = 1, #order do raws[i] = by_id[order[i]].raw end
  return table.concat(raws, "\n")
end

return edit
