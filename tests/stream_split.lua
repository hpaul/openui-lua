-- Streaming equals parsing (spec/language.md section 4), for every fixture.
--
-- Usage: luajit tests/stream_split.lua [filter]
--        lua tests/stream_split.lua [filter]
-- For each case with a program (input.oui, chunks.json joined, or the merged
-- edit), the text is cut at every byte position and streamed as two chunks,
-- and it is also streamed one byte at a time with the tree evaluated after
-- every chunk. Each final result must equal the batch parse: root, errors
-- (code and statementId), unresolved, orphans, incomplete, and state.
-- Intermediate results must evaluate without raising.

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui

local filter = arg and arg[1] or nil
local cases, runs, failures = 0, 0, 0

for _, id in ipairs(harness.case_dirs()) do
  if not filter or id:find(filter, 1, true) then
    local files = harness.case_files(id)
    local text = (files["input.oui"] or files["chunks.json"]) and harness.case_text(files) or nil
    if text then
      cases = cases + 1
      local batch = harness.canonical(openui.parse(text, harness.lib))
      local case_fail = {}
      local function check(label, program)
        runs = runs + 1
        local ok, rec = pcall(harness.canonical, program)
        local diffs = ok and harness.compare_strict(batch, rec) or { "raised: " .. tostring(rec) }
        if #diffs > 0 and #case_fail < 5 then
          case_fail[#case_fail + 1] = label .. ": " .. table.concat(diffs, "; ")
        end
        return #diffs == 0
      end
      for k = 0, #text do
        local s = openui.stream(harness.lib)
        s:push(text:sub(1, k))
        s:push(text:sub(k + 1))
        check("cut at " .. k, s:finish())
      end
      local s = openui.stream(harness.lib)
      for k = 1, #text do
        local mid = s:push(text:sub(k, k))
        local ok, err = pcall(openui.evaluate, mid, { functions = harness.functions })
        if not ok and #case_fail < 5 then
          case_fail[#case_fail + 1] = "byte " .. k .. ": evaluate raised: " .. tostring(err)
        end
      end
      check("one byte at a time", s:finish())
      if #case_fail > 0 then
        failures = failures + 1
        print("FAIL " .. id)
        for _, d in ipairs(case_fail) do print("    " .. d) end
      else
        print("PASS " .. id .. " (" .. (#text + 2) .. " streams)")
      end
    else
      print("SKIP " .. id .. " (no program text: validation case)")
    end
  end
end

print("")
print(string.format("cases %d, streams %d, failing cases %d, runtime %s", cases, runs, failures,
  jit and jit.version or _VERSION))
if failures > 0 or cases == 0 then os.exit(1) end
os.exit(0)
