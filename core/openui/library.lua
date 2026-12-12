-- openui.library: the LibrarySpec and checking values against it.
--
-- Spec: prompt.md section 2 (LibrarySpec: `root`, `schema.properties`,
-- `$defs`, `functions`, `actions`, component signatures with
-- `$binding<...>` for bindable props), language.md 3.6 and 6.3 (argument
-- order is the key order of `params`), 8.2 and 8.4 (component validation:
-- type and enum checks, list props, component-only slots, the recovery rule
-- "default, else drop the optional prop or array item, else drop the
-- component").
--
-- `library.compile(spec)` turns a decoded LibrarySpec (openui.json objects)
-- into plain Lua tables. JSON Schema fragments become compiled schemas:
--   { type, enum (list), props (list of {name, schema}), prop_map,
--     required (set), items, options (anyOf/oneOf list), composite,
--     ref (component name), has_default, default }
-- `$ref`s to data definitions (ActionExpression, OpenUrl, ...) are inlined;
-- `$ref`s to components stay as `ref`.
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local builtins = require("openui.builtins")
local errors = require("openui.errors")

local library = {}

local null = js.null
local get = js.get

--- Marker returned by `check` when a value is invalid and has no fallback.
library.INVALID = setmetatable({}, { __name = "openui.invalid" })
local INVALID = library.INVALID

-- ---------------------------------------------------------------------------
-- Compiling the LibrarySpec
-- ---------------------------------------------------------------------------

local function ref_name(ref)
  return ref:match("([^/]+)$")
end

local compile_schema

compile_schema = function(node, defs, inlining, depth)
  if not js.is_object(node) or depth > 64 then return nil end
  local ref = get(node, "$ref")
  if type(ref) == "string" then
    if defs[ref] ~= nil and not inlining[ref] then
      local merged = js.copy_object(defs[ref])
      for _, k in ipairs(node.keys) do
        if k ~= "$ref" then js.set(merged, k, node.vals[k]) end
      end
      local next_inlining = {}
      for k in pairs(inlining) do next_inlining[k] = true end
      next_inlining[ref] = true
      return compile_schema(merged, defs, next_inlining, depth + 1)
    end
  end
  local s = {}
  if type(ref) == "string" then
    s.ref = ref_name(ref)
    s.composite = true
  end
  local t = get(node, "type")
  if type(t) == "string" then s.type = t end
  local enum = get(node, "enum")
  if js.is_array(enum) then
    s.enum = {}
    for i = 1, #enum do s.enum[i] = enum[i] end
  elseif get(node, "const") ~= nil then
    s.enum = { get(node, "const") }
  end
  local default = get(node, "default")
  if default ~= nil then
    s.has_default = true
    s.default = default
  end
  local props = get(node, "properties")
  if js.is_object(props) then
    s.props, s.prop_map = {}, {}
    for _, k in ipairs(props.keys) do
      local sub = compile_schema(props.vals[k], defs, inlining, depth + 1) or {}
      s.props[#s.props + 1] = { name = k, schema = sub }
      s.prop_map[k] = sub
    end
  end
  local required = get(node, "required")
  if js.is_array(required) then
    s.required, s.required_list = {}, {}
    for i = 1, #required do
      local k = required[i]
      if type(k) == "string" and not s.required[k] then
        s.required[k] = true
        s.required_list[#s.required_list + 1] = k
      end
    end
  end
  local items = get(node, "items")
  if js.is_object(items) then s.items = compile_schema(items, defs, inlining, depth + 1) end
  local options = get(node, "anyOf") or get(node, "oneOf")
  if js.is_array(options) then
    s.options = {}
    for i = 1, #options do
      s.options[#s.options + 1] = compile_schema(options[i], defs, inlining, depth + 1) or {}
    end
    s.composite = true
  end
  if get(node, "allOf") ~= nil then s.composite = true end
  return s
end

--- Parameters of an object schema in key order:
--- { name, required, has_default, default, schema }.
local function compile_params(def, defs)
  local params = {}
  if not js.is_object(def) then return params end
  local props = get(def, "properties")
  local required = get(def, "required")
  local req = {}
  if js.is_array(required) then
    for i = 1, #required do req[required[i]] = true end
  end
  if js.is_object(props) then
    for _, k in ipairs(props.keys) do
      local schema = compile_schema(props.vals[k], defs, {}, 0)
      params[#params + 1] = {
        name = k,
        required = req[k] == true,
        has_default = schema ~= nil and schema.has_default or false,
        default = schema and schema.default,
        schema = schema,
      }
    end
  end
  return params
end

--- Compiles a decoded LibrarySpec. Returns the library table, or nil and a
--- message when the spec has no usable schema.
function library.compile(spec)
  if not js.is_object(spec) then return nil, "library spec is not an object" end
  local schema = get(spec, "schema")
  if not js.is_object(schema) then return nil, "library spec has no schema" end
  local lib = {
    root = type(get(spec, "root")) == "string" and get(spec, "root") or nil,
    components = {},
    component_names = {},
    functions = {},
    actions = {},
    calls = {},
  }
  local properties = get(schema, "properties")
  local all_defs = get(schema, "$defs")
  local is_component = {}
  if js.is_object(properties) then
    for _, name in ipairs(properties.keys) do is_component[name] = true end
  end
  -- Data definitions: every $def that is not a component.
  local defs = {}
  if js.is_object(all_defs) then
    for _, name in ipairs(all_defs.keys) do
      if not is_component[name] and not name:match("^__schema%d+$") then
        defs["#/$defs/" .. name] = all_defs.vals[name]
      end
    end
  end
  -- Bindable props come from the signatures: `name: $binding<...>`.
  local sigs = get(spec, "components")
  if js.is_object(all_defs) then
    for _, name in ipairs(all_defs.keys) do
      if is_component[name] then
        local bindable = {}
        local entry = js.is_object(sigs) and get(sigs, name)
        local sig = js.is_object(entry) and get(entry, "signature")
        if type(sig) == "string" then
          for prop in sig:gmatch("([A-Za-z0-9_]+)%??: %$binding<") do bindable[prop] = true end
        end
        lib.components[name] = {
          name = name,
          params = compile_params(all_defs.vals[name], defs),
          bindable = bindable,
        }
        lib.component_names[#lib.component_names + 1] = name
      end
    end
  end
  for name, def in pairs(builtins.CALLS) do lib.calls[name] = def end
  local fns = get(schema, "functions")
  if js.is_object(fns) then
    for _, name in ipairs(fns.keys) do
      local f = fns.vals[name]
      local returns = js.is_object(f) and get(f, "returns")
      local pjson = js.is_object(f) and get(f, "params")
      local entry = {
        kind = "function",
        params = compile_params(pjson, defs),
        schema = compile_schema(pjson, defs, {}, 0),
        returns = returns and compile_schema(returns, defs, {}, 0) or nil,
      }
      lib.functions[name] = entry
      lib.calls[name] = entry
    end
  end
  local acts = get(schema, "actions")
  if js.is_object(acts) then
    for _, name in ipairs(acts.keys) do
      local a = acts.vals[name]
      local pjson = js.is_object(a) and get(a, "params")
      local entry = {
        kind = "action",
        params = compile_params(pjson, defs),
        schema = compile_schema(pjson, defs, {}, 0),
      }
      lib.actions[name] = entry
      lib.calls[name] = entry
    end
  end
  return lib
end

--- The positional signature of a call for hints: `Metric(label*, value*)`.
function library.signature(name, params)
  local parts = {}
  for i = 1, #params do
    parts[i] = params[i].required and (params[i].name .. "*") or params[i].name
  end
  return name .. "(" .. table.concat(parts, ", ") .. ")"
end

-- ---------------------------------------------------------------------------
-- Checking values (spec 8.2, 8.4)
-- ---------------------------------------------------------------------------

local function js_type(v)
  if js.is_array(v) then return "array" end
  return js.typeof(v)
end

local function report(ctx, component, path, code, fields)
  fields = fields or {}
  fields.component = component
  fields.path = path
  fields.statementId = ctx.current
  errors.push(ctx.errors, ctx.limits, code, fields)
end
library.report = report

--- The default of an invalid value: the schema default if any, INVALID for a
--- required edge, nil (remove) for an optional one.
function library.resolve_invalid(required, has_default, default)
  if has_default then return default end
  if required then return INVALID end
  return nil
end
local resolve_invalid = library.resolve_invalid

local function scalar_info(s)
  if s.enum then return nil, s.enum end
  local t = s.type
  if t == "string" then return "string" end
  if t == "number" or t == "integer" then return "number" end
  if t == "boolean" then return "boolean" end
  return nil
end

local function slot_refs(s)
  local opts = s.options or { s }
  local names = {}
  for i = 1, #opts do names[i] = opts[i].ref or false end
  return names
end

local function only_component_slot(s, lib)
  local names = slot_refs(s)
  if #names == 0 then return false end
  for i = 1, #names do
    if not names[i] or not lib.components[names[i]] then return false end
  end
  return true
end

local check

local function check_object(value, s, component, path, ctx)
  if not js.is_object(value) then
    report(ctx, component, path, "type-mismatch", { expected = "object", actual = js_type(value) })
    return INVALID
  end
  local out = nil
  local invalid = false
  local required = s.required or {}
  local prop_map = s.prop_map or {}
  if not ctx.partial and s.required then
    for _, k in ipairs(s.required_list) do
      local v = value.vals[k]
      if v == nil or v == null then
        local sub = prop_map[k]
        if sub and sub.has_default then
          out = out or js.copy_object(value)
          js.set(out, k, sub.default)
        else
          report(ctx, component, path .. "/" .. k, v == nil and "missing-required" or "null-required")
          invalid = true
        end
      end
    end
  end
  for _, p in ipairs(s.props or {}) do
    local k = p.name
    local v = value.vals[k]
    if v ~= nil then
      local nxt = check(v, p.schema, component, path .. "/" .. k, ctx)
      local skip = false
      if nxt == INVALID then
        nxt = resolve_invalid(required[k], p.schema.has_default, p.schema.default)
        if nxt == INVALID then
          invalid = true
          skip = true
        end
      end
      if not skip and nxt ~= v then
        out = out or js.copy_object(value)
        js.set(out, k, nxt)
      end
    end
  end
  if invalid then return INVALID end
  return out or value
end

local function check_array(value, s, component, path, ctx)
  if not js.is_array(value) then
    report(ctx, component, path, "type-mismatch", { expected = "array", actual = js_type(value) })
    return INVALID
  end
  local items = s.items
  if items == nil then return value end
  local out = nil
  for i = 1, #value do
    local v = value[i]
    local nxt = check(v, items, component, path .. "/" .. (i - 1), ctx)
    if nxt ~= v and out == nil then
      out = js.array()
      for j = 1, i - 1 do out[j] = value[j] end
    end
    if out and nxt ~= INVALID and nxt ~= nil then out[#out + 1] = nxt end
  end
  return out or value
end

--- Checks a materialized value against a compiled schema (spec 8.4). Reports
--- each problem through `ctx` ({errors, limits, current, partial, lib}) and
--- returns the value, a cleaned copy, or INVALID. Never changes `value`.
--- Null, nil and parser nodes (computed later) pass.
check = function(value, s, component, path, ctx)
  if s == nil or value == nil or value == null then return value end
  local kind = js.kind(value)
  if kind == "ast" then return value end
  if kind == "element" then
    if s.composite then return value end
    if s.type or s.enum then
      report(ctx, component, path, "type-mismatch", {
        expected = s.type or "a literal value", actual = 'component "' .. value.type .. '"',
      })
      return INVALID
    end
    return value
  end
  if s.composite then
    if not only_component_slot(s, ctx.lib) then return value end
    report(ctx, component, path, "type-mismatch", {
      expected = "a component", actual = kind == "object" and "plain object" or js_type(value),
    })
    return INVALID
  end
  if s.type == "object" then return check_object(value, s, component, path, ctx) end
  if s.type == "array" then return check_array(value, s, component, path, ctx) end
  local expected, enum = scalar_info(s)
  if expected == nil and enum == nil then return value end
  local actual = js.typeof(value)
  if enum then
    if ctx.partial then return value end
    if actual ~= "string" and actual ~= "number" and actual ~= "boolean" then return value end
    for i = 1, #enum do
      if js.same_value_zero(enum[i], value) then return value end
    end
    report(ctx, component, path, "type-mismatch", { expected = "one of the enum values", actual = js.to_string(value) })
    return INVALID
  end
  if expected ~= actual then
    report(ctx, component, path, "type-mismatch", { expected = expected, actual = js_type(value) })
    return INVALID
  end
  return value
end
library.check = check

return library
