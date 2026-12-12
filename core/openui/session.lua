-- openui.session: the public host interface. A session owns one rendered
-- program: its text, its state store, its query and mutation results, and a
-- tree of long-lived nodes. It never draws; every call returns a changeset
-- that says which nodes to draw again.
--
-- Spec (spec/language.md): 4 streaming (a valid render after every chunk),
-- 5.1 the store and what is reactive, 5.2 two-way binding, 5.3 form state,
-- 6.1 query lifecycle, 6.2 mutation lifecycle, 6.3 actions and host events,
-- 6.4 tool resolution, 8 errors (shown when the stream ends).
--
-- Creating a session:
--   local s = openui.session{
--     library   = lib,            -- openui.library(...)
--     functions = { Name = function(args) return value end },
--     tools     = { name = function(args, done) ... end },
--     on_action = function(event) end,     -- conversation, URL, custom actions
--     on_state  = function(snapshot) end,  -- after a user or action write
--     on_error  = function(errors) end,    -- error list changed (not while streaming)
--     on_changes = function(changes) end,  -- changes from a late tool result
--     state     = saved_snapshot,          -- optional, from s:state()
--     forms     = { Form = "name" },       -- form components and their name prop
--     fields    = { Input = { prop = "value", name = "name", component_type = "input" } },
--     limits    = { ... },                 -- openui.errors.LIMITS overrides
--   }
--
-- Feeding text (each returns a changeset):
--   s:update(text, is_streaming)  the whole text so far; text that extends the
--                                 last text is parsed as a delta
--   s:push(chunk)                 append a chunk while streaming
--   s:finish()                    end the stream: queries run, errors report
--
-- Input (each returns a changeset):
--   s:press(id [, prop])   run the action in a node's `action` prop (or `prop`);
--                          ignored while streaming
--   s:write(id, value)     a user edit of a field node: writes its binding,
--                          or its form field
--   s:refetch(name)        run a query again
--
-- Reading:
--   s:root(), s:node(id)   nodes (below)
--   s:field(id)            { value, error, name, form, component_type }
--   s:validate(form)       ok, { name = message } for the fields of a form
--   s:state()              snapshot of the store (an ordered openui.js object)
--   s:errors()             current errors (parser, runtime, query)
--   s:take_changes()       changes collected from late tool results when no
--                          on_changes callback is set
--
-- A node is a long-lived table:
--   { id, type, props, prop_keys, children, parent, rev, pending, form,
--     statement, value, field }
-- `props` maps each prop name to its evaluated value; a child component
-- appears as its node table. `prop_keys` keeps the prop order. `children`
-- lists the direct child nodes in order. `rev` is the session revision of
-- the node's last content change. `pending` is true while the node comes from
-- the statement still being streamed. `form` is the name of the nearest
-- enclosing form. `statement` is the name of the statement the node was
-- written as (`send = Button(...)` gives "send"), nil for inline components.
-- Fields also carry `value` (their current value) and `field`
-- (their field description). Treat nodes as read-only.
--
-- A changeset is { rev, added = {ids}, removed = {ids}, changed = {ids},
-- stable }: `added` lists parents before children; `changed` holds only nodes
-- whose evaluated content differs from before (a content-equality gate);
-- `stable` is false while streaming.
--
-- How changes stay precise: a node is identified by its parent, its statement
-- name (or its prop and index path when it has none) and its type. A node that
-- comes from a statement is a unit: it is evaluated on its own and records the
-- state keys and query results it read. A write to a key evaluates again only
-- the units that read that key. Components built inside a computed expression
-- belong to the unit whose expression built them.
--
-- Tools: `tools[name](args, done)`. Return the result for a synchronous tool,
-- or return nil and call `done(err, result)` later; `err` non-nil is a
-- failure. A tool that raises fails. Results may be openui.js values or plain
-- Lua tables (converted).
-- Pure module: no I/O, no globals, no host calls except the callbacks above.

local js = require("openui.js")
local stream = require("openui.stream")
local evaluate = require("openui.evaluate")
local state = require("openui.state")
local errors = require("openui.errors")

local session = {}

local null = js.null
local EMPTY = {}
local MAX_ROUNDS = 32 -- refresh rounds in one batch (synchronous results can chain)
local MAX_VALUE_DEPTH = 200

local NODE = { __name = "openui.node" }
session.NODE = NODE

local Session = {}
Session.__index = Session

local function nn(v)
  if v == nil then return null end
  return v
end

local function node_ref(t)
  if getmetatable(t) == NODE then return "#" .. t.id end
  return nil
end

--- Converts a tool result or a host value to an openui.js value.
local function to_js(v, depth)
  depth = depth or 0
  local t = type(v)
  if t == "number" then return js.num(v) end
  if t ~= "table" or v == null or depth > 100 then
    if v == nil then return null end
    if t == "string" or t == "boolean" or v == null then return v end
    return null
  end
  if getmetatable(v) ~= nil then return v end
  if v[1] ~= nil then
    local out = js.array()
    for i = 1, #v do out[i] = to_js(v[i], depth + 1) end
    return out
  end
  local keys = {}
  for k in pairs(v) do if type(k) == "string" then keys[#keys + 1] = k end end
  table.sort(keys)
  local o = js.object()
  for i = 1, #keys do js.set(o, keys[i], to_js(v[keys[i]], depth + 1)) end
  return o
end
session.to_js = to_js

-- ---------------------------------------------------------------------------
-- Creating a session
-- ---------------------------------------------------------------------------

--- Form components and the prop that names the form: `Form` with a `name`
--- prop, when the library has one.
local function default_forms(lib)
  local out = {}
  local comp = lib and lib.components.Form
  if comp then
    for _, p in ipairs(comp.params) do
      if p.name == "name" then out.Form = "name" end
    end
  end
  return out
end

--- Field components: every component with a bindable prop and a `name` prop.
--- Its componentType is its name in lower case (`Input` -> "input").
local function default_fields(lib)
  local out = {}
  if not lib then return out end
  for name, comp in pairs(lib.components) do
    local prop, has_name = nil, false
    for _, p in ipairs(comp.params) do
      if p.name == "name" then has_name = true end
      if prop == nil and comp.bindable[p.name] then prop = p.name end
    end
    if prop and has_name then
      out[name] = { prop = prop, name = "name", component_type = string.lower(name) }
    end
  end
  return out
end

function session.new(opts)
  opts = opts or {}
  local self = setmetatable({
    lib = opts.library,
    functions = opts.functions or {},
    tools = opts.tools or {},
    on_action = opts.on_action,
    on_state = opts.on_state,
    on_error = opts.on_error,
    on_changes = opts.on_changes,
    limits = errors.limits(opts.limits),
    forms = opts.forms or default_forms(opts.library),
    fields = opts.fields or default_fields(opts.library),
    store = state.store(),
    text = "",
    streaming = false,
    parser = nil,
    program = nil,
    pending_ids = {},
    nodes = {},
    root_node = nil,
    next_id = 0,
    rev = 0,
    pass = 0,
    depth = 0,
    readers = {},      -- store key or "@ref:name" -> set of unit nodes
    dirty = {},        -- keys written since the last refresh
    need_full = false, -- the program changed: evaluate every unit
    queries = {},      -- query statement name -> query state
    mutations = {},    -- mutation statement name -> { status, data, error }
    tool_errors = {},  -- statement name -> error object
    action_errors = {},
    last_error_sig = nil,
    state_touched = false,
    stats = { units = 0, passes = 0 },
  }, Session)
  self:_clear_changes()
  self.ctx = {
    lib = self.lib,
    functions = self.functions,
    limits = self.limits,
    get_state = function(name) return self:_get_state(name) end,
    resolve_ref = function(name) return self:_resolve_ref(name) end,
    report = function(code, msg) self:_report_runtime(code, msg) end,
  }
  -- Persisted state wins over defaults (spec 5.1); form state is restored as is.
  local saved = opts.state
  if saved ~= nil then
    saved = to_js(saved)
    if js.is_object(saved) then
      for _, k in ipairs(saved.keys) do self.store:set(k, saved.vals[k]) end
    end
  end
  return self
end

-- ---------------------------------------------------------------------------
-- Changesets
-- ---------------------------------------------------------------------------

function Session:_clear_changes()
  self.acc = { added = {}, changed = {}, removed = {}, aset = {}, cset = {}, rset = {} }
end

function Session:_note_added(node)
  local acc = self.acc
  acc.aset[node.id] = true
  acc.added[#acc.added + 1] = node.id
end

function Session:_note_changed(node)
  local acc = self.acc
  if acc.aset[node.id] or acc.cset[node.id] then return end
  acc.cset[node.id] = true
  acc.changed[#acc.changed + 1] = node.id
end

function Session:_note_removed(node)
  local acc = self.acc
  acc.cset[node.id] = nil
  if acc.aset[node.id] then
    acc.aset[node.id] = nil -- added and removed in one batch: the host never saw it
    return
  end
  acc.rset[node.id] = true
  acc.removed[#acc.removed + 1] = node.id
end

local function keep(list, set)
  local out = {}
  for i = 1, #list do
    if set[list[i]] then out[#out + 1] = list[i] end
  end
  return out
end

--- The changes collected since the last call, as a changeset.
function Session:take_changes()
  local acc = self.acc
  self:_clear_changes()
  return {
    rev = self.rev,
    added = keep(acc.added, acc.aset),
    removed = keep(acc.removed, acc.rset),
    changed = keep(acc.changed, acc.cset),
    stable = not self.streaming,
  }
end

-- ---------------------------------------------------------------------------
-- Batches: every trigger runs inside one, and only the outermost refreshes
-- ---------------------------------------------------------------------------

function Session:_fresh_budget()
  self.ctx.budget = { steps = 0, max_steps = self.limits.max_steps, max_each = self.limits.max_each }
end

function Session:_batch(fn)
  if self.depth == 0 then
    self.rev = self.rev + 1
    self:_fresh_budget()
  end
  self.depth = self.depth + 1
  local ok, err = pcall(fn)
  if not ok then self:_internal_error(err) end
  if self.depth == 1 then
    local ok2, err2 = pcall(self._settle, self)
    if not ok2 then self:_internal_error(err2) end
  end
  self.depth = self.depth - 1
  return self.depth == 0
end

--- A call from the host: returns the changeset.
function Session:_host(fn)
  self:_batch(fn)
  if self.depth > 0 then return self:_empty() end
  return self:take_changes()
end

--- A late tool result: delivers the changes to on_changes, or keeps them for
--- the next call.
function Session:_async(fn)
  if self:_batch(fn) and self.on_changes then
    local changes = self:take_changes()
    pcall(self.on_changes, changes)
  end
end

function Session:_empty()
  return { rev = self.rev, added = {}, removed = {}, changed = {}, stable = not self.streaming }
end

function Session:_internal_error(err)
  self.action_errors[#self.action_errors + 1] = errors.new("runtime-error", {
    source = "runtime", detail = "session: " .. tostring(err),
  })
end

function Session:_mark(key)
  self.dirty[key] = true
end

--- Refreshes until nothing is left to do: evaluate the units that read a
--- changed key (or all after a new parse), then bring the queries up to date,
--- whose synchronous results may change more keys.
function Session:_settle()
  for _ = 1, MAX_ROUNDS do
    local full = self.need_full
    local dirty = self.dirty
    local queries_due = self.queries_due and not self.streaming
    if not full and next(dirty) == nil and not queries_due then break end
    self.need_full = false
    self.dirty = {}
    self.pass = self.pass + 1
    self.stats.passes = self.stats.passes + 1
    self:_fresh_budget()
    if full then self:_full_pass() else self:_partial_pass(dirty) end
    if self.ctx.budget.limit_hit then self.limit_hit = self.ctx.budget.limit_hit end
    if not self.streaming then self:_sync_queries(dirty, full) end
  end
  self:_report_errors()
  if self.state_touched then
    self.state_touched = false
    if self.on_state then pcall(self.on_state, self.store:snapshot()) end
  end
end

-- ---------------------------------------------------------------------------
-- Reading state and references (with read tracking)
-- ---------------------------------------------------------------------------

function Session:_read(key)
  local sink = self.sink
  if sink then sink[key] = true end
end

function Session:_get_state(name)
  self:_read(name)
  return state.unwrap(self.store:get(name))
end

local function mutation_value(ms)
  local o = js.object()
  js.set(o, "status", ms.status)
  js.set(o, "data", nn(ms.data))
  js.set(o, "error", nn(ms.error))
  return o
end

function Session:_resolve_ref(name)
  self:_read("@ref:" .. name)
  local p = self.program
  if not p then return null end
  if p.mutation_map and p.mutation_map[name] then
    local ms = self.mutations[name]
    if ms then return mutation_value(ms) end
    return evaluate.default_ref(p, name, self.ctx)
  end
  local qs = self.queries[name]
  if qs and qs.has_result then return qs.result end
  return evaluate.default_ref(p, name, self.ctx)
end

function Session:_report_runtime(code, msg)
  local unit = self.unit
  local list = unit and unit.errors or self.action_errors
  errors.push(list, self.limits, code, {
    source = "runtime", statementId = unit and unit.stmt, component = unit and unit.type,
    message = msg,
  })
end

--- Evaluates an AST node with the session's state; reads go to the sink.
function Session:_eval(node, sink)
  local prev = self.sink
  self.sink = sink
  local ok, v = pcall(evaluate.eval, node, self.ctx)
  self.sink = prev
  if not ok then
    self:_report_runtime("runtime-error", tostring(v))
    return null
  end
  return nn(v)
end

-- ---------------------------------------------------------------------------
-- Nodes and reconciliation
-- ---------------------------------------------------------------------------

function Session:_new_node(type_name, key, parent)
  self.next_id = self.next_id + 1
  local node = setmetatable({
    id = self.next_id, type = type_name, key = key, parent = parent,
    props = {}, prop_keys = {}, children = {}, rev = self.rev, pending = false,
  }, NODE)
  self.nodes[node.id] = node
  self:_note_added(node)
  return node
end

function Session:_unindex(unit)
  if not unit.reads then return end
  for key in pairs(unit.reads) do
    local set = self.readers[key]
    if set then set[unit] = nil end
  end
  unit.reads = nil
end

function Session:_remove(node)
  if node.removed then return end
  node.removed = true
  self.nodes[node.id] = nil
  self:_unindex(node)
  if self.root_node == node then self.root_node = nil end
  self:_note_removed(node)
  for i = 1, #node.children do self:_remove(node.children[i]) end
end

local function contains_element(v, depth)
  if type(v) ~= "table" or v == null or depth > MAX_VALUE_DEPTH then return false end
  local kind = js.kind(v)
  if kind == "element" then return true end
  if kind == "binding" then return true end
  if kind == "array" then
    for i = 1, #v do
      if type(v[i]) == "table" and contains_element(v[i], depth + 1) then return true end
    end
  elseif kind == "object" then
    for _, k in ipairs(v.keys) do
      local x = v.vals[k]
      if type(x) == "table" and contains_element(x, depth + 1) then return true end
    end
  end
  return false
end

local result_value

--- A value computed by an expression: elements become child nodes, a
--- binding outside a bindable prop reads its value.
result_value = function(self, r, bindable, path, fill, depth)
  local kind = js.kind(r)
  if kind == "element" then return self:_child(r, path, fill) end
  if kind == "binding" then
    if bindable then return r end
    return nn(self:_get_state(r.target))
  end
  if depth > MAX_VALUE_DEPTH or not contains_element(r, 0) then return r end
  if kind == "array" then
    local out = js.array()
    for i = 1, #r do
      local item = r[i]
      if type(item) == "table" then item = result_value(self, item, bindable, path .. "." .. i, fill, depth + 1) end
      out[i] = item
    end
    return out
  end
  if kind == "object" then
    local out = js.object()
    for _, k in ipairs(r.keys) do
      js.set(out, k, result_value(self, r.vals[k], bindable, path .. "." .. k, fill, depth + 1))
    end
    return out
  end
  return r
end

--- The value of a prop as written in the program tree (spec 5.2: a bare
--- `$name` in a bindable prop is a binding).
function Session:_value(v, bindable, path, fill, depth)
  local kind = js.kind(v)
  if kind == "undefined" or kind == "null" or kind == "string" or kind == "number"
    or kind == "boolean" or kind == "plan" then
    return v
  end
  if depth > MAX_VALUE_DEPTH then return null end
  if kind == "binding" then
    if bindable then return v end
    return nn(self:_get_state(v.target))
  end
  if kind == "ast" then
    if v.k == "StateRef" and bindable then return js.binding(v.n) end
    local r = self:_eval(v, self.sink)
    return result_value(self, r, bindable, path, fill, depth + 1)
  end
  if kind == "element" then return self:_child(v, path, fill) end
  if kind == "array" then
    local out = js.array()
    for i = 1, #v do
      local item = v[i]
      if type(item) == "table" and item ~= null then
        item = self:_value(item, bindable, path .. "." .. i, fill, depth + 1)
      end
      out[i] = item
    end
    return out
  end
  if kind == "object" then
    local nested = false
    for _, k in ipairs(v.keys) do
      local x = v.vals[k]
      if type(x) == "table" and x ~= null then nested = true; break end
    end
    if not nested then return v end
    local out = js.object()
    for _, k in ipairs(v.keys) do
      js.set(out, k, self:_value(v.vals[k], bindable, path .. "." .. k, fill, depth + 1))
    end
    return out
  end
  return v
end

--- Finds or creates the child node for an element met while filling a
--- parent. Elements from the program tree are units; elements built by an
--- expression are filled as part of the current unit.
function Session:_child(el, path, fill)
  local stmt = (not el.evaluated) and el.statement_id or nil
  local key = stmt and ("#" .. stmt) or (path .. ":" .. tostring(el.type))
  local n = fill.used[key]
  fill.used[key] = (n or 0) + 1
  if n then key = key .. "~" .. n end
  local child = fill.old[key]
  if child and (child.type ~= el.type or child.removed) then child = nil end
  local fresh = child == nil
  if fresh then child = self:_new_node(el.type, key, fill.node) end
  child.parent = fill.node
  child.form = fill.form
  fill.kids[#fill.kids + 1] = child
  fill.new[key] = child
  if el.evaluated then
    child.unit = nil
    child.statement = nil
    child.stmt = fill.node.stmt
    self:_fill(child, el)
  else
    child.unit = true
    child.el = el
    child.statement = stmt
    child.stmt = stmt or fill.node.stmt
    if fresh or self.full or (child.due == self.pass and child.done ~= self.pass) then
      self:_eval_unit(child)
    end
  end
  return child
end

--- Evaluates an element's props into `node`, reconciles its children, and
--- updates the node only when its content differs (the equality gate).
function Session:_fill(node, el)
  local comp = self.lib and self.lib.components[el.type]
  local bindable = comp and comp.bindable or EMPTY
  local old_list = node.children
  local old = {}
  for i = 1, #old_list do
    local c = old_list[i]
    old[c.key] = c
  end
  local fill = { node = node, old = old, kids = {}, new = {}, used = {}, form = node.form }
  local props, keys = {}, {}
  local src = el.props
  local form_prop = self.forms[el.type]
  local done_prop = nil
  if form_prop and src.vals[form_prop] ~= nil then
    local v = self:_prop(node, form_prop, src.vals[form_prop], bindable[form_prop] == true, fill)
    props[form_prop] = v
    done_prop = form_prop
    if v ~= nil and v ~= null then fill.form = js.to_string(v) end
  end
  for i = 1, #src.keys do
    local k = src.keys[i]
    keys[i] = k
    if k ~= done_prop then
      props[k] = self:_prop(node, k, src.vals[k], bindable[k] == true, fill)
    end
  end

  -- Fields: the current value, from the binding or the form state.
  local field = self.fields[el.type]
  local value = nil
  if field then
    local bound = props[field.prop]
    local name = props[field.name or "name"]
    if name ~= nil and name ~= null then name = js.to_string(name) else name = nil end
    if js.is_binding(bound) then
      value = self:_get_state(bound.target)
    elseif name then
      self:_read(state.field_key(node.form, name))
      value = state.field_value(self.store, node.form, name)
      if value == nil and bound ~= nil and bound ~= null then value = bound end
    end
    node.field = { prop = field.prop, name = name, component_type = field.component_type }
  end

  local pending = self.pending_ids[node.stmt] == true
  local parts = { tostring(el.type), pending and "P" or "-" }
  for i = 1, #keys do
    parts[#parts + 1] = keys[i]
    parts[#parts + 1] = js.signature(props[keys[i]], node_ref)
  end
  if field then parts[#parts + 1] = "value=" .. js.signature(value, node_ref) end
  local awaiting = el.awaiting
  if awaiting then
    for i = 1, #awaiting do parts[#parts + 1] = "await=" .. awaiting[i].name end
  end
  local sig = table.concat(parts, "\0")
  if node.sig ~= sig then
    self:_note_changed(node)
    node.sig = sig
    node.props = props
    node.prop_keys = keys
    node.pending = pending
    node.value = value
    node.awaiting = awaiting
    node.rev = self.rev
  end
  node.children = fill.kids
  for i = 1, #old_list do
    local c = old_list[i]
    if fill.new[c.key] ~= c then self:_remove(c) end
  end
end

function Session:_prop(node, key, raw, bindable, fill)
  local ok, v = pcall(self._value, self, raw, bindable, key, fill, 0)
  if not ok then
    self:_report_runtime("runtime-error", 'Evaluating prop "' .. key .. '" on ' .. tostring(node.type)
      .. " failed: " .. tostring(v))
    return null
  end
  return v
end

--- Evaluates a unit: its own props and the components its expressions
--- build, recording the keys it reads.
function Session:_eval_unit(unit, reads)
  unit.done = self.pass
  self.stats.units = self.stats.units + 1
  self:_unindex(unit)
  reads = reads or {}
  local prev_sink, prev_unit = self.sink, self.unit
  unit.errors = {}
  self.sink, self.unit = reads, unit
  self:_fill(unit, unit.el)
  self.sink, self.unit = prev_sink, prev_unit
  unit.reads = reads
  for key in pairs(reads) do
    local set = self.readers[key]
    if not set then
      set = {}
      self.readers[key] = set
    end
    set[unit] = true
  end
end

--- The root: an element from the program tree, or a computed expression
--- (spec 2.2) that is evaluated first. While streaming, a text that yields no
--- root keeps the last valid tree.
function Session:_eval_root(src)
  local p = self.program
  local reads = {}
  local el = src
  local unit_errors = {}
  if js.kind(src) == "ast" then
    local prev_unit = self.unit
    self.unit = { errors = unit_errors, stmt = p.entry, type = "root" }
    local r = self:_eval(src, reads)
    self.unit = prev_unit
    if not js.is_element(r) then
      if not self.streaming and self.root_node then self:_remove(self.root_node) end
      if not self.streaming then
        self.root_errors = { errors.new("no-root", {
          source = "runtime", statementId = p.entry or "root", reason = "not-component",
        }) }
      end
      return
    end
    el = r
  end
  self.root_errors = nil
  local key = "root:" .. tostring(el.type) .. "#" .. tostring(el.statement_id or p.entry)
  local node = self.root_node
  if node and node.key ~= key then
    self:_remove(node)
    node = nil
  end
  if not node then
    node = self:_new_node(el.type, key, nil)
    self.root_node = node
  end
  node.unit = true
  node.el = el
  node.statement = el.statement_id
  node.src = src
  node.stmt = el.statement_id or p.entry
  node.form = nil
  self:_eval_unit(node, reads)
  for i = 1, #unit_errors do node.errors[#node.errors + 1] = unit_errors[i] end
end

function Session:_full_pass()
  local p = self.program
  local src = p and (p.root or p.root_expression)
  if not src then
    if self.root_node and not self.streaming then self:_remove(self.root_node) end
    return
  end
  self.full = true
  local ok, err = pcall(self._eval_root, self, src)
  self.full = false
  if not ok then self:_internal_error(err) end
end

function Session:_partial_pass(dirty)
  local list, seen = {}, {}
  for key in pairs(dirty) do
    local set = self.readers[key]
    if set then
      for unit in pairs(set) do
        if not seen[unit] then
          seen[unit] = true
          list[#list + 1] = unit
        end
      end
    end
  end
  table.sort(list, function(a, b) return a.id < b.id end)
  for i = 1, #list do list[i].due = self.pass end
  for i = 1, #list do
    local unit = list[i]
    if not unit.removed and unit.done ~= self.pass then
      if unit == self.root_node and js.kind(unit.src) == "ast" then
        self:_eval_root(unit.src)
      else
        self:_eval_unit(unit)
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Text
-- ---------------------------------------------------------------------------

function Session:_set_program(p)
  self.program = p
  self.pending_ids = p.pending_ids or {}
  self.action_errors = {}
  local changed = self.store:initialize(p.state)
  for i = 1, #changed do self:_mark(changed[i]) end
  self.need_full = true
end

--- Feeds the whole text so far. Returns a changeset.
function Session:update(text, is_streaming)
  if type(text) ~= "string" then text = "" end
  local streaming = is_streaming == true
  return self:_host(function()
    if self.program and text == self.text and streaming == self.streaming then return end
    local p
    local parser = self.parser
    if parser and not parser.ended and text:sub(1, #self.text) == self.text then
      p = parser:push(text:sub(#self.text + 1))
    else
      parser = stream.new(self.lib, { limits = self.limits })
      self.parser = parser
      p = parser:push(text)
    end
    if not streaming then p = parser:finish() end
    self.text = text
    self.streaming = streaming
    self:_set_program(p)
  end)
end

function Session:push(chunk)
  if type(chunk) ~= "string" then chunk = "" end
  return self:update(self.text .. chunk, true)
end

function Session:finish()
  return self:update(self.text, false)
end

-- ---------------------------------------------------------------------------
-- Tools, queries and mutations (spec 6.1, 6.2, 6.4)
-- ---------------------------------------------------------------------------

function Session:_tool_names()
  local names = {}
  for name in pairs(self.tools) do names[#names + 1] = tostring(name) end
  table.sort(names)
  return names
end

function Session:_tool_missing(id, tool)
  local names = self:_tool_names()
  self.tool_errors[id] = errors.new("tool-not-found", {
    source = "query", statementId = id,
    message = 'Tool "' .. tostring(tool) .. '" not found',
    hint = #names > 0 and ("Available tools: " .. table.concat(names, ", ")) or "No tools are available",
  })
end

--- Calls a tool. `cb(ok, result_or_error)` runs once: now for a synchronous
--- tool, or later in its own batch.
function Session:_call_tool(fn, args, cb)
  local called, sync = false, true
  local function finish(ok, v)
    if called then return end
    called = true
    if sync then
      cb(ok, v)
    else
      self:_async(function() cb(ok, v) end)
    end
  end
  local function done(err, result)
    if err ~= nil then finish(false, err) else finish(true, result) end
  end
  local ok, ret = pcall(fn, args, done)
  if not ok then
    finish(false, ret)
  elseif ret ~= nil then
    finish(true, ret)
  end
  sync = false
end

local function intersects(reads, dirty)
  for key in pairs(dirty) do
    if reads[key] then return true end
  end
  return false
end

function Session:_sync_queries(dirty, full)
  self.queries_due = false
  local p = self.program
  if not p then return end
  for i = 1, #p.queries do
    local q = p.queries[i]
    local qs = self.queries[q.id]
    if not qs then
      qs = { id = q.id, has_result = false, reads = {} }
      self.queries[q.id] = qs
    end
    if full or qs.invalid or intersects(qs.reads, dirty) then self:_check_query(qs, q) end
  end
end

--- Runs a query when its tool and arguments changed since its last run, or
--- when asked to run again. A query that reads another query's result waits
--- for that result (spec 6.1); queries in a cycle therefore never run.
function Session:_check_query(qs, q)
  local reads = {}
  qs.reads = reads
  for i = 1, #q.wait_for do
    local dep = q.wait_for[i]
    reads["@ref:" .. dep] = true
    local ds = self.queries[dep]
    if not (ds and ds.has_result) then return end
  end
  local prev_unit = self.unit
  self.unit = nil
  local tool = q.tool and self:_eval(q.tool, reads) or null
  local args = q.args and self:_eval(q.args, reads) or js.object()
  self.unit = prev_unit
  local key = js.to_string(tool) .. "\0" .. js.signature(args)
  if key == qs.key and not qs.invalid then return end
  qs.key = key
  qs.invalid = false
  local fn = type(tool) == "string" and self.tools[tool] or nil
  if not fn then
    self:_tool_missing(q.id, tool)
    return
  end
  self.tool_errors[q.id] = nil
  local token = {}
  qs.token = token
  qs.loading = true
  self:_call_tool(fn, args, function(ok, result)
    if qs.token ~= token then return end -- a result for stale arguments
    qs.loading = false
    if ok then
      qs.result = to_js(result)
      qs.has_result = true
      self.tool_errors[q.id] = nil
    else
      self.tool_errors[q.id] = errors.new("tool-error", {
        source = "query", statementId = q.id, message = tostring(result),
      })
    end
    self:_mark("@ref:" .. q.id)
  end)
end

--- Runs a mutation (spec 6.2). `cont(ok)` runs when it settles.
function Session:_mutate(id, cont)
  local p = self.program
  local m = p and p.mutation_map[id]
  local ms = self.mutations[id]
  if not ms then
    ms = { status = "idle", data = null, error = null }
    self.mutations[id] = ms
  end
  if not m or ms.status == "loading" then return cont(false) end
  local tool = m.tool and self:_eval(m.tool, nil) or null
  local args = m.args and self:_eval(m.args, nil) or js.object()
  local fn = type(tool) == "string" and self.tools[tool] or nil
  if not fn then
    self:_tool_missing(id, tool)
    ms.status, ms.data, ms.error = "error", null, 'Tool "' .. js.to_string(tool) .. '" not found'
    self:_mark("@ref:" .. id)
    return cont(false)
  end
  self.tool_errors[id] = nil
  ms.status = "loading"
  self:_mark("@ref:" .. id)
  self:_call_tool(fn, args, function(ok, result)
    if ok then
      ms.status, ms.data, ms.error = "success", to_js(result), null
    else
      ms.status, ms.data, ms.error = "error", null, tostring(result)
      self.tool_errors[id] = errors.new("tool-error", {
        source = "query", statementId = id, message = tostring(result),
      })
    end
    self:_mark("@ref:" .. id)
    cont(ok)
  end)
end

--- Runs a query again (spec 6.3 @Run on a query). Returns a changeset.
function Session:refetch(name)
  return self:_host(function()
    local qs = self.queries[name]
    if qs then
      qs.invalid = true
      self.queries_due = true
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Actions (spec 6.3)
-- ---------------------------------------------------------------------------

function Session:_emit(ev)
  if self.on_action then
    local ok, err = pcall(self.on_action, ev)
    if not ok then self:_internal_error("on_action: " .. tostring(err)) end
  end
end

function Session:_event(type_name, message, params, form)
  return {
    type = type_name,
    humanFriendlyMessage = message,
    params = params or js.object(),
    formName = form,
    formState = state.form_payload(self.store, form),
  }
end

--- Runs plan steps from `i` in order. A mutation run is awaited; a failed
--- one stops the remaining steps.
function Session:_run_steps(steps, i, form)
  while i <= #steps do
    local step = steps[i]
    local t = step.type
    if t == "run" then
      if step.ref_type == "mutation" then
        local waiting, sync_done, sync_ok = true, false, false
        local next_i = i + 1
        self:_mutate(step.statement_id, function(ok)
          if waiting then
            sync_done, sync_ok = true, ok
          elseif ok then
            self:_run_steps(steps, next_i, form)
          end
        end)
        waiting = false
        if not sync_done or not sync_ok then return end
      else
        local qs = self.queries[step.statement_id]
        if qs then
          qs.invalid = true
          self.queries_due = true
        end
      end
    elseif t == "set" then
      local prev_unit = self.unit
      self.unit = nil
      local v = step.value_ast and self:_eval(step.value_ast, nil) or null
      self.unit = prev_unit
      if self.store:set(step.target, v) then self:_mark(step.target) end
      self.state_touched = true
    elseif t == "reset" then
      local defaults = self.program and self.program.state
      for _, target in ipairs(step.targets) do
        local d = defaults and defaults.vals[target]
        if self.store:set(target, nn(d), true) then self:_mark(target) end
      end
      self.state_touched = true
    elseif t == "continue_conversation" then
      local params = js.object()
      if step.context ~= nil then js.set(params, "context", step.context) end
      self:_emit(self:_event(t, step.message or "", params, form))
    elseif t == "open_url" then
      local params = js.object()
      js.set(params, "url", step.url or "")
      self:_emit(self:_event(t, "", params, form))
    elseif t == "custom_action" then
      self:_emit(self:_event(step.name, "", step.params, form))
    end
    i = i + 1
  end
end

--- Presses a node: runs the action in its `action` prop (or `prop`). A node
--- with no action sends `continue_conversation` with its label, as the
--- reference library's button does. Ignored while streaming.
function Session:press(id, prop)
  return self:_host(function()
    if self.streaming then return end
    local node = self.nodes[id]
    if not node then return end
    local action = node.props[prop or "action"]
    local label = node.props.label
    label = (label ~= nil and label ~= null) and js.to_string(label) or ""
    local form = node.form
    if js.is_plan(action) then
      self:_run_steps(action.steps, 1, form)
    elseif js.is_object(action) then
      -- A legacy action object { type, params, url, context }.
      local t = js.get(action, "type")
      if type(t) ~= "string" then t = "continue_conversation" end
      if self.lib and self.lib.actions[t] then return end
      local params = js.object()
      local p = js.get(action, "params")
      if js.is_object(p) then params = js.copy_object(p) end
      local url, ctx = js.get(action, "url"), js.get(action, "context")
      if url ~= nil and js.truthy(url) then js.set(params, "url", url) end
      if ctx ~= nil and js.truthy(ctx) then js.set(params, "context", ctx) end
      self:_emit(self:_event(t, label, params, form))
    else
      self:_emit(self:_event("continue_conversation", label, js.object(), form))
    end
  end)
end

-- ---------------------------------------------------------------------------
-- Fields (spec 5.2, 5.3, 5.4)
-- ---------------------------------------------------------------------------

--- A user edit of a field node: writes the bound `$variable`, or the field
--- in its form (page level outside a form). Returns a changeset.
function Session:write(id, value)
  return self:_host(function()
    local node = self.nodes[id]
    if not node or not node.field then return end
    value = to_js(value)
    local f = node.field
    local bound = node.props[f.prop]
    if js.is_binding(bound) then
      local v = value
      if bound.expr then
        local get = self.ctx.get_state
        self.ctx.get_state = function(name)
          if name == "$value" then return value end
          return get(name)
        end
        v = self:_eval(bound.expr, nil)
        self.ctx.get_state = get
      end
      if self.store:set(bound.target, v) then self:_mark(bound.target) end
    elseif f.name then
      local key = state.set_field(self.store, node.form, f.component_type, f.name, value)
      if key then self:_mark(key) end
    end
    self.state_touched = true
  end)
end

--- A field's value and its first validation error (rules from its `rules` prop).
function Session:field(id)
  local node = self.nodes[id]
  if not node or not node.field then return nil end
  local value = node.value
  local err = nil
  local rules = node.props.rules
  if js.is_object(rules) then err = state.validate(nn(value), state.parse_rules(rules)) end
  return {
    value = value, error = err, name = node.field.name, form = node.form,
    component_type = node.field.component_type,
  }
end

--- Checks every field of a form (nil: the page-level fields). Returns ok and
--- a map from field name to message (spec 5.4: a form submits only when
--- every field passes).
function Session:validate(form)
  local bad, ok = {}, true
  for id, node in pairs(self.nodes) do
    if node.field and node.form == form then
      local f = self:field(id)
      if f and f.error and f.name then
        bad[f.name] = f.error
        ok = false
      end
    end
  end
  return ok, bad
end

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------

function Session:root() return self.root_node end
function Session:node(id) return self.nodes[id] end
function Session:state() return self.store:snapshot() end
function Session:get(name) return self.store:get(name) end

--- Every current error: parser errors, runtime errors of the units, query
--- and mutation errors, and limit errors.
function Session:errors()
  local list = {}
  local p = self.program
  if p then
    for i = 1, #p.errors do list[#list + 1] = p.errors[i] end
  end
  if self.root_errors then
    for i = 1, #self.root_errors do list[#list + 1] = self.root_errors[i] end
  end
  local ids = {}
  for id in pairs(self.nodes) do ids[#ids + 1] = id end
  table.sort(ids)
  for i = 1, #ids do
    local node = self.nodes[ids[i]]
    if node.unit and node.errors then
      for j = 1, #node.errors do list[#list + 1] = node.errors[j] end
    end
  end
  local names = {}
  for id in pairs(self.tool_errors) do names[#names + 1] = id end
  table.sort(names)
  for i = 1, #names do list[#list + 1] = self.tool_errors[names[i]] end
  for i = 1, #self.action_errors do list[#list + 1] = self.action_errors[i] end
  if self.limit_hit then
    list[#list + 1] = errors.new("x-limit-exceeded", { source = "runtime", limit = self.limit_hit })
  end
  return list
end

function Session:_report_errors()
  if self.streaming then return end
  local list = self:errors()
  local parts = {}
  for i = 1, #list do
    local e = list[i]
    parts[i] = tostring(e.code) .. "@" .. tostring(e.statementId) .. ":" .. tostring(e.message)
  end
  local sig = table.concat(parts, "\n")
  if sig == self.last_error_sig then return end
  self.last_error_sig = sig
  if self.on_error then pcall(self.on_error, list) end
end

return session
