-- Test harness shared by tests/conformance.lua and tests/stream_split.lua.
--
-- Loads the pinned fixtures (tests/fixtures/openui-1.0), runs a case through
-- the core, and builds the canonical JSON record of the fixtures README:
-- root (the summarized tree), errors ({code, statementId}), errorObjects,
-- unresolved, orphans, incomplete, state, statements. Compares records with
-- the README's rules. Test code may do I/O; the core never does.

local harness = {}

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end

harness.TESTS = script_dir()
harness.ROOT = harness.TESTS .. "/.."
harness.FIXTURES = harness.TESTS .. "/fixtures/openui-1.0"
package.path = harness.ROOT .. "/core/?.lua;" .. harness.ROOT .. "/core/?/init.lua;" .. package.path

-- The Clay layout module (tools/clay/build.sh mac) built for this runtime:
-- build/clay/luajit for LuaJIT, build/clay/lua for Lua 5.5, build/clay/lua54
-- for Lua 5.4 (tools/clay/build.sh lua54). Another Lua gets
-- none (a module built for another Lua must never be loaded), and the e-ink
-- layout then draws error cards (adapters/eink/clay.lua).
harness.CLAY_BUILD = jit and "luajit" or (_VERSION == "Lua 5.5" and "lua")
  or (_VERSION == "Lua 5.4" and "lua54") or nil
if harness.CLAY_BUILD then
  package.cpath = harness.ROOT .. "/build/clay/" .. harness.CLAY_BUILD .. "/?.so;" .. package.cpath
end

local openui = require("openui")
local js, json = openui.js, openui.json
local null = js.null
harness.openui = openui

function harness.read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function lines_of(cmd)
  local p = io.popen(cmd)
  local out = {}
  for line in p:lines() do out[#out + 1] = line end
  p:close()
  return out
end

--- Case folders found on disk: { "area/NNN-name", ... } sorted.
function harness.case_dirs()
  local out = {}
  for _, line in ipairs(lines_of("cd '" .. harness.FIXTURES .. "' && find . -mindepth 2 -maxdepth 2 -type d | sort")) do
    out[#out + 1] = line:gsub("^%./", "")
  end
  return out
end

--- Cases listed in the area README tables: { "area/NNN-name", ... }.
function harness.listed_cases()
  local out = {}
  for _, area in ipairs(lines_of("cd '" .. harness.FIXTURES .. "' && find . -mindepth 1 -maxdepth 1 -type d | sort")) do
    area = area:gsub("^%./", "")
    local readme = harness.read(harness.FIXTURES .. "/" .. area .. "/README.md") or ""
    for name in readme:gmatch("\n| (%d%d%d%-[%w%-]+)") do out[#out + 1] = area .. "/" .. name end
  end
  table.sort(out)
  return out
end

--- Files of a case folder: name -> text.
function harness.case_files(id)
  local files = {}
  for _, name in ipairs({ "input.oui", "chunks.json", "patch.oui", "expected.json",
    "interactions.json", "validation.json" }) do
    files[name] = harness.read(harness.FIXTURES .. "/" .. id .. "/" .. name)
  end
  return files
end

local lib_text = harness.read(harness.FIXTURES .. "/library.json")
local lib_spec = assert(json.decode(lib_text), "library.json does not decode")
harness.lib = assert(openui.library(lib_spec))

-- Action param order for summaries, from library.json.
local action_params = {}
do
  local acts = js.get(js.get(lib_spec, "schema"), "actions")
  if acts then
    for _, name in ipairs(acts.keys) do
      local props = js.get(js.get(acts.vals[name], "params"), "properties")
      action_params[name] = props and props.keys or {}
    end
  end
end

--- The library function the fixtures README asks a runner to supply.
harness.functions = {
  Upper = function(args)
    local t = args.text
    if t == nil or t == null then t = "" end
    return string.upper(js.to_string(t))
  end,
}

-- ---------------------------------------------------------------------------
-- Summary (fixtures README, "How the tree is summarized")
-- ---------------------------------------------------------------------------

local summarize

local function arr(t) return js.array(t) end

local function summarize_action(s, ev)
  local o = js.object()
  if s.type == "continue_conversation" then
    js.set(o, "action", "ToAssistant")
    if s.context == nil or s.context == null then
      js.set(o, "args", arr({ s.message }))
    else
      js.set(o, "args", arr({ s.message, summarize(s.context, ev) }))
    end
  elseif s.type == "open_url" then
    js.set(o, "action", "OpenUrl")
    js.set(o, "args", arr({ s.url }))
  elseif s.type == "set" then
    js.set(o, "action", "Set")
    local v = s.value_ast and ev(s.value_ast) or null
    js.set(o, "args", arr({ s.target, summarize(v, ev) }))
  elseif s.type == "reset" then
    js.set(o, "action", "Reset")
    local t = {}
    for i = 1, #s.targets do t[i] = s.targets[i] end
    js.set(o, "args", arr(t))
  elseif s.type == "run" then
    js.set(o, "action", "Run")
    js.set(o, "args", arr({ s.statement_id }))
  else
    js.set(o, "action", s.name)
    local keys = action_params[s.name] or (s.params and s.params.keys) or {}
    local args = {}
    for i = 1, #keys do
      args[i] = summarize(s.params and js.get(s.params, keys[i]), ev)
    end
    js.set(o, "args", arr(args))
  end
  return o
end

summarize = function(v, ev)
  local kind = js.kind(v)
  if kind == "undefined" or kind == "null" then return null end
  if kind == "string" or kind == "number" or kind == "boolean" then return v end
  if kind == "array" then
    local out = {}
    for i = 1, #v do out[i] = summarize(v[i], ev) end
    return arr(out)
  end
  if kind == "element" then
    local o, props = js.object(), js.object()
    js.set(o, "type", v.type)
    for _, k in ipairs(v.props.keys) do
      local sv = summarize(v.props.vals[k], ev)
      if sv ~= null then js.set(props, k, sv) end
    end
    js.set(o, "props", props)
    return o
  end
  if kind == "plan" then
    local o = js.object()
    local acts = {}
    for i = 1, #v.steps do acts[i] = summarize_action(v.steps[i], ev) end
    js.set(o, "actions", arr(acts))
    return o
  end
  if kind == "binding" then
    local o = js.object()
    js.set(o, "$binding", v.target)
    return o
  end
  if kind == "object" then
    local o = js.object()
    for _, k in ipairs(v.keys) do js.set(o, k, summarize(v.vals[k], ev)) end
    return o
  end
  return null
end
harness.summarize = summarize

--- JSON round trip, as the reference runner does (NaN and Infinity become null).
local function jsonify(v)
  return json.decode(json.encode(v))
end
harness.jsonify = jsonify

--- The canonical record of a program at stream end.
function harness.canonical(program, statements)
  local opts = { functions = harness.functions }
  local tree, runtime_errors = openui.evaluate(program, opts)
  local evaluate = require("openui.evaluate")
  local ev = function(ast) return evaluate.in_program(ast, program, opts) end
  local rec = js.object()
  js.set(rec, "root", jsonify(summarize(tree, ev)))
  local errs, objs = {}, {}
  local all = {}
  for _, e in ipairs(program.errors) do all[#all + 1] = e end
  for _, e in ipairs(runtime_errors) do all[#all + 1] = e end
  for _, e in ipairs(all) do
    local o = js.object()
    js.set(o, "code", e.code)
    if e.statementId then js.set(o, "statementId", e.statementId) end
    errs[#errs + 1] = o
    local full = js.object()
    for _, k in ipairs({ "source", "code", "statementId", "component", "path", "severity" }) do
      if e[k] ~= nil then js.set(full, k, e[k]) end
    end
    objs[#objs + 1] = full
  end
  js.set(rec, "errors", arr(errs))
  js.set(rec, "errorObjects", arr(objs))
  local unres = {}
  for i, n in ipairs(program.unresolved) do unres[i] = n end
  js.set(rec, "unresolved", arr(unres))
  local orphans = {}
  for i, n in ipairs(program.orphans) do orphans[i] = n end
  js.set(rec, "orphans", arr(orphans))
  js.set(rec, "incomplete", program.incomplete == true)
  js.set(rec, "state", jsonify(summarize(program.state, ev)))
  if statements then js.set(rec, "statements", arr(statements)) end
  rec.tree = tree
  return rec
end

-- ---------------------------------------------------------------------------
-- Comparison (fixtures README, "Comparison")
-- ---------------------------------------------------------------------------

local function same(a, b)
  if a == nil then a = null end
  if b == nil then b = null end
  local ka, kb = js.kind(a), js.kind(b)
  if ka ~= kb then return false end
  if ka == "array" then
    if #a ~= #b then return false end
    for i = 1, #a do if not same(a[i], b[i]) then return false end end
    return true
  end
  if ka == "object" then
    if #a.keys ~= #b.keys then return false end
    for _, k in ipairs(a.keys) do
      if b.vals[k] == nil or not same(a.vals[k], b.vals[k]) then return false end
    end
    return true
  end
  if ka == "null" then return true end
  return a == b
end
harness.same = same

--- Each expected entry claims one actual entry that agrees on the keys it
--- lists; entries listing more keys go first.
local function claims(expected, actual)
  local pool = {}
  for i = 1, #actual do pool[i] = actual[i] end
  local order = {}
  for i = 1, #expected do order[i] = expected[i] end
  table.sort(order, function(x, y) return #x.keys > #y.keys end)
  for _, e in ipairs(order) do
    local found = nil
    for i, a in ipairs(pool) do
      local ok = true
      for _, k in ipairs(e.keys) do
        local av = a.vals[k]
        if av == nil then av = null end
        if not same(e.vals[k], av) then ok = false; break end
      end
      if ok then found = i; break end
    end
    if not found then return false end
    table.remove(pool, found)
  end
  return true
end

local function as_set(list)
  local seen, out = {}, {}
  for i = 1, #list do
    if not seen[list[i]] then seen[list[i]] = true; out[#out + 1] = list[i] end
  end
  table.sort(out)
  return js.array(out)
end

local COMPARE = {
  { "root", same },
  { "errors", function(w, g) return #w == #g and claims(w, g) end },
  { "unresolved", function(w, g) return same(as_set(w), as_set(g)) end },
  { "orphans", function(w, g) return same(as_set(w), as_set(g)) end },
  { "incomplete", same },
  { "state", same, true },
  { "statements", same, true },
  { "errorObjects", claims, true },
}

local function short(v)
  local s = json.encode(v)
  if #s > 600 then s = s:sub(1, 600) .. "..." end
  return s
end

--- Compares an expected record with an actual one. Returns a list of diffs.
function harness.compare(expected, actual)
  local diffs = {}
  for _, c in ipairs(COMPARE) do
    local key, fn, optional = c[1], c[2], c[3]
    local want = js.get(expected, key)
    if want ~= nil or not optional then
      local got = js.get(actual, key)
      if want == nil then want = null end
      if got == nil then got = null end
      if not fn(want, got) then
        diffs[#diffs + 1] = key .. ": expected " .. short(want) .. ", got " .. short(got)
      end
    end
  end
  return diffs
end

--- A strict comparison of two actual records (stream against batch): every
--- key, errors as an exact multiset of code and statementId.
function harness.compare_strict(a, b)
  local diffs = {}
  for _, key in ipairs({ "root", "unresolved", "orphans", "incomplete", "state" }) do
    local x, y = js.get(a, key), js.get(b, key)
    if key == "unresolved" or key == "orphans" then x, y = as_set(x), as_set(y) end
    if not same(x, y) then diffs[#diffs + 1] = key .. ": " .. short(x) .. " vs " .. short(y) end
  end
  local function keys(errs)
    local out = {}
    for i = 1, #errs do
      out[i] = tostring(js.get(errs[i], "code")) .. "@" .. tostring(js.get(errs[i], "statementId"))
    end
    table.sort(out)
    return table.concat(out, ",")
  end
  local ea, eb = keys(js.get(a, "errors")), keys(js.get(b, "errors"))
  if ea ~= eb then diffs[#diffs + 1] = "errors: " .. ea .. " vs " .. eb end
  return diffs
end

--- Statement names of merged text: each line that starts with `name =`.
function harness.statement_names(text)
  local out = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local name, rest = line:match("^(%$?[A-Za-z0-9_]+)%s*=(.?)")
    if name and rest ~= "=" then out[#out + 1] = name end
  end
  return out
end

--- The program text of a case: input.oui, the joined chunks, or the merge.
function harness.case_text(files)
  if files["chunks.json"] then
    local chunks = json.decode(files["chunks.json"])
    return table.concat(chunks), chunks
  end
  if files["patch.oui"] then
    return openui.merge(files["input.oui"], files["patch.oui"])
  end
  return files["input.oui"]
end

return harness
