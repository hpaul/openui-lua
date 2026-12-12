-- openui.program: from statements to a program tree.
--
-- Spec (spec/language.md): 2.2 entry (the `root` statement, else the first
-- value statement that calls the library's root component, with a non-fatal
-- `no-root`), 2.3 references and hoisting (unresolved names, cycles, orphans,
-- query and mutation references), 2.4 duplicate names (the caller passes one
-- statement per name), 5.1 state defaults and auto-declared `$names`, 6.1
-- query dependencies and `query-cycle`, 8.2 and 8.4 component validation.
--
-- `program.build(statements, lib, opts)` hoists references (a reference is
-- replaced by a copy of its statement, memoized per build), maps positional
-- arguments to props, validates them, and returns:
--   { root (element) | root_expression (AST), entry, errors, unresolved,
--     orphans, incomplete, state (ordered object of defaults), queries,
--     mutations, query_map, mutation_map, statements, lib }
-- Values in the tree are openui.js values, elements, or AST nodes that the
-- evaluator computes later (openui.evaluate).
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local builtins = require("openui.builtins")
local library = require("openui.library")
local errors = require("openui.errors")
local parser = require("openui.parser")
local evaluate = require("openui.evaluate")

local program = {}

local null = js.null
local INVALID = library.INVALID
local check, resolve_invalid, report = library.check, library.resolve_invalid, library.report

local function is_component_call(node)
  return node ~= nil and node.k == "Comp" and not node.fn and not builtins.is_builtin(node.name)
    and not builtins.is_reserved(node.name)
end
program.is_component_call = is_component_call

local function is_runtime_call(name, ctx)
  return ctx.lib.calls[name] ~= nil or builtins.is_reserved(name)
end

local function copy_node(node)
  local out = {}
  for k, v in pairs(node) do out[k] = v end
  return out
end

-- ---------------------------------------------------------------------------
-- Literal arguments (spec 3.6: literal arguments are checked when parsing)
-- ---------------------------------------------------------------------------

local literal_value
literal_value = function(node, depth)
  local k = node.k
  if k == "Str" or k == "Num" or k == "Bool" then return true, node.v end
  if k == "Null" then return true, null end
  if depth > 64 then return false end
  if k == "Arr" then
    local out = js.array()
    for i = 1, #node.els do
      local ok, v = literal_value(node.els[i], depth + 1)
      if not ok then return false end
      out[i] = v
    end
    return true, out
  end
  if k == "Obj" then
    local out = js.object()
    for i = 1, #node.entries do
      local ok, v = literal_value(node.entries[i][2], depth + 1)
      if not ok then return false end
      js.set(out, node.entries[i][1], v)
    end
    return true, out
  end
  return false
end

local function literal_ast(v)
  local kind = js.kind(v)
  if kind == "array" then
    local els = {}
    for i = 1, #v do els[i] = literal_ast(v[i]) end
    return { k = "Arr", els = els }
  end
  if kind == "object" then
    local entries = {}
    for _, key in ipairs(v.keys) do entries[#entries + 1] = { key, literal_ast(v.vals[key]) } end
    return { k = "Obj", entries = entries }
  end
  return evaluate.value_node(v)
end

-- ---------------------------------------------------------------------------
-- Hoisting (spec 2.3)
-- ---------------------------------------------------------------------------

local materialize_value, materialize_expr

local function push_unresolved(ctx, name)
  ctx.unres_count = ctx.unres_count + 1
  if not ctx.unres_set[name] then
    ctx.unres_set[name] = true
    ctx.unresolved[#ctx.unresolved + 1] = name
  end
end

local function with_statement_id(el, id)
  if el.statement_id == nil or el.statement_id == id then
    el.statement_id = id
    return el
  end
  local copy = copy_node(el)
  copy.statement_id = id
  return js.element(copy)
end

local function resolve_ref(name, ctx, mode)
  local target = ctx.syms[name]
  if ctx.visited[name] or target == nil then
    push_unresolved(ctx, name)
    if mode == "expr" then return { k = "Ph", n = name } end
    return null
  end
  ctx.unreached[name] = nil
  if target.k == "Comp" and builtins.is_reserved(target.name) then
    return { k = "RuntimeRef", n = name, ref_type = target.name == "Mutation" and "mutation" or "query" }
  end
  local key = mode .. ":" .. name
  local memo = ctx.memo[key]
  if memo ~= nil then return memo end
  if ctx.ref_depth >= ctx.limits.max_ref_depth then
    ctx.limit_hit = "max_ref_depth"
    if mode == "expr" then return { k = "Null" } end
    return null
  end
  ctx.visited[name] = true
  ctx.ref_depth = ctx.ref_depth + 1
  local prev = ctx.current
  ctx.current = name
  local before = ctx.unres_count
  local value
  if mode == "value" then
    value = materialize_value(target, ctx)
    if js.is_element(value) then value = with_statement_id(value, name) end
  else
    value = materialize_expr(target, ctx, ctx.no_scope)
  end
  if ctx.unres_count == before then ctx.memo[key] = value end
  ctx.current = prev
  ctx.ref_depth = ctx.ref_depth - 1
  ctx.visited[name] = nil
  return value
end

local function name_args(args, params)
  local named = {}
  local n = #params
  if #args < n then n = #args end
  for i = 1, n do
    local p = params[i]
    named[type(p) == "table" and p.name or p] = args[i]
  end
  return named
end

--- Maps and checks the literal arguments of a library function or action.
--- Returns the named arguments, or nil when the call is invalid.
local function map_call_args(name, args, def, ctx)
  local params = def.params
  if #args > #params then
    report(ctx, name, "", "excess-args", { declared = #params, got = #args })
  end
  local mapped = name_args(args, params)
  local invalid = false
  local errors_before = #ctx.errors
  for i = 1, #params do
    local p = params[i]
    local arg = mapped[p.name]
    local ok, lit = true, nil
    if arg then ok, lit = literal_value(arg, 0) end
    if ok then
      if lit == nil or lit == null then
        if p.required and not p.has_default then
          report(ctx, name, "/" .. p.name, arg and "null-required" or "missing-required",
            { hint = "Signature: " .. library.signature(name, params) .. ". * marks required" })
          invalid = true
        end
      else
        local nxt = check(lit, p.schema, name, "/" .. p.name, ctx)
        if nxt == INVALID then nxt = resolve_invalid(p.required, p.has_default, p.default) end
        if nxt == INVALID then
          invalid = true
        elseif nxt == nil then
          mapped[p.name] = nil
        elseif nxt ~= lit then
          mapped[p.name] = literal_ast(nxt)
        end
      end
    end
  end
  if def.kind == "action" and #ctx.errors > errors_before then invalid = true end
  if invalid then return nil end
  return mapped
end

--- A built-in, library function or action call: stays an AST node for the
--- evaluator, with its arguments hoisted and named.
local function materialize_call(node, ctx, scoped)
  local args = {}
  for i = 1, #node.args do args[i] = materialize_expr(node.args[i], ctx, scoped) end
  local out = copy_node(node)
  out.args = args
  local def = ctx.lib.calls[node.name]
  if not def or def.lazy then return out end
  if def.builtin then
    out.named = name_args(args, def.params)
    return out
  end
  local named = map_call_args(node.name, args, def, ctx)
  if named then
    out.named = named
    return out
  end
  if def.kind == "action" then
    return { k = "Comp", name = "Action", args = { { k = "Arr", els = {} } } }
  end
  return { k = "Null" }
end

--- @Each: the loop variable is in scope inside the template (spec 3.5).
local function materialize_lazy(node, ctx, scoped)
  local def = ctx.lib.calls[node.name]
  if not def or def.kind ~= "function" or not def.lazy or #node.args < 3 then return nil end
  local var = node.args[2]
  local name = (var.k == "Ref" and var.n) or (var.k == "Str" and var.v) or nil
  if not name then return nil end
  local inner = {}
  for k in pairs(scoped) do inner[k] = true end
  inner[name] = true
  local args = {}
  for i = 1, #node.args do
    if i == 2 then args[i] = node.args[i] else args[i] = materialize_expr(node.args[i], ctx, inner) end
  end
  local out = copy_node(node)
  out.args = args
  return out
end

--- Computed-expression mode: references are hoisted, catalog components get
--- their props named, and the result stays an AST for the evaluator.
materialize_expr = function(node, ctx, scoped)
  local k = node.k
  if k == "Ref" then
    if scoped[node.n] then return node end
    return resolve_ref(node.n, ctx, "expr")
  end
  if k == "Comp" then
    local name = node.name
    if node.fn and not is_runtime_call(name, ctx) then
      report(ctx, name, "", "unknown-function")
      return { k = "Null" }
    end
    local lazy = materialize_lazy(node, ctx, scoped)
    if lazy then return lazy end
    if is_runtime_call(name, ctx) then return materialize_call(node, ctx, scoped) end
    local args = {}
    for i = 1, #node.args do args[i] = materialize_expr(node.args[i], ctx, scoped) end
    local out = copy_node(node)
    out.args = args
    local def = ctx.lib.components[name]
    if def then
      local mapped = {}
      for i = 1, math.min(#def.params, #args) do mapped[i] = { def.params[i].name, args[i] } end
      out.mapped = mapped
      return out
    end
    report(ctx, name, "", "unknown-component")
    return out
  end
  if k == "Arr" then
    local els = {}
    for i = 1, #node.els do els[i] = materialize_expr(node.els[i], ctx, scoped) end
    return { k = "Arr", els = els }
  end
  if k == "Obj" then
    local entries = {}
    for i = 1, #node.entries do
      entries[i] = { node.entries[i][1], materialize_expr(node.entries[i][2], ctx, scoped) }
    end
    return { k = "Obj", entries = entries }
  end
  if k == "BinOp" then
    return { k = "BinOp", op = node.op, left = materialize_expr(node.left, ctx, scoped),
      right = materialize_expr(node.right, ctx, scoped) }
  end
  if k == "UnaryOp" then
    return { k = "UnaryOp", op = node.op, operand = materialize_expr(node.operand, ctx, scoped) }
  end
  if k == "Ternary" then
    return { k = "Ternary", cond = materialize_expr(node.cond, ctx, scoped),
      yes = materialize_expr(node.yes, ctx, scoped), no = materialize_expr(node.no, ctx, scoped) }
  end
  if k == "Member" then
    return { k = "Member", obj = materialize_expr(node.obj, ctx, scoped), field = node.field }
  end
  if k == "Index" then
    return { k = "Index", obj = materialize_expr(node.obj, ctx, scoped),
      index = materialize_expr(node.index, ctx, scoped) }
  end
  if k == "Assign" then
    return { k = "Assign", target = node.target, value = materialize_expr(node.value, ctx, scoped) }
  end
  return node
end

local function contains_dynamic(v, depth)
  if type(v) ~= "table" or v == null or depth > 64 then return false end
  local kind = js.kind(v)
  if kind == "ast" then return true end
  if kind == "array" then
    for i = 1, #v do if contains_dynamic(v[i], depth + 1) then return true end end
    return false
  end
  if kind == "element" then return v.dynamic ~= false end
  if kind == "object" then
    for _, key in ipairs(v.keys) do
      if contains_dynamic(v.vals[key], depth + 1) then return true end
    end
  end
  return false
end

--- A catalog component in a value position: props by position, checked
--- (spec 8.2, 8.4). Returns an element or null when the component is dropped.
local function materialize_component(node, def, ctx)
  local name, args, params = node.name, node.args, def.params
  local props = js.object()
  local drop = false
  -- While streaming, collect the references this component's arrays drop
  -- because their statements are not written yet (see `awaiting` below).
  local outer_await, outer_prop = ctx.await_into, ctx.await_prop
  local awaiting = ctx.streaming and {} or nil
  ctx.await_into = awaiting
  for i = 1, math.min(#params, #args) do
    local p = params[i]
    ctx.await_prop = p.name
    local value = materialize_value(args[i], ctx)
    if value == nil then value = null end
    js.set(props, p.name, value)
    if p.schema ~= nil then
      local nxt = check(value, p.schema, name, "/" .. p.name, ctx)
      if nxt == INVALID then
        nxt = resolve_invalid(p.required, p.has_default, p.default)
        if nxt == INVALID then
          drop = true
        elseif nxt == nil then
          js.set(props, p.name, nil)
        end
      end
      if nxt ~= INVALID and nxt ~= nil then js.set(props, p.name, nxt) end
    end
  end
  if #args > #params then
    report(ctx, name, "", "excess-args", { declared = #params, got = #args })
  end
  ctx.await_into, ctx.await_prop = outer_await, outer_prop
  local missing = nil
  for i = 1, #params do
    local p = params[i]
    local v = props.vals[p.name]
    if p.required and (v == nil or v == null) then
      if p.has_default then
        js.set(props, p.name, p.default)
      else
        missing = missing or {}
        missing[#missing + 1] = { p, v ~= nil }
      end
    end
  end
  if missing then
    local hint = "Signature: " .. library.signature(name, params) .. ". * marks required"
    for i = 1, #missing do
      local p, present = missing[i][1], missing[i][2]
      report(ctx, name, "/" .. p.name, present and "null-required" or "missing-required", { hint = hint })
    end
    return null
  end
  if drop then return null end
  local dynamic = false
  for _, key in ipairs(props.keys) do
    if contains_dynamic(props.vals[key], 0) then dynamic = true; break end
  end
  local el = js.element({ type = name, props = props, partial = ctx.partial, dynamic = dynamic })
  if awaiting and #awaiting > 0 then el.awaiting = awaiting end
  return el
end

--- Value-position mode: literals become values, arrays drop unresolved and
--- dropped elements, components become checked elements.
materialize_value = function(node, ctx)
  local k = node.k
  if k == "Ref" then return resolve_ref(node.n, ctx, "value") end
  if k == "Str" or k == "Num" or k == "Bool" or k == "Value" then return node.v end
  if k == "Null" or k == "Ph" then return null end
  if k == "Arr" then
    local items = js.array()
    for i = 1, #node.els do
      local e = node.els[i]
      if e.k ~= "Ph" then
        local v = materialize_value(e, ctx)
        if v == nil then v = null end
        if not (v == null and (e.k == "Comp" or e.k == "Ref")) then
          items[#items + 1] = v
        elseif e.k == "Ref" and ctx.await_into and ctx.syms[e.n] == nil then
          -- Not written yet: remember the name and where it will go.
          local list = ctx.await_into
          list[#list + 1] = { name = e.n, prop = ctx.await_prop, at = #items + 1 }
        end
      end
    end
    return items
  end
  if k == "Obj" then
    local o = js.object()
    for i = 1, #node.entries do
      local e = node.entries[i][2]
      local v
      if e.k == "Comp" and builtins.is_reserved(e.name) then
        v = null -- an object value is a computed expression (spec 2.1): null, no error
      else
        v = materialize_value(e, ctx)
      end
      if v == nil then v = null end
      js.set(o, node.entries[i][1], v)
    end
    return o
  end
  if k == "Comp" then
    local name = node.name
    if node.fn and not is_runtime_call(name, ctx) then
      report(ctx, name, "", "unknown-function")
      return null
    end
    if builtins.is_reserved(name) then
      report(ctx, name, "", "inline-reserved")
      return null
    end
    if is_runtime_call(name, ctx) then
      local lazy = materialize_lazy(node, ctx, ctx.no_scope)
      if lazy then return lazy end
      return materialize_call(node, ctx, ctx.no_scope)
    end
    local def = ctx.lib.components[name]
    if def then return materialize_component(node, def, ctx) end
    report(ctx, name, "", "unknown-component")
    return null
  end
  return materialize_expr(node, ctx, ctx.no_scope)
end

-- ---------------------------------------------------------------------------
-- Entry (spec 2.2)
-- ---------------------------------------------------------------------------

local function pick_entry(order, by_id, root_name)
  if by_id.root then return "root", false end
  for i = 1, #order do
    local st = by_id[order[i]]
    if st.kind == "value" and is_component_call(st.expr) and st.expr.name == root_name then
      return st.id, true
    end
  end
  return nil, false
end

local function resolves_to_component_call(node, syms)
  local seen = {}
  while node and node.k == "Ref" and not seen[node.n] do
    seen[node.n] = true
    node = syms[node.n]
  end
  return is_component_call(node)
end

local function contains_component(node)
  local found = false
  parser.walk(node, function(n) if is_component_call(n) then found = true end end)
  return found
end

local function state_refs(node, out)
  parser.walk(node, function(n)
    if n.k == "StateRef" then out[#out + 1] = n.n end
  end)
  return out
end

local function query_reads(nodes)
  local reads, seen = {}, {}
  for i = 1, #nodes do
    if nodes[i] then
      parser.walk(nodes[i], function(n)
        if n.k == "RuntimeRef" and n.ref_type == "query" and not seen[n.n] then
          seen[n.n] = true
          reads[#reads + 1] = n.n
        end
      end)
    end
  end
  return reads
end

--- Queries that read each other's results; each loop's members in statement order.
local function find_query_cycles(queries)
  local order, reads = {}, {}
  for i = 1, #queries do
    order[queries[i].id] = i
    reads[queries[i].id] = queries[i].wait_for or {}
  end
  local done, path, cycles = {}, {}, {}
  local function visit(id)
    path[#path + 1] = id
    local deps = reads[id]
    for d = 1, #deps do
      local dep = deps[d]
      local at = nil
      for p = 1, #path do if path[p] == dep then at = p; break end end
      if at then
        local cycle = {}
        for p = at, #path do cycle[#cycle + 1] = path[p] end
        table.sort(cycle, function(a, b) return order[a] < order[b] end)
        cycles[#cycles + 1] = cycle
      elseif reads[dep] and not done[dep] then
        visit(dep)
      end
    end
    path[#path] = nil
    done[id] = true
  end
  for i = 1, #queries do
    if not done[queries[i].id] then visit(queries[i].id) end
  end
  return cycles
end

-- ---------------------------------------------------------------------------
-- Build
-- ---------------------------------------------------------------------------

--- Builds a program. `statements` is an ordered list with one statement per
--- name ({id, kind, expr}). opts: incomplete (bool), limits, partial_ref
--- ({name, stmts = set of statements} for a `$name` still being streamed),
--- streaming (bool: more text may come; elements then list the references
--- they are still waiting for as `awaiting`).
function program.build(statements, lib, opts)
  opts = opts or {}
  local limits = errors.limits(opts.limits)
  local order, by_id, syms = {}, {}, {}
  for i = 1, #statements do
    local st = statements[i]
    order[i] = st.id
    by_id[st.id] = st
    syms[st.id] = st.expr
  end
  local result = {
    errors = {}, unresolved = {}, orphans = {}, incomplete = opts.incomplete == true,
    state = js.object(), queries = {}, mutations = {}, query_map = {}, mutation_map = {},
    statements = statements, lib = lib,
  }
  if #statements == 0 then return result end

  local entry, fallback = pick_entry(order, by_id, lib.root)
  result.entry = entry
  local unreached, unreached_order = {}, {}
  for i = 1, #order do
    local st = by_id[order[i]]
    if st.id ~= entry and st.kind == "value" then
      unreached[st.id] = true
      unreached_order[#unreached_order + 1] = st.id
    end
  end
  local ctx = {
    syms = syms, lib = lib, errors = result.errors, limits = limits,
    unresolved = result.unresolved, unres_set = {}, unres_count = 0,
    visited = {}, partial = result.incomplete, streaming = opts.streaming == true,
    current = entry, unreached = unreached,
    memo = {}, ref_depth = 0, no_scope = {},
  }

  if entry then
    local m = materialize_value(syms[entry], ctx)
    if js.is_element(m) then
      result.root = with_statement_id(m, entry)
    elseif js.kind(m) == "ast" and contains_component(m) then
      result.root_expression = m
    end
  end

  -- State defaults, queries and mutations (spec 5.1, 6.1, 6.2).
  local declared = {}
  for i = 1, #order do
    local st = by_id[order[i]]
    ctx.current = st.id
    if st.kind == "state" then
      local v = materialize_value(st.expr, ctx)
      if v == nil then v = null end
      v = evaluate.state_default(v, declared, limits)
      js.set(result.state, st.id, v)
      declared[st.id] = v
    elseif st.kind == "query" or st.kind == "mutation" then
      local args = {}
      for a = 1, #st.expr.args do args[a] = materialize_expr(st.expr.args[a], ctx, ctx.no_scope) end
      if st.kind == "query" then
        local deps, seen = {}, {}
        if args[2] then
          for _, name in ipairs(state_refs(args[2], {})) do
            if not seen[name] then seen[name] = true; deps[#deps + 1] = name end
          end
        end
        local q = {
          id = st.id, tool = args[1], args = args[2], defaults = args[3], refresh = args[4],
          deps = deps, wait_for = query_reads({ args[1], args[2] }),
        }
        result.queries[#result.queries + 1] = q
        result.query_map[st.id] = q
      else
        local m = { id = st.id, tool = args[1], args = args[2] }
        result.mutations[#result.mutations + 1] = m
        result.mutation_map[st.id] = m
      end
    end
  end

  for _, cycle in ipairs(find_query_cycles(result.queries)) do
    ctx.current = cycle[1]
    report(ctx, "Query", "", "query-cycle", { cycle = table.concat(cycle, ", ") })
  end

  -- Every `$name` used anywhere is declared, with null by default.
  local partial = opts.partial_ref
  for i = 1, #order do
    local st = by_id[order[i]]
    local refs = {}
    if st.kind == "query" or st.kind == "mutation" then
      for a = 1, #st.expr.args do state_refs(st.expr.args[a], refs) end
    else
      state_refs(st.expr, refs)
    end
    for r = 1, #refs do
      local dep = refs[r]
      if not (partial and dep == partial.name and partial.stmts[st]) then
        if result.state.vals[dep] == nil then js.set(result.state, dep, null) end
      end
    end
  end

  -- Entry checks (spec 2.2). Streaming hosts show these only at stream end.
  ctx.current = entry
  local root_component = lib.root or ""
  if not entry then
    report(ctx, root_component, "", "no-root", { reason = "missing" })
  elseif not result.root and not result.root_expression
    and not resolves_to_component_call(syms[entry], syms) then
    report(ctx, root_component, "", "no-root", { reason = "not-component" })
  elseif fallback then
    report(ctx, root_component, "", "no-root", {
      reason = result.root and "fallback" or "missing",
      severity = result.root and "warning" or nil,
    })
  end

  if ctx.limit_hit then
    report(ctx, "", "", "x-limit-exceeded", { limit = ctx.limit_hit })
  end

  if entry then
    for i = 1, #unreached_order do
      local id = unreached_order[i]
      if unreached[id] then result.orphans[#result.orphans + 1] = id end
    end
  end
  return result
end

return program
