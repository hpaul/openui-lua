-- For test/style.test.ts: which component types the e-ink adapter draws, and
-- how OpenUI's chat library (examples/library/openui-chat.json, the library
-- of system-prompt.txt) reads some programs. Nothing is laid out, so the
-- Clay module is not needed.
--
-- Usage: luajit test/eink-components.lua <repo>   (or lua), with the
-- programs on stdin, separated by lines "----". Prints, one per line:
--   drawn <type> <type> ...        adapters/eink/layout.lua, supported()
--   program <n>                    then, for that program:
--   error <code> <statement> <message>
--   children <type> <type> ...     the types of root's children, in order
--   count <type> <n>               how many nodes of each type

local ROOT = assert(arg[1], "usage: eink-components.lua <repo>")
package.path = ROOT .. "/core/?.lua;" .. ROOT .. "/core/?/init.lua;" .. ROOT .. "/adapters/?.lua;" .. package.path

local openui = require("openui")
local layout = require("eink.layout")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local lib = assert(openui.library(read(ROOT .. "/examples/library/openui-chat.json")))
print("drawn " .. table.concat(layout.supported(), " "))

local input = io.read("*a")
local programs, cur = {}, {}
if input ~= "" then
  for line in (input .. "\n"):gmatch("(.-)\n") do
    if line == "----" then
      programs[#programs + 1] = table.concat(cur, "\n")
      cur = {}
    else
      cur[#cur + 1] = line
    end
  end
  programs[#programs + 1] = table.concat(cur, "\n")
end

for i, text in ipairs(programs) do
  print("program " .. i)
  local s = openui.session{ library = lib }
  s:push(text)
  s:finish()
  for _, e in ipairs(s:errors()) do
    print("error " .. tostring(e.code) .. " " .. tostring(e.statementId) .. " " .. tostring(e.message))
  end
  local root = s:root()
  local kids = {}
  for _, ch in ipairs(root and root.children or {}) do kids[#kids + 1] = tostring(ch.type) end
  print("children " .. table.concat(kids, " "))
  local count, types = {}, {}
  for _, n in pairs(s.nodes) do
    if not count[n.type] then types[#types + 1] = n.type end
    count[n.type] = (count[n.type] or 0) + 1
  end
  table.sort(types)
  for _, t in ipairs(types) do print("count " .. t .. " " .. count[t]) end
end
