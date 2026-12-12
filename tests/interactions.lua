-- OpenUI 1.0 conformance runner, level 2 (interactions.json).
--
-- Usage: luajit tests/interactions.lua [filter]
--        lua tests/interactions.lua [filter]
-- Mounts each case that has interactions.json through the session API
-- (openui.session), replays the clicks, typing and tool results, and compares
-- the host events, the state store and the tool calls with the fixtures
-- README rules ("Action and form cases"), as the reference runner
-- packages/react-lang/src/__tests__/conformance.interactions.test.tsx does.
-- The test renderers are the session's own nodes: a Button is pressed with
-- s:press(id), an Input is typed into with s:write(id, text), and a Form gives
-- its name to the fields inside it. Exit code 0 only when every case passes.

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local js, json = openui.js, openui.json
local null = js.null

local filter = arg and arg[1] or nil

local function short(v)
  local s = json.encode(v)
  if #s > 400 then s = s:sub(1, 400) .. "..." end
  return s
end

--- The node written as statement `id` (a Button or an Input).
local function find_node(s, id)
  local root = s:root()
  if not root then return nil end
  local stack = { root }
  while #stack > 0 do
    local n = table.remove(stack)
    if n.statement == id then return n end
    for i = #n.children, 1, -1 do stack[#stack + 1] = n.children[i] end
  end
  return nil
end

--- An event as a JSON-like object, the shape the host receives.
local function event_object(ev)
  local o = js.object()
  for _, k in ipairs({ "type", "humanFriendlyMessage", "params", "formName", "formState" }) do
    if ev[k] ~= nil then js.set(o, k, ev[k]) end
  end
  return harness.jsonify(o)
end

local function run_case(id, files)
  local spec = assert(json.decode(files["interactions.json"]), id .. ": bad interactions.json")
  local steps = js.get(spec, "interactions")
  local expected = js.get(spec, "expected")
  local events, calls, diffs = {}, {}, {}
  local tools = {}
  local function set_tool(name, result)
    tools[name] = function(args)
      calls[#calls + 1] = { tool = name, args = harness.jsonify(args) }
      return harness.jsonify(result)
    end
  end
  -- Tool steps before the first user step apply before the program mounts.
  local i = 1
  while i <= #steps and js.get(steps[i], "tool") ~= nil do
    set_tool(js.get(steps[i], "tool"), js.get(steps[i], "result"))
    i = i + 1
  end
  local s = openui.session{
    library = harness.lib,
    functions = harness.functions,
    tools = tools,
    on_action = function(ev) events[#events + 1] = event_object(ev) end,
  }
  s:update(files["input.oui"], false)
  while i <= #steps do
    local step = steps[i]
    if js.get(step, "tool") ~= nil then
      set_tool(js.get(step, "tool"), js.get(step, "result"))
    else
      local typed = js.get(step, "type")
      local target = typed and typed[1] or js.get(step, "click")
      local node = find_node(s, target)
      if not node then
        diffs[#diffs + 1] = "step " .. (i - 1) .. ": nothing rendered for " .. tostring(target)
        break
      end
      if typed then s:write(node.id, typed[2]) else s:press(node.id) end
    end
    i = i + 1
  end

  -- Each expected event is compared on the keys it lists; null means absent or null.
  local want = js.get(expected, "events") or js.array()
  local ok = #want == #events
  if ok then
    for k = 1, #want do
      local w, g = want[k], events[k]
      for _, key in ipairs(w.keys) do
        local gv = js.get(g, key)
        if not harness.same(w.vals[key], gv == nil and null or gv) then ok = false end
      end
    end
  end
  if not ok then
    diffs[#diffs + 1] = "events: expected " .. short(want) .. ", got " .. short(js.array(events))
  end
  local want_state = js.get(expected, "state")
  if want_state then
    for _, key in ipairs(want_state.keys) do
      local got = s:get(key)
      got = got == nil and null or harness.jsonify(got)
      if not harness.same(want_state.vals[key], got) then
        diffs[#diffs + 1] = "state " .. key .. ": expected " .. short(want_state.vals[key]) .. ", got " .. short(got)
      end
    end
  end
  -- Consecutive identical calls count once.
  local want_calls = js.get(expected, "toolCalls")
  if want_calls then
    local got = js.array()
    local prev = nil
    for _, c in ipairs(calls) do
      local o = js.object()
      js.set(o, "tool", c.tool)
      js.set(o, "args", c.args)
      if not (prev and harness.same(prev, o)) then got[#got + 1] = o end
      prev = o
    end
    if not harness.same(want_calls, got) then
      diffs[#diffs + 1] = "toolCalls: expected " .. short(want_calls) .. ", got " .. short(got)
    end
  end
  return diffs
end

local pass, fail, selected = 0, 0, 0
for _, id in ipairs(harness.case_dirs()) do
  local files = harness.case_files(id)
  if files["interactions.json"] and (not filter or id:find(filter, 1, true)) then
    selected = selected + 1
    local diffs
    local okc, err = pcall(function() diffs = run_case(id, files) end)
    if not okc then diffs = { "runner error: " .. tostring(err) } end
    if #diffs == 0 then
      pass = pass + 1
      print("PASS " .. id .. "#interactions")
    else
      fail = fail + 1
      print("FAIL " .. id .. "#interactions")
      for _, d in ipairs(diffs) do print("    " .. d) end
    end
  end
end

print("")
print(string.format("interactions: %d passed, %d failed, %d total", pass, fail, pass + fail))
print(string.format("runtime: %s", jit and jit.version or _VERSION))
if selected == 0 then print("ERROR no case matched") end
if fail > 0 or selected == 0 then os.exit(1) end
os.exit(0)
