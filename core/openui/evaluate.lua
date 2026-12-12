-- openui.evaluate: values of expressions and of the component tree.
--
-- Spec (spec/language.md): 3.1 values and coercion, 3.2 operators, 3.3
-- member access and pluck, 3.4 built-ins, 3.5 @Each, 3.6 custom functions
-- (argument checks, null required argument, runtime-error), 5.1 state
-- defaults evaluated once with built-ins only, 5.2 two-way binding of bare
-- `$name` props, 6.3 every action call is an Action of one action, a plain
-- list of actions stays data, custom actions.
--
-- `evaluate.eval(node, ctx)` evaluates one AST node. `evaluate.tree(program,
-- opts)` evaluates the rendered tree of a program (openui.program). The
-- context:
--   get_state(name)      value of a $variable (nil reads as null)
--   resolve_ref(name)    value of a query or mutation statement
--   lib                  compiled library (openui.library)
--   functions            implementations of library functions: name -> fn(args)
--   report(code, msg)    receives runtime errors (optional)
--   budget               {steps, max_steps, max_each, limit_hit}
-- Evaluation never raises: a library function that throws is caught.
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local builtins = require("openui.builtins")
local library = require("openui.library")
local errors = require("openui.errors")
local parser = require("openui.parser")

local evaluate = {}

local null = js.null
local to_number, truthy, num = js.to_number, js.truthy, js.num
local INVALID = library.INVALID
local CALLS, F = builtins.CALLS, builtins.FUNCTIONS
local getmetatable, setmetatable, type, pcall = getmetatable, setmetatable, type, pcall

local MAX_EVAL_DEPTH = 3000

local eval

local function nn(v)
  if v == nil then return null end
  return v
end

-- ---------------------------------------------------------------------------
-- Literal values put back into the tree (@Each, checked defaults)
-- ---------------------------------------------------------------------------

--- A node that evaluates to a fixed value.
local function value_node(v)
  local t = type(v)
  if v == nil or v == null then return { k = "Null" } end
  if t == "string" then return { k = "Str", v = v } end
  if t == "number" then return { k = "Num", v = v } end
  if t == "boolean" then return { k = "Bool", v = v } end
  return { k = "Value", v = v }
end
evaluate.value_node = value_node

--- Replaces references to the loop variable `name` with the element value.
--- A nested @Each that binds the same name keeps its own variable (spec 3.5).
local function substitute(node, name, value, depth)
  if type(node) ~= "table" or depth > 500 then return node end
  local k = node.k
  if k == "Ref" then
    if node.n == name then return value_node(value) end
    return node
  elseif k == "Comp" then
    local args = {}
    local shadow = node.name == "Each" and #node.args >= 3
      and ((node.args[2].k == "Ref" and node.args[2].n == name)
        or (node.args[2].k == "Str" and node.args[2].v == name))
    for i = 1, #node.args do
      if shadow and i > 1 then
        args[i] = node.args[i]
      else
        args[i] = substitute(node.args[i], name, value, depth + 1)
      end
    end
    local out = {}
    for key, v in pairs(node) do out[key] = v end
    out.args = args
    if node.named then
      out.named = {}
      for key, v in pairs(node.named) do
        out.named[key] = substitute(v, name, value, depth + 1)
      end
    end
    if node.mapped then
      out.mapped = {}
      for i = 1, #node.mapped do
        out.mapped[i] = { node.mapped[i][1], args[i] }
      end
    end
    return out
  elseif k == "Arr" then
    local els = {}
    for i = 1, #node.els do els[i] = substitute(node.els[i], name, value, depth + 1) end
    return { k = "Arr", els = els }
  elseif k == "Obj" then
    local entries = {}
    for i = 1, #node.entries do
      entries[i] = { node.entries[i][1], substitute(node.entries[i][2], name, value, depth + 1) }
    end
    return { k = "Obj", entries = entries }
  elseif k == "BinOp" then
    return { k = "BinOp", op = node.op, left = substitute(node.left, name, value, depth + 1),
      right = substitute(node.right, name, value, depth + 1) }
  elseif k == "UnaryOp" then
    return { k = "UnaryOp", op = node.op, operand = substitute(node.operand, name, value, depth + 1) }
  elseif k == "Ternary" then
    return { k = "Ternary", cond = substitute(node.cond, name, value, depth + 1),
      yes = substitute(node.yes, name, value, depth + 1), no = substitute(node.no, name, value, depth + 1) }
  elseif k == "Member" then
    return { k = "Member", obj = substitute(node.obj, name, value, depth + 1), field = node.field }
  elseif k == "Index" then
    return { k = "Index", obj = substitute(node.obj, name, value, depth + 1),
      index = substitute(node.index, name, value, depth + 1) }
  elseif k == "Assign" then
    return { k = "Assign", target = node.target, value = substitute(node.value, name, value, depth + 1) }
  end
  return node
end

-- ---------------------------------------------------------------------------
-- Calls
-- ---------------------------------------------------------------------------

--- Evaluates the named arguments of a call: name -> value (nil when absent).
local function eval_named(node, params, ctx, depth)
  local args = {}
  local named = node.named
  if named then
    for key, arg in pairs(named) do args[key] = eval(arg, ctx, depth) end
  else
    for i = 1, #params do
      local p = params[i]
      local name = type(p) == "table" and p.name or p
      if node.args[i] ~= nil then args[name] = eval(node.args[i], ctx, depth) end
    end
  end
  return args
end

--- Arguments of a library function or action: an explicit null for an
--- optional parameter is left out, so its default applies.
local function call_args(node, def, ctx, depth)
  local args = eval_named(node, def.params, ctx, depth)
  for i = 1, #def.params do
    local p = def.params[i]
    if args[p.name] == null and not p.required then args[p.name] = nil end
  end
  return args
end

local function misses_required(args, def)
  for i = 1, #def.params do
    local p = def.params[i]
    local v = args[p.name]
    if p.required and (v == nil or v == null) and not p.has_default then return true end
  end
  return false
end

--- Checks a value against a schema at run time. Problems go to ctx.report as
--- runtime-error. `strict`: any problem gives INVALID.
local function check_runtime(value, schema, name, path, ctx, strict)
  local list = {}
  local cctx = { errors = list, limits = nil, partial = false, lib = ctx.lib }
  local checked = library.check(value, schema, name, path, cctx)
  for i = 1, #list do
    if ctx.report then ctx.report("runtime-error", "@" .. name .. ": " .. list[i].message) end
  end
  if strict and #list > 0 then return INVALID end
  return checked
end

local function args_object(args, def)
  local o = js.object()
  for i = 1, #def.params do
    local key = def.params[i].name
    if args[key] ~= nil then js.set(o, key, args[key]) end
  end
  return o
end

local function call_function(name, def, node, ctx, depth)
  local impl = ctx.functions and ctx.functions[name]
  if impl == nil then return null end
  local raw = call_args(node, def, ctx, depth)
  if misses_required(raw, def) then return null end
  local checked = check_runtime(args_object(raw, def), def.schema, name, "", ctx, false)
  if checked == INVALID then return null end
  local plain = {}
  for _, key in ipairs(checked.keys) do plain[key] = checked.vals[key] end
  local ok, result = pcall(impl, plain)
  if not ok then
    if ctx.report then ctx.report("runtime-error", "@" .. name .. " threw: " .. tostring(result)) end
    return null
  end
  if type(result) == "number" then result = num(result) end
  if def.returns == nil then return nn(result) end
  local r = check_runtime(nn(result), def.returns, name, "/returns", ctx, false)
  if r == INVALID then return null end
  return nn(r)
end

--- Steps of evaluated values: plans give their steps, a legacy action object
--- ({type = "continue_conversation" | "open_url", ...}) gives one step, other
--- values are dropped.
local function flatten(list)
  local steps = {}
  for i = 1, #list do
    local v = list[i]
    if js.is_plan(v) then
      for j = 1, #v.steps do steps[#steps + 1] = v.steps[j] end
    elseif js.is_object(v) then
      local t = js.get(v, "type")
      if t == "continue_conversation" then
        local msg = js.get(v, "message")
        steps[#steps + 1] = { type = t, message = msg == nil and "" or js.to_string(msg),
          context = js.get(v, "context") }
      elseif t == "open_url" then
        local url = js.get(v, "url")
        steps[#steps + 1] = { type = t, url = (url == nil or url == null) and "" or js.to_string(url) }
      end
    end
  end
  return steps
end

local function eval_step(node, ctx, depth)
  local name = node.name
  local args = node.args
  if name == "Action" then
    local list = args[1] and eval(args[1], ctx, depth) or nil
    if not js.is_array(list) then return js.plan({}) end
    return js.plan(flatten(list))
  end
  local step
  if name == "ToAssistant" then
    local a = eval_named(node, CALLS.ToAssistant.params, ctx, depth)
    local msg = a.message
    local context = a.context
    if context == null then context = nil end
    step = { type = "continue_conversation",
      message = (msg == nil or msg == null) and "" or js.to_string(msg), context = context }
  elseif name == "OpenUrl" then
    local a = eval_named(node, CALLS.OpenUrl.params, ctx, depth)
    local url = a.url
    step = { type = "open_url", url = (url == nil or url == null) and "" or js.to_string(url) }
  elseif name == "Run" then
    local r = args[1]
    if r and r.k == "RuntimeRef" then
      step = { type = "run", statement_id = r.n, ref_type = r.ref_type }
    end
  elseif name == "Set" then
    if #args >= 2 and args[1].k == "StateRef" then
      step = { type = "set", target = args[1].n, value_ast = args[2] }
    end
  elseif name == "Reset" then
    local targets = {}
    for i = 1, #args do
      if args[i].k == "StateRef" then targets[#targets + 1] = args[i].n end
    end
    if #targets > 0 then step = { type = "reset", targets = targets } end
  end
  return js.plan(step and { step } or {})
end

local function eval_custom_action(name, def, node, ctx, depth)
  local raw = call_args(node, def, ctx, depth)
  if misses_required(raw, def) then return js.plan({}) end
  local params = check_runtime(args_object(raw, def), def.schema, name, "", ctx, true)
  if params == INVALID then return js.plan({}) end
  return js.plan({ { type = "custom_action", name = name, params = params } })
end

local function eval_each(node, ctx, depth)
  local args = node.args
  local out = js.array()
  if #args < 3 then return out end
  local arr = eval(args[1], ctx, depth)
  if not js.is_array(arr) then return out end
  local var = args[2]
  local name = (var.k == "Ref" and var.n) or (var.k == "Str" and var.v) or nil
  if not name then return out end
  local budget = ctx.budget
  local max_each = budget and budget.max_each or errors.LIMITS.max_each
  for i = 1, #arr do
    if i > max_each then
      if budget then budget.limit_hit = "max_each" end
      break
    end
    local item = arr[i]
    local template = substitute(args[3], name, item, 0)
    local parent = ctx
    local child = setmetatable({
      resolve_ref = function(n)
        if n == name then return item end
        return parent.resolve_ref(n)
      end,
    }, { __index = parent })
    out[#out + 1] = nn(eval(template, child, depth))
  end
  return out
end

--- A component call in a computed expression: an element whose props are
--- evaluated now. A bare `$name` in a bindable prop is a binding.
local function eval_component(node, ctx, depth)
  local comp = ctx.lib and ctx.lib.components[node.name]
  local bindable = comp and comp.bindable or {}
  local props = js.object()
  for i = 1, #node.mapped do
    local key, arg = node.mapped[i][1], node.mapped[i][2]
    local v
    if arg.k == "StateRef" then
      if bindable[key] then v = js.binding(arg.n) else v = nn(ctx.get_state(arg.n)) end
    else
      v = nn(eval(arg, ctx, depth))
      if js.is_binding(v) and not bindable[key] then v = nn(ctx.get_state(v.target)) end
    end
    js.set(props, key, v)
  end
  return js.element({ type = node.name, props = props, evaluated = true,
    component_id = node.component_id })
end

local function eval_comp(node, ctx, depth)
  local name = node.name
  local def = CALLS[name]
  if def then
    if def.kind == "function" then
      if name == "Each" then return eval_each(node, ctx, depth) end
      return nn(F[name](eval_named(node, def.params, ctx, depth)))
    end
    return eval_step(node, ctx, depth)
  end
  local lib = ctx.lib
  if lib then
    local fdef = lib.functions[name]
    if fdef then return call_function(name, fdef, node, ctx, depth) end
    local adef = lib.actions[name]
    if adef then return eval_custom_action(name, adef, node, ctx, depth) end
  end
  if node.mapped then return eval_component(node, ctx, depth) end
  return null
end

-- ---------------------------------------------------------------------------
-- Operators, member access
-- ---------------------------------------------------------------------------

local function member(obj, field)
  if obj == nil or obj == null then return null end
  if js.is_array(obj) then
    if field == "length" then return num(#obj) end
    local out = js.array()
    for i = 1, #obj do out[i] = nn(js.property(obj[i], field)) end
    return out
  end
  return js.property(obj, field)
end
evaluate.member = member

local function index(obj, idx)
  if obj == nil or obj == null or idx == nil or idx == null then return null end
  if js.is_array(obj) then
    local i = to_number(idx)
    if i == i and i >= 0 and i == math.floor(i) and i < #obj then return obj[i + 1] end
    return nil
  end
  if js.is_object(obj) then return js.property(obj, js.to_string(idx)) end
  return nil
end

local function binop(op, left, right)
  if op == "+" then
    if type(left) == "string" or type(right) == "string" then
      local l = (left == nil or left == null) and "" or js.to_string(left)
      local r = (right == nil or right == null) and "" or js.to_string(right)
      return l .. r
    end
    return to_number(left) + to_number(right)
  elseif op == "-" then return to_number(left) - to_number(right)
  elseif op == "*" then return to_number(left) * to_number(right)
  elseif op == "/" then
    local d = to_number(right)
    if d == 0 then return 0.0 end
    return to_number(left) / d
  elseif op == "%" then
    local d = to_number(right)
    if d == 0 then return 0.0 end
    return js.remainder(to_number(left), d)
  elseif op == "==" then return js.loose_equal(left, right)
  elseif op == "!=" then return not js.loose_equal(left, right)
  elseif op == ">" then return to_number(left) > to_number(right)
  elseif op == "<" then return to_number(left) < to_number(right)
  elseif op == ">=" then return to_number(left) >= to_number(right)
  elseif op == "<=" then return to_number(left) <= to_number(right)
  end
  return null
end

-- ---------------------------------------------------------------------------
-- eval
-- ---------------------------------------------------------------------------

--- Evaluates an AST node. Returns a value (nil means undefined).
eval = function(node, ctx, depth)
  depth = (depth or 0) + 1
  local budget = ctx.budget
  if budget then
    budget.steps = budget.steps + 1
    if budget.steps > budget.max_steps then
      budget.limit_hit = budget.limit_hit or "max_steps"
      return null
    end
  end
  if depth > MAX_EVAL_DEPTH then
    if budget then budget.limit_hit = budget.limit_hit or "max_depth" end
    return null
  end
  local k = node.k
  if k == "Str" or k == "Num" or k == "Bool" or k == "Value" then return node.v end
  if k == "Null" or k == "Ph" then return null end
  if k == "StateRef" then return nn(ctx.get_state(node.n)) end
  if k == "Ref" or k == "RuntimeRef" then return nn(ctx.resolve_ref(node.n)) end
  if k == "Arr" then
    local out = js.array()
    for i = 1, #node.els do
      local e = node.els[i]
      if e.k ~= "Ph" then out[#out + 1] = nn(eval(e, ctx, depth)) end
    end
    return out
  end
  if k == "Obj" then
    local o = js.object()
    for i = 1, #node.entries do
      local key = node.entries[i][1]
      js.set(o, key, nn(eval(node.entries[i][2], ctx, depth)))
    end
    return o
  end
  if k == "Comp" then return eval_comp(node, ctx, depth) end
  if k == "BinOp" then
    local op = node.op
    if op == "&&" then
      local l = eval(node.left, ctx, depth)
      if truthy(l) then return eval(node.right, ctx, depth) end
      return l
    end
    if op == "||" then
      local l = eval(node.left, ctx, depth)
      if truthy(l) then return l end
      return eval(node.right, ctx, depth)
    end
    return binop(op, eval(node.left, ctx, depth), eval(node.right, ctx, depth))
  end
  if k == "UnaryOp" then
    local v = eval(node.operand, ctx, depth)
    if node.op == "!" then return not truthy(v) end
    return -to_number(v)
  end
  if k == "Ternary" then
    if truthy(eval(node.cond, ctx, depth)) then return eval(node.yes, ctx, depth) end
    return eval(node.no, ctx, depth)
  end
  if k == "Member" then return member(eval(node.obj, ctx, depth), node.field) end
  if k == "Index" then return index(eval(node.obj, ctx, depth), eval(node.index, ctx, depth)) end
  if k == "Assign" then
    local b = js.binding(node.target)
    b.expr = node.value
    return b
  end
  return null
end

--- Evaluates one node with a fresh budget when ctx has none.
function evaluate.eval(node, ctx)
  if ctx.budget == nil then
    local limits = errors.limits(ctx.limits)
    ctx.budget = { steps = 0, max_steps = limits.max_steps, max_each = limits.max_each }
  end
  return eval(node, ctx, 0)
end

-- ---------------------------------------------------------------------------
-- State defaults (spec 5.1)
-- ---------------------------------------------------------------------------

local function only_builtin_functions(node)
  local ok = true
  parser.walk(node, function(n)
    if n.k == "Comp" then
      local def = CALLS[n.name]
      if not def or def.kind ~= "function" then ok = false end
    end
  end)
  return ok
end

--- The value of a state default: evaluated once, with built-in functions
--- only, reading the defaults declared before it. Query results read null.
function evaluate.state_default(value, declared, limits, depth)
  depth = depth or 0
  if depth > 200 then return null end
  local kind = js.kind(value)
  if kind == "ast" then
    if not only_builtin_functions(value) then return null end
    local ctx = {
      get_state = function(name) return declared[name] end,
      resolve_ref = function() return null end,
      limits = limits,
    }
    return nn(evaluate.eval(value, ctx))
  end
  if kind == "array" then
    local out = js.array()
    for i = 1, #value do out[i] = evaluate.state_default(value[i], declared, limits, depth + 1) end
    return out
  end
  if kind == "object" then
    local out = js.object()
    for _, key in ipairs(value.keys) do
      js.set(out, key, evaluate.state_default(value.vals[key], declared, limits, depth + 1))
    end
    return out
  end
  return value
end

-- ---------------------------------------------------------------------------
-- The tree (spec 5.2 bindings, 8.2 runtime errors)
-- ---------------------------------------------------------------------------

local eval_element

local function eval_prop(value, ctx, bindable, depth)
  if depth > 1000 then
    if ctx.budget then ctx.budget.limit_hit = ctx.budget.limit_hit or "max_depth" end
    return null
  end
  local kind = js.kind(value)
  if kind == "undefined" or kind == "null" or kind == "string" or kind == "number"
    or kind == "boolean" or kind == "plan" then
    return value
  end
  if kind == "binding" then
    if bindable then return value end
    return nn(ctx.get_state(value.target))
  end
  if kind == "ast" then
    if value.k == "StateRef" and bindable then return js.binding(value.n) end
    local r = nn(eval(value, ctx, 0))
    if js.is_element(r) then return eval_element(r, ctx, depth + 1) end
    if js.is_array(r) then
      local out = js.array()
      for i = 1, #r do
        local item = r[i]
        if js.is_element(item) then item = eval_element(item, ctx, depth + 1) end
        out[i] = item
      end
      return out
    end
    if js.is_binding(r) and not bindable then return nn(ctx.get_state(r.target)) end
    return r
  end
  if kind == "array" then
    local out = js.array()
    for i = 1, #value do out[i] = eval_prop(value[i], ctx, bindable, depth + 1) end
    return out
  end
  if kind == "element" then return eval_element(value, ctx, depth + 1) end
  if kind == "object" then
    local nested = false
    for _, key in ipairs(value.keys) do
      if type(value.vals[key]) == "table" and value.vals[key] ~= null then nested = true; break end
    end
    if not nested then return value end
    local out = js.object()
    for _, key in ipairs(value.keys) do
      js.set(out, key, eval_prop(value.vals[key], ctx, bindable, depth + 1))
    end
    return out
  end
  return value
end

eval_element = function(el, ctx, depth)
  if el.evaluated or el.dynamic == false then return el end
  local comp = ctx.lib and ctx.lib.components[el.type]
  local bindable = comp and comp.bindable or {}
  local props = js.object()
  local outer_report = ctx.report
  local key = ""
  local prop_ctx = setmetatable({
    report = function(code, msg)
      if ctx.runtime_errors then
        errors.push(ctx.runtime_errors, ctx.limits, code, {
          source = "runtime", component = el.type, statementId = el.statement_id,
          message = 'Evaluating prop "' .. key .. '" on ' .. el.type .. " failed: " .. msg,
          hint = 'Check the expression used for prop "' .. key .. '"',
        })
      elseif outer_report then
        outer_report(code, msg)
      end
    end,
  }, { __index = ctx })
  for _, k in ipairs(el.props.keys) do
    key = k
    local raw = el.props.vals[k]
    local ok, v = pcall(eval_prop, raw, prop_ctx, bindable[k] == true, depth)
    if not ok then
      prop_ctx.report("runtime-error", tostring(v))
      v = raw
    end
    js.set(props, k, v)
  end
  return js.element({ type = el.type, props = props, evaluated = true,
    statement_id = el.statement_id, component_id = el.component_id })
end

--- Evaluates the program's tree (spec 2.2 entry, 5.2, 8.2).
--- opts: get_state(name), resolve_ref(name) (default: query defaults and idle
--- mutations), functions, limits. Returns the evaluated root element (or nil)
--- and the list of runtime errors.
function evaluate.tree(program, opts)
  opts = opts or {}
  local limits = errors.limits(opts.limits)
  local runtime_errors = {}
  local ctx = {
    lib = program.lib,
    functions = opts.functions,
    limits = limits,
    runtime_errors = runtime_errors,
    budget = { steps = 0, max_steps = limits.max_steps, max_each = limits.max_each },
  }
  ctx.get_state = opts.get_state or function(name)
    return program.state and program.state.vals[name]
  end
  ctx.resolve_ref = opts.resolve_ref or function(name)
    return evaluate.default_ref(program, name, ctx)
  end
  local root = nil
  local ok, err = pcall(function()
    if program.root then
      root = eval_element(program.root, ctx, 0)
    elseif program.root_expression then
      local v = eval(program.root_expression, ctx, 0)
      if js.is_element(v) then
        root = eval_element(v, ctx, 0)
      else
        errors.push(runtime_errors, limits, "no-root", {
          source = "runtime", statementId = program.entry or "root",
          reason = "not-component",
        })
      end
    end
  end)
  if not ok then
    errors.push(runtime_errors, limits, "runtime-error", { source = "runtime", detail = tostring(err) })
    root = nil
  end
  if ctx.budget.limit_hit then
    errors.push(runtime_errors, limits, "x-limit-exceeded", { source = "runtime", limit = ctx.budget.limit_hit })
  end
  return root, runtime_errors
end

--- A reference to a query reads its defaults until a result arrives; a
--- mutation reads {status = "idle", data = null, error = null} (spec 6.1, 6.2).
function evaluate.default_ref(program, name, ctx)
  local q = program.query_map and program.query_map[name]
  if q then
    if q.defaults then return eval(q.defaults, ctx, 0) end
    return null
  end
  if program.mutation_map and program.mutation_map[name] then
    local o = js.object()
    js.set(o, "status", "idle")
    js.set(o, "data", null)
    js.set(o, "error", null)
    return o
  end
  return null
end

--- Evaluates a node against a program, as the tree does (for action values).
function evaluate.in_program(node, program, opts)
  opts = opts or {}
  local limits = errors.limits(opts.limits)
  local ctx = {
    lib = program.lib, functions = opts.functions, limits = limits,
    budget = { steps = 0, max_steps = limits.max_steps, max_each = limits.max_each },
  }
  ctx.get_state = opts.get_state or function(name)
    return program.state and program.state.vals[name]
  end
  ctx.resolve_ref = opts.resolve_ref or function(name)
    return evaluate.default_ref(program, name, ctx)
  end
  local ok, v = pcall(eval, node, ctx, 0)
  if not ok then return null end
  return nn(v)
end

return evaluate
