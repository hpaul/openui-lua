--[[
Digest of the e-ink layout of every example: a check that a change keeps the
drawing exactly the same. tests/eink.lua compares it with the value recorded
in tests/eink_digest.txt.

Each example is laid out at two sizes, with every Tabs and Carousel on its
second page, streamed in pieces with env.whole, and (the images page) with a
host that can show images. Every item and op becomes one text line, with all
its fields and numbers written as %.17g; the digest is a hash of the lines.

  local digest = require("eink_digest")(dump_path, layout_module)

With `dump_path`, the lines are also written to that file, so two runs can be
diffed when the digest changes. `layout_module` (optional) is the layout to
hash; the default is eink.layout (eink.layout_v1 is hashed only while it is
kept for the look-parity test, plan D2).
]]

local harness = require("harness")
local T = require("eink.tokens")
local layout = require("eink.layout")

local openui = harness.openui
local MOD = 2147483647

local chat = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))

-- Example file and library.
local EXAMPLES = {
  { "trip", harness.lib }, { "hotels", harness.lib },
  { "cafe/1-try", chat }, { "cafe/2-compare", chat }, { "cafe/3-practice", chat }, { "cafe/4-review", chat },
  { "gallery/1-text", chat }, { "gallery/2-forms", chat }, { "gallery/3-data", chat },
  { "gallery/4-more-forms", chat }, { "gallery/5-lists", chat }, { "gallery/6-charts", chat },
  { "gallery/7-shares", chat }, { "gallery/8-images", chat },
}

-- Streamed examples are laid out after every piece of this many characters.
local PIECE = 23

local function value(v)
  if type(v) == "number" then return string.format("%.17g", v) end
  if type(v) == "table" then return "table" end
  return tostring(v)
end

--- All fields of an item or op except `ops`, sorted by name.
local function fields(t)
  local keys = {}
  for k in pairs(t) do
    if k ~= "ops" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  local parts = {}
  for i, k in ipairs(keys) do
    local v = t[k]
    if k == "pts" then
      local nums = {}
      for j = 1, #v do nums[j] = string.format("%.17g", v[j]) end
      parts[i] = "pts=" .. table.concat(nums, ",")
    else
      parts[i] = k .. "=" .. value(v)
    end
  end
  return table.concat(parts, " ")
end

return function(dump_path, layout_module)
  local layout = layout_module or layout
  local out = dump_path and assert(io.open(dump_path, "w"))
  local h = 7
  local function line(s)
    for i = 1, #s do h = (h * 31 + s:byte(i)) % MOD end
    h = (h * 31 + 10) % MOD
    if out then out:write(s, "\n") end
  end
  local function dump(label, page)
    line("== " .. label .. " bottom=" .. value(page.bottom))
    for _, item in ipairs(page.items) do
      line("item " .. fields(item))
      for _, op in ipairs(item.ops) do line("  " .. fields(op)) end
    end
  end

  -- A fake host: every character is half the font size wide.
  local env = {
    x = 48, y = 120, width = 1168,
    text_width = function(s, role) return #s * T.type[role].size * 0.5 end,
    line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
  }
  for _, ex in ipairs(EXAMPLES) do
    local name, lib = ex[1], ex[2]
    local text = harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. name .. ".oui")
    local s = openui.session{ library = lib }
    s:push(text)
    s:finish()
    local second = {}
    for _, n in pairs(s.nodes) do
      if (n.type == "Tabs" or n.type == "Carousel") and n.statement then second[n.statement] = 2 end
    end
    for _, scale in ipairs({ 1, 0.6 }) do
      env.scale = scale
      dump(name .. " scale=" .. scale, layout.build(s:root(), env))
      if next(second) then
        env.selected = second
        dump(name .. " scale=" .. scale .. " second page", layout.build(s:root(), env))
        env.selected = nil
      end
    end
    env.scale = nil
    if name == "gallery/8-images" then
      env.can_image = function() return true end
      dump(name .. " images shown", layout.build(s:root(), env))
      env.can_image = nil
    end
    local ss = openui.session{ library = lib }
    env.whole = true
    for i = 1, #text, PIECE do
      ss:push(text:sub(i, i + PIECE - 1))
      dump(name .. " streamed to " .. math.min(#text, i + PIECE - 1), layout.build(ss:root(), env))
    end
    env.whole = nil
  end
  if out then out:close() end
  return h
end
