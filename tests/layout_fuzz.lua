-- The Clay facade (adapters/eink/clay.lua) and the layout over it never
-- crash, hang or raise, whatever comes in (plan §3.5, §3.6; P0 finding H5).
-- Each case runs in a child process of this same Lua with a time limit, so a
-- segfault or an endless loop inside the C module fails the case instead of
-- killing the suite:
--   * the P0 crash inputs, through the facade: wrong types between element()
--     and open(), one close() too many, ~11,000 words in one text, ~4,600
--     texts, a 31 KB word, the program that made endLayout loop for ever,
--     a measure function that raises or returns garbage, a declare that
--     raises half way; each must come back as a result or as nil and why;
--   * FUZZ_PROGRAMS (default 10,000) random facade programs (the P0 fuzz
--     grammar: NaN, inf, wrong types, 1 MB texts, 7,000 texts, unbalanced
--     closes, raising measures), in FUZZ_CHILDREN children;
--   * 600 mutated fixture pages (odd strings, junk numbers, lists repeated
--     up to 120 times, cut while streaming, random widths) through
--     eink.layout, which must return a page (an error card at worst) and
--     never raise.
--
-- Usage: luajit tests/layout_fuzz.lua   or   lua tests/layout_fuzz.lua

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
local TESTS = script_dir()
package.path = TESTS .. "/?.lua;" .. TESTS .. "/../adapters/?.lua;" .. package.path

local harness = require("harness")
local F = require("eink.clay")

local TIME_LIMIT = 120 -- s per child
local PROGRAMS = tonumber(os.getenv("FUZZ_PROGRAMS") or "") or 10000
local CHILDREN = tonumber(os.getenv("FUZZ_CHILDREN") or "") or 10

local function measure(t) return #t * 9, 28 end

-- Child cases ------------------------------------------------------------------------------------

local CASES = {}

CASES.wrong_types = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    D.open{ dir = "col", w = "wide", pad = {}, gap = "x", h = { "bogus", 0 / 0 } }
    D.leaf{ w = { "fixed", "wide" }, h = { "percent", 7 }, ar = 0 / 0 }
    D.text({ w = { 7 } }, "x", 0 / 0, 1e300, -1)
    D.text({}, {}, "x", "y", "z")
    D.close()
  end)
end

CASES.extra_close = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    D.open{ dir = "col" }
    D.close()
    D.close()
    D.close()
  end)
end

CASES.unclosed_then_next = function()
  F.layout({ w = 1168, measure = measure }, function(D)
    D.open{ dir = "col" }
    D.open{ dir = "row" }
    D.text({}, "never closed")
  end)
  return F.layout({ w = 1168, measure = measure }, function(D) D.text({}, "next layout") end)
end

CASES.words_11000 = function()
  return F.layout({ w = 1168, measure = measure }, function(D) D.text({}, ("word "):rep(11000)) end)
end

CASES.texts_4600 = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    D.open{ dir = "col" }
    for _ = 1, 4600 do D.text({}, "ab cd") end
    D.close()
  end)
end

CASES.word_31k = function()
  return F.layout({ w = 1168, measure = measure }, function(D) D.text({}, ("x"):rep(31000)) end)
end

CASES.megabyte_text = function()
  return F.layout({ w = 1168, measure = measure }, function(D) D.text({}, ("word "):rep(200000)) end)
end

CASES.deep = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    for _ = 1, 3000 do D.open{ dir = "col", pad = 1 } end
    D.text({}, "deep")
  end)
end

-- The P0 hang (p0/h5/hang_prog.lua), word for word through the facade.
CASES.hang_program = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    D.open({ w = { "fit", 320, 1168 }, dir = "col" })
    D.text({}, ("word "):rep(20), 0 / 0, 1e+300, 67)
    D.open({ dir = "col", gap = 19, w = { 7, 0, -1 }, pad = true })
    D.open({ dir = "row", gap = 22, w = { "grow", 529, 0.5 }, pad = 70000 })
    D.text({}, ("word "):rep(40), 1 / 0, 21, 49)
    D.text({}, ("word "):rep(15), 3, 54, 28)
    D.open({ dir = "col", gap = 0.5, w = { "percent", 0.5, 2575 }, pad = 0 / 0, h = { "fixed", 2 } })
    D.open({ dir = "col", gap = 35, w = { "percent", 1172, 1647 }, pad = 30, h = { "percent", 249 } })
    D.open({ dir = "col", gap = 4, w = { "bogus", 1808, "x" }, pad = 13, h = { "bogus", 305 } })
    D.open({ dir = "col", gap = 70000, w = { "grow", 1415, 1857 }, pad = 9 })
    D.open({ dir = "row", gap = 2, w = { "percent", 0 / 0, "x" }, pad = -1 / 0, h = { "grow", 414 } })
    D.open({ dir = "col", gap = 70000, w = { "percent", 847, 3 }, pad = {} })
    D.close()
    D.close()
    D.open({ dir = "row", gap = 0.5, w = { "fixed", 1189, 2675 }, pad = 8, h = { "fixed", 420 } })
    D.close()
    D.open({ dir = "col", gap = 1 / 0, w = { "percent", 1388, 955 }, pad = 29, h = { "fit", 460 }, ar = 3 })
    D.leaf({ w = { "percent", 1 }, h = { "fit", 460, 460 }, ar = 3, pad = 255 })
    D.open({ dir = "col", gap = 40, w = { "bogus", 1265, 0 }, pad = 18 })
    D.open({ dir = "col", gap = 1, w = { 7, 1183, -1 / 0 }, pad = 0, h = { "fit", 305 } })
    D.text({}, ("word "):rep(16), 1e+300, 11, 29)
    for _ = 1, 7 do D.close() end
  end)
end

CASES.measure_raises = function()
  F.layout({ w = 1168, measure = function() error("boom") end }, function(D) D.text({}, "measure raises") end)
  F.layout({ w = 1168, measure = function() return 0 / 0, "x" end }, function(D) D.text({}, "measure nan") end)
  return F.layout({ w = 1168, measure = function() return 1e30, -5 end }, function(D) D.text({}, "measure huge") end)
end

CASES.declare_raises = function()
  F.layout({ w = 1168, measure = measure }, function(D)
    D.open{ dir = "col" }
    D.open{ dir = "row" }
    error("model garbage")
  end)
  return F.layout({ w = 1168, measure = measure }, function(D) D.text({}, "recovered") end)
end

CASES.duplicate_ids = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    D.leaf{ id = "a", w = { "fixed", 10 } }
    D.leaf{ id = "a", w = { "fixed", 10 } }
  end)
end

CASES.float_unknown_target = function()
  return F.layout({ w = 1168, measure = measure }, function(D)
    D.leaf{ float = { to = "nope", pad = 4 }, w = { "percent", 1 }, h = { "percent", 1 } }
  end)
end

CASES.nested_layout = function()
  return F.layout({ w = 1168, measure = measure }, function()
    local r, why = F.layout({ w = 10 }, function() end)
    assert(r == nil and why)
  end)
end

-- Random facade programs (the P0 grammar, p0/h5/fuzz.lua).
local function facade_fuzz(seed, runs)
  math.randomseed(seed)
  local R = math.random
  local junk = { 0 / 0, 1 / 0, -1 / 0, -1, 1e300, "x", {}, true, nil, 0, 0.5, 3, 70000 }
  local function j() return junk[R(#junk)] end
  local kinds = { "fit", "grow", "fixed", "percent", "bogus", 7 }
  local function rspec()
    return { dir = R() < 0.5 and "row" or "col", gap = R() < 0.3 and j() or R(0, 40), pad = R() < 0.3 and j() or R(0, 30),
      w = { kinds[R(#kinds)], R() < 0.3 and j() or R(0, 2000), R() < 0.3 and j() or R(0, 3000) },
      h = R() < 0.5 and { kinds[R(#kinds)], R(0, 500) } or nil, ar = R() < 0.1 and j() or nil,
      float = R() < 0.03 and { to = "x" .. R(1, 5), pad = j() } or nil, id = R() < 0.1 and ("x" .. R(1, 5)) or nil }
  end
  local function rtext()
    local r = R()
    if r < 0.05 then return string.rep("long", R(1000, 20000)) end
    if r < 0.1 then return string.rep("w ", R(100, 9000)) end
    if r < 0.15 then return j() end
    if r < 0.2 then
      local t = {}
      for i = 1, R(1, 50) do t[i] = string.char(R(0, 255)) end
      return table.concat(t)
    end
    return ("word "):rep(R(1, 40))
  end
  local function tree(D, depth)
    for _ = 1, R(0, depth > 6 and 1 or 6) do
      local r = R()
      if r < 0.4 then
        D.text(R() < 0.9 and rspec() or j(), rtext(), j(), R() < 0.8 and R(10, 60) or j(), R(0, 80))
      elseif r < 0.5 then
        D.leaf(rspec())
      elseif r < 0.95 then
        if D.open(rspec()) then
          tree(D, depth + 1)
          if R() < 0.97 then D.close() end
        end
      else
        D.close()
        D.close()
      end
      if R() < 0.01 then error("model garbage") end
    end
  end
  local stats = { ok = 0, refused = 0 }
  for run = 1, runs do
    if os.getenv("FUZZ_TRACE") then io.stderr:write("run ", run, "\n") end
    -- The measure depends on the word only (as a real one does), so a
    -- program that fails can be replayed on its own.
    local r = F.layout({ w = R() < 0.1 and j() or R(200, 1400), measure = function(t, id)
      if #t % 97 == 0 then error("measure boom") end
      if #t % 89 == 0 then return junk[#t % #junk + 1], junk[(#t + 3) % #junk + 1] end
      return #t * 9, 28
    end }, function(D)
      D.open({ dir = "col", w = { "fit", 320, 1168 } })
      if R() < 0.02 then
        for _ = 1, 7000 do D.text({}, "ab cd") end
      end
      tree(D, 0)
      D.close()
    end)
    if r then stats.ok = stats.ok + 1 else stats.refused = stats.refused + 1 end
  end
  return stats
end

-- Random OpenUI programs through the whole layout: the fixture pages,
-- mutated (strings swapped for empty, huge or odd ones, numbers for junk,
-- lists repeated many times), cut at a random point while streaming, laid
-- out at a random width and scale.
local function layout_fuzz(seed, runs)
  local T = require("eink.tokens")
  local layout = require("eink.layout")
  local openui = harness.openui
  local chat = assert(openui.library(harness.read(harness.ROOT .. "/examples/library/openui-chat.json")))
  local PAGES = { "cafe/1-try", "cafe/2-compare", "cafe/3-practice", "cafe/4-review", "gallery/1-text",
    "gallery/2-forms", "gallery/3-data", "gallery/4-more-forms", "gallery/5-lists", "gallery/6-charts",
    "gallery/7-shares", "gallery/8-images" }
  local sources = {}
  for i, name in ipairs(PAGES) do sources[i] = harness.read(harness.ROOT .. "/tests/fixtures/pages/" .. name .. ".oui") end
  math.randomseed(seed)
  local R = math.random
  local strings = { "", " ", ("x"):rep(600), ("many words "):rep(400), "\\n\\n\\n", "São Lourenço ✓ 漢字",
    "a\\tb", ("Compare"):rep(3) }
  local numbers = { "0", "-1", "1e308", "-1e308", "0.0001", "99999999", "3.5" }
  local function mutate(text)
    text = text:gsub('"[^"\n]*"', function(q)
      if R() < 0.12 then return '"' .. strings[R(#strings)] .. '"' end
    end)
    text = text:gsub("([%[, ])(%-?%d+%.?%d*)", function(pre, n)
      if R() < 0.15 then return pre .. numbers[R(#numbers)] end
    end)
    -- A list literal repeated: many tags, steps, rows, points.
    text = text:gsub("%[([^%[%]\n]+)%]", function(items)
      if R() < 0.08 then return "[" .. (items .. ", "):rep(R(2, 120)) .. items .. "]" end
    end)
    return text
  end
  local errors, drawn = 0, 0
  for _ = 1, runs do
    local text = mutate(sources[R(#sources)])
    local s = openui.session{ library = chat }
    local streaming = R() < 0.3
    if streaming then s:push(text:sub(1, R(1, #text))) else s:push(text) s:finish() end
    local env = {
      x = 48, y = 120, width = R() < 0.2 and R(1, 320) or R(320, 1400), scale = R() < 0.3 and 0.6 or 1,
      whole = streaming, card = "fuzz-" .. R(1, 99),
      fit = R() < 0.2 and { min = R(0, 900), max = R(0, 1400) } or nil,
      can_image = R() < 0.3 and function() return true end or nil,
      text_width = function(t, role) return #t * T.type[role].size * 0.5 end,
      line_height = function(role) return math.floor(T.type[role].size * 1.3) end,
    }
    local dump = os.getenv("FUZZ_FILE")
    if dump then
      -- To replay a program that hangs: the text and the env, before each layout.
      local f = assert(io.open(dump, "w"))
      f:write(string.format("-- width %s scale %s whole %s fit %s %s\n", env.width, env.scale, tostring(streaming),
        env.fit and env.fit.min or "-", env.fit and env.fit.max or "-"), streaming and "-- cut\n" or "", text)
      f:close()
    end
    local ok, page = pcall(layout.build, s:root(), env)
    if not ok or type(page) ~= "table" or type(page.items) ~= "table" then
      errors = errors + 1
      io.stderr:write("layout raised: ", tostring(page), "\n")
    elseif #page.items >= 3 and not page.error then
      drawn = drawn + 1
    end
  end
  return errors, drawn
end

-- Child mode: run one case and print a line the parent checks.
if arg and arg[1] == "--child" then
  local what = arg[2]
  if CASES[what] then
    local r, why = CASES[what]()
    print("CHILD-OK " .. what .. " " .. (r and "result" or ("refused: " .. tostring(why))))
  elseif what == "facade" then
    local st = facade_fuzz(tonumber(arg[3]), tonumber(arg[4]))
    print("CHILD-OK facade ok=" .. st.ok .. " refused=" .. st.refused)
  elseif what == "layout" then
    local errs, drawn = layout_fuzz(tonumber(arg[3]), tonumber(arg[4]))
    print((errs == 0 and "CHILD-OK" or "CHILD-BAD") .. " layout errors=" .. errs .. " drawn=" .. drawn)
  end
  os.exit(0)
end

-- Parent ----------------------------------------------------------------------------------------

local pass, fail = 0, 0
local function ok(name, cond, detail)
  if cond then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

if not F.available() then
  print("layout_fuzz: the Clay module is not built for " .. _VERSION .. " (tools/clay/build.sh mac); skipped")
  os.exit(1)
end

-- This Lua's own interpreter, for the children.
local lua = arg[-1]
local i = -1
while arg[i - 1] do
  i = i - 1
  lua = arg[i]
end
local me = debug.getinfo(1, "S").source:sub(2)

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

--- Runs `what` in a child under the time limit; returns its output line and
--- how it ended.
local function child(...)
  local args = { ... }
  for k, v in ipairs(args) do args[k] = q(v) end
  -- perl's alarm is the time limit on any Unix (macOS has no `timeout`).
  local cmd = "perl -e 'alarm shift; exec @ARGV' " .. TIME_LIMIT .. " " .. q(lua) .. " " .. q(me) .. " --child "
    .. table.concat(args, " ") .. " 2>/dev/null; echo EXIT=$?"
  local p = io.popen(cmd)
  local out = p:read("*a")
  p:close()
  local code = tonumber(out:match("EXIT=(%d+)"))
  local line = out:match("(CHILD%-%u+[^\n]*)")
  return line, code
end

local names = {}
for name in pairs(CASES) do names[#names + 1] = name end
table.sort(names)
for _, name in ipairs(names) do
  local line, code = child(name)
  ok("case " .. name .. " ends normally", code == 0 and line ~= nil,
    "exit " .. tostring(code) .. (code == 139 and " (segfault)" or code == 142 and " (hang: time limit)" or ""))
end
-- The P0 crash inputs must be refused, not laid out half way.
for _, name in ipairs({ "words_11000", "texts_4600", "megabyte_text", "deep" }) do
  local line = child(name)
  ok("case " .. name .. " is refused by a named limit", line and line:find("refused: limit", 1, true), line)
end

local per = math.ceil(PROGRAMS / CHILDREN)
local total_ok, total_refused = 0, 0
for c = 1, CHILDREN do
  local line, code = child("facade", 1000 + c, per)
  ok("facade fuzz child " .. c .. " (" .. per .. " programs)", code == 0 and line ~= nil,
    "exit " .. tostring(code) .. (code == 139 and " (segfault)" or code == 142 and " (hang: time limit)" or ""))
  if line then
    total_ok = total_ok + tonumber(line:match("ok=(%d+)") or 0)
    total_refused = total_refused + tonumber(line:match("refused=(%d+)") or 0)
  end
end
ok("facade fuzz: some programs lay out", total_ok > 0, total_ok)

for c = 1, 3 do
  local line, code = child("layout", 2000 + c, 200)
  ok("layout fuzz child " .. c .. " (200 programs)", code == 0 and line and line:find("CHILD-OK", 1, true), line or ("exit " .. tostring(code)))
end

print(string.format("layout_fuzz: %d passed, %d failed  (%d programs: %d laid out, %d refused; %s)", pass, fail,
  per * CHILDREN, total_ok, total_refused, _VERSION .. (jit and (" / " .. jit.version) or "")))
if fail > 0 then os.exit(1) end
