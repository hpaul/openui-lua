-- OpenUI 1.0 conformance runner, level 1 (program checks).
--
-- Usage: luajit tests/conformance.lua [filter]
--        lua tests/conformance.lua [filter]
-- Runs every case folder in tests/fixtures/openui-1.0 whose id contains
-- `filter`, prints PASS or FAIL with a short diff, and totals per area.
-- Streaming cases are checked twice: pushed chunk by chunk, and as a batch
-- parse of the joined chunks. The run fails loudly when a case folder is not
-- listed in its area README, a listed case has no folder, or a case could
-- not be run. Exit code 0 only when every selected case passes.

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local json = openui.json

local filter = arg and arg[1] or nil

local function run_program(id, files)
  local expected = assert(json.decode(files["expected.json"]), id .. ": bad expected.json")
  local diffs = {}
  local function check(prefix, program, statements)
    local rec = harness.canonical(program, statements)
    for _, d in ipairs(harness.compare(expected, rec)) do diffs[#diffs + 1] = prefix .. d end
    if id:find("-roundtrip-", 1, true) then
      local ok, serialize = pcall(require, "openui.serialize")
      if not ok then
        diffs[#diffs + 1] = prefix .. "roundtrip: no serializer (openui.serialize) yet"
      elseif rec.tree then
        local text = serialize.tree(rec.tree, harness.lib)
        local again = harness.canonical(openui.parse(text, harness.lib))
        if not harness.same(openui.js.get(again, "root"), openui.js.get(expected, "root")) then
          diffs[#diffs + 1] = prefix .. "roundtrip: " .. json.encode(text) .. " parses to "
            .. json.encode(openui.js.get(again, "root"))
        end
      end
    end
  end
  if files["chunks.json"] then
    local chunks = assert(json.decode(files["chunks.json"]), id .. ": bad chunks.json")
    local s = openui.stream(harness.lib)
    for i = 1, #chunks do s:push(chunks[i]) end
    check("streamed ", s:finish())
    check("batch ", openui.parse(table.concat(chunks), harness.lib))
  elseif files["patch.oui"] then
    local merged = openui.merge(files["input.oui"], files["patch.oui"])
    check("", openui.parse(merged, harness.lib), harness.statement_names(merged))
  else
    check("", openui.parse(files["input.oui"], harness.lib))
  end
  return diffs
end

local function run_validation(id, files)
  local rules = require("openui.state")
  local spec = assert(json.decode(files["validation.json"]), id .. ": bad validation.json")
  local diffs = {}
  local cases = openui.js.get(spec, "cases")
  for i = 1, #cases do
    local c = cases[i]
    local err = rules.validate(openui.js.get(c, "value"), rules.parse_rules(openui.js.get(c, "rules")))
    if (err == nil) ~= openui.js.get(c, "valid") then
      diffs[#diffs + 1] = "case " .. (i - 1) .. " " .. json.encode(openui.js.get(c, "rules")) .. " "
        .. json.encode(openui.js.get(c, "value")) .. ": got " .. tostring(err)
    end
  end
  return diffs
end

local found = harness.case_dirs()
local listed = harness.listed_cases()
local problems = {}
do
  local in_found, in_listed = {}, {}
  for _, id in ipairs(found) do in_found[id] = true end
  for _, id in ipairs(listed) do in_listed[id] = true end
  for _, id in ipairs(found) do
    if not in_listed[id] then problems[#problems + 1] = "case folder not listed in its README: " .. id end
  end
  for _, id in ipairs(listed) do
    if not in_found[id] then problems[#problems + 1] = "listed case has no folder: " .. id end
  end
end

local areas, area_order = {}, {}
local total_pass, total_fail, selected = 0, 0, 0
for _, id in ipairs(found) do
  if not filter or id:find(filter, 1, true) then
    selected = selected + 1
    local area = id:match("^([^/]+)/")
    if not areas[area] then
      areas[area] = { pass = 0, fail = 0 }
      area_order[#area_order + 1] = area
    end
    local files = harness.case_files(id)
    local diffs
    local ok, err = pcall(function()
      if files["validation.json"] then
        diffs = run_validation(id, files)
      elseif files["expected.json"] and (files["input.oui"] or files["chunks.json"]) then
        diffs = run_program(id, files)
      else
        diffs = { "case has no runnable files (input.oui or chunks.json, and expected.json)" }
      end
    end)
    if not ok then diffs = { "runner error: " .. tostring(err) } end
    if #diffs == 0 then
      total_pass = total_pass + 1
      areas[area].pass = areas[area].pass + 1
      print("PASS " .. id)
    else
      total_fail = total_fail + 1
      areas[area].fail = areas[area].fail + 1
      print("FAIL " .. id)
      for _, d in ipairs(diffs) do print("    " .. d) end
    end
  end
end

print("")
print(string.format("%-12s %5s %5s %5s", "area", "pass", "fail", "total"))
for _, area in ipairs(area_order) do
  local a = areas[area]
  print(string.format("%-12s %5d %5d %5d", area, a.pass, a.fail, a.pass + a.fail))
end
print(string.format("%-12s %5d %5d %5d", "all", total_pass, total_fail, total_pass + total_fail))
print(string.format("runtime: %s", jit and jit.version or _VERSION))

for _, p in ipairs(problems) do print("ERROR " .. p) end
if not filter and #found ~= #listed then
  print(string.format("ERROR found %d case folders, READMEs list %d", #found, #listed))
end
if selected == 0 then print("ERROR no case matched the filter") end
if total_fail > 0 or #problems > 0 or selected == 0 then os.exit(1) end
os.exit(0)
