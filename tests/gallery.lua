-- The plugin's component gallery (hosts/koreader/gallery.lua, plan D11):
-- every component of the official OpenUI chat library appears on one of its
-- pages, every page parses without errors, and the e-ink layout draws each
-- page with no error card and no component it cannot draw.
--
-- Usage: luajit tests/gallery.lua   or   lua tests/gallery.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
local TESTS = script_dir()
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. TESTS .. "/../hosts/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local T = require("eink.tokens")
local layout = require("eink.layout")
local gallery = require("koreader.gallery")

local pass, fail = 0, 0
local function ok(name, cond, detail)
  if cond then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail and (": " .. detail) or ""))
  end
end

local json = harness.read(harness.ROOT .. "/examples/library/openui-chat.json")
local chat = assert(openui.library(json))
local pages = gallery.pages(harness.ROOT)
ok("every gallery page is there", #pages == #gallery.PAGES, #pages .. " of " .. #gallery.PAGES)

-- The library's components, from its component groups.
local wanted = {}
local get = openui.js.get
local groups = get(openui.json.decode(json), "componentGroups")
for _, group in ipairs(type(groups) == "table" and groups or {}) do
  local names = get(group, "components")
  for _, name in ipairs(type(names) == "table" and names or {}) do wanted[name] = true end
end
ok("the library lists its components", next(wanted) ~= nil)

local env = {
  x = 48, y = 120, width = 1168,
  text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
  line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
}
local seen = {}
for _, p in ipairs(pages) do
  local s = openui.session{ library = chat }
  s:push(p.text)
  s:finish()
  local errs = s:errors()
  ok(p.id .. " parses without errors", #errs == 0, errs[1] and tostring(errs[1].message or errs[1].code))
  for _, n in pairs(s.nodes) do seen[n.type] = true end
  env.card = p.id
  local page = layout.build(s:root(), env)
  ok(p.id .. " lays out", page.error == nil, page.error)
  ok(p.id .. " draws every component", next(page.skipped) == nil, next(page.skipped))
end
local missing = {}
for name in pairs(wanted) do
  if not seen[name] then missing[#missing + 1] = name end
end
table.sort(missing)
ok("every library component is in the gallery", #missing == 0, table.concat(missing, ", "))

print(string.format("gallery: %d passed, %d failed  (%s)", pass, fail, _VERSION .. (jit and (" / " .. jit.version) or "")))
if fail > 0 then os.exit(1) end
