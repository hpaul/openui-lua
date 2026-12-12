-- openui.regex: a small backtracking matcher for the `pattern` rule.
--
-- Spec (spec/language.md): 5.4 validation rules. `pattern` is a regular
-- expression with no flags that uses only features common to ECMAScript and
-- ICU: character classes, quantifiers, anchors, groups, and alternation.
-- Supported here: literals, `.`, escapes (\d \D \w \W \s \S \b \B \t \n \r
-- \f \v \0 \xHH \uHHHH and escaped punctuation), classes [...] with ranges
-- and negation, groups (...) and (?:...), lookahead (?=...) (?!...), `^`,
-- `$`, `|`, and the quantifiers * + ? {n} {n,} {n,m} with lazy `?`.
-- Lookbehind and backreferences are not supported (the spec does not
-- require them); such patterns fail to compile. Matching runs on code points
-- and stops after a step budget, so a hostile pattern cannot hang the host.
-- Pure module: no I/O, no globals.

local js = require("openui.js")

local regex = {}

local MAX_STEPS = 200000

local function is_digit(c) return c >= 48 and c <= 57 end
local function is_word(c)
  return c ~= nil and ((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95)
end
local SPACE = { [9] = true, [10] = true, [11] = true, [12] = true, [13] = true, [32] = true,
  [0xA0] = true, [0x1680] = true, [0x2028] = true, [0x2029] = true, [0x202F] = true,
  [0x205F] = true, [0x3000] = true, [0xFEFF] = true }
local function is_space(c) return SPACE[c] == true or (c >= 0x2000 and c <= 0x200A) end
local function is_line_end(c) return c == 10 or c == 13 or c == 0x2028 or c == 0x2029 end

local CLASS_ESC = {
  [100] = function(c) return is_digit(c) end,               -- \d
  [68] = function(c) return not is_digit(c) end,            -- \D
  [119] = function(c) return is_word(c) end,               -- \w
  [87] = function(c) return not is_word(c) end,            -- \W
  [115] = function(c) return is_space(c) end,              -- \s
  [83] = function(c) return not is_space(c) end,           -- \S
}
local CHAR_ESC = { [116] = 9, [110] = 10, [114] = 13, [102] = 12, [118] = 11, [48] = 0 }

-- ---------------------------------------------------------------------------
-- Parsing
-- ---------------------------------------------------------------------------

local function parser_state(pattern)
  return { cps = js.code_points(pattern), pos = 1 }
end

local function peek(p) return p.cps[p.pos] end

local function hex_digits(p, count)
  local v = 0
  for _ = 1, count do
    local c = p.cps[p.pos]
    if c == nil then return nil end
    local d
    if c >= 48 and c <= 57 then d = c - 48
    elseif c >= 97 and c <= 102 then d = c - 87
    elseif c >= 65 and c <= 70 then d = c - 55
    else return nil end
    v = v * 16 + d
    p.pos = p.pos + 1
  end
  return v
end

--- Reads an escape after `\`. Returns ("char", cp) or ("class", fn) or
--- ("boundary", negate).
local function read_escape(p, in_class)
  local c = p.cps[p.pos]
  if c == nil then error("trailing backslash") end
  p.pos = p.pos + 1
  if CLASS_ESC[c] then return "class", CLASS_ESC[c] end
  if CHAR_ESC[c] and not (c == 48 and p.cps[p.pos] and is_digit(p.cps[p.pos])) then
    return "char", CHAR_ESC[c]
  end
  if c == 98 and not in_class then return "boundary", false end -- \b
  if c == 66 and not in_class then return "boundary", true end  -- \B
  if c == 98 and in_class then return "char", 8 end
  if c == 120 then
    local v = hex_digits(p, 2)
    if v == nil then error("bad \\x escape") end
    return "char", v
  end
  if c == 117 then
    local v = hex_digits(p, 4)
    if v == nil then error("bad \\u escape") end
    return "char", v
  end
  if c >= 49 and c <= 57 then error("backreferences are not supported") end
  if is_word(c) then error("unknown escape") end
  return "char", c
end

local parse_alt

local function parse_class(p)
  local negate = false
  if peek(p) == 94 then negate = true; p.pos = p.pos + 1 end
  local ranges, fns = {}, {}
  local first = true
  while true do
    local c = peek(p)
    if c == nil then error("unterminated class") end
    if c == 93 and not first then p.pos = p.pos + 1; break end
    if c == 93 and first then
      -- `[]` matches nothing, `[^]` anything
      p.pos = p.pos + 1
      break
    end
    first = false
    local lo
    p.pos = p.pos + 1
    if c == 92 then
      local kind, v = read_escape(p, true)
      if kind == "class" then fns[#fns + 1] = v else lo = v end
    else
      lo = c
    end
    if lo then
      if peek(p) == 45 and p.cps[p.pos + 1] ~= nil and p.cps[p.pos + 1] ~= 93 then
        p.pos = p.pos + 1
        local hc = p.cps[p.pos]
        p.pos = p.pos + 1
        local hi = hc
        if hc == 92 then
          local kind, v = read_escape(p, true)
          if kind ~= "char" then error("bad class range") end
          hi = v
        end
        if hi < lo then error("bad class range") end
        ranges[#ranges + 1] = { lo, hi }
      else
        ranges[#ranges + 1] = { lo, lo }
      end
    end
  end
  return { t = "set", negate = negate, test = function(cp)
    for i = 1, #ranges do
      if cp >= ranges[i][1] and cp <= ranges[i][2] then return true end
    end
    for i = 1, #fns do
      if fns[i](cp) then return true end
    end
    return false
  end }
end

local function read_int(p)
  local v, digits = 0, 0
  while peek(p) and is_digit(peek(p)) do
    v = v * 10 + (peek(p) - 48)
    p.pos = p.pos + 1
    digits = digits + 1
    if v > 100000 then error("quantifier too large") end
  end
  if digits == 0 then return nil end
  return v
end

local function parse_atom(p)
  local c = peek(p)
  p.pos = p.pos + 1
  if c == 46 then return { t = "any" } end
  if c == 94 then return { t = "bol" } end
  if c == 36 then return { t = "eol" } end
  if c == 91 then return parse_class(p) end
  if c == 40 then
    local node
    if peek(p) == 63 then
      local k = p.cps[p.pos + 1]
      p.pos = p.pos + 2
      if k == 58 then
        node = parse_alt(p)
      elseif k == 61 or k == 33 then
        node = { t = "look", node = parse_alt(p), negate = k == 33 }
      else
        error("unsupported group")
      end
    else
      node = parse_alt(p)
    end
    if peek(p) ~= 41 then error("unterminated group") end
    p.pos = p.pos + 1
    return node
  end
  if c == 92 then
    local kind, v = read_escape(p, false)
    if kind == "class" then return { t = "set", negate = false, test = v } end
    if kind == "boundary" then return { t = "boundary", negate = v } end
    return { t = "char", cp = v }
  end
  if c == 41 or c == 42 or c == 43 or c == 63 then error("unexpected character") end
  if c == 123 then
    -- `{` that does not start a quantifier is a literal in ECMAScript (Annex B)
    return { t = "char", cp = c }
  end
  return { t = "char", cp = c }
end

local function parse_seq(p)
  local items = {}
  while true do
    local c = peek(p)
    if c == nil or c == 124 or c == 41 then break end
    local atom = parse_atom(p)
    local q = peek(p)
    local min, max
    if q == 42 then min, max = 0, math.huge; p.pos = p.pos + 1
    elseif q == 43 then min, max = 1, math.huge; p.pos = p.pos + 1
    elseif q == 63 then min, max = 0, 1; p.pos = p.pos + 1
    elseif q == 123 then
      local save = p.pos
      p.pos = p.pos + 1
      local lo = read_int(p)
      if lo ~= nil then
        local hi = lo
        if peek(p) == 44 then
          p.pos = p.pos + 1
          hi = read_int(p) or math.huge
        end
        if peek(p) == 125 then
          p.pos = p.pos + 1
          if hi < lo then error("bad quantifier") end
          min, max = lo, hi
        else
          p.pos = save
        end
      else
        p.pos = save
      end
    end
    if min then
      if atom.t == "bol" or atom.t == "eol" or atom.t == "boundary" or atom.t == "look" then
        error("nothing to repeat")
      end
      local lazy = false
      if peek(p) == 63 then lazy = true; p.pos = p.pos + 1 end
      atom = { t = "rep", node = atom, min = min, max = max, lazy = lazy }
    end
    items[#items + 1] = atom
  end
  return { t = "seq", items = items }
end

parse_alt = function(p)
  local options = { parse_seq(p) }
  while peek(p) == 124 do
    p.pos = p.pos + 1
    options[#options + 1] = parse_seq(p)
  end
  if #options == 1 then return options[1] end
  return { t = "alt", options = options }
end

--- Compiles a pattern. Returns a matcher object, or nil and a message.
function regex.compile(pattern)
  if type(pattern) ~= "string" then return nil, "pattern is not a string" end
  local p = parser_state(pattern)
  local ok, node = pcall(function()
    local n = parse_alt(p)
    if p.pos <= #p.cps then error("unexpected )") end
    return n
  end)
  if not ok then return nil, tostring(node) end
  return { node = node }
end

-- ---------------------------------------------------------------------------
-- Matching
-- ---------------------------------------------------------------------------

local function matcher(cps, budget)
  local n = #cps
  local m

  local function seq(items, idx, i, k)
    if idx > #items then return k(i) end
    return m(items[idx], i, function(j) return seq(items, idx + 1, j, k) end)
  end

  m = function(node, i, k)
    budget.steps = budget.steps + 1
    if budget.steps > budget.max then error("regex step budget exceeded") end
    local t = node.t
    if t == "char" then
      if cps[i] == node.cp then return k(i + 1) end
      return false
    elseif t == "any" then
      if i <= n and not is_line_end(cps[i]) then return k(i + 1) end
      return false
    elseif t == "set" then
      local c = cps[i]
      if c == nil then return false end
      local hit = node.test(c)
      if node.negate then hit = not hit end
      if hit then return k(i + 1) end
      return false
    elseif t == "seq" then
      return seq(node.items, 1, i, k)
    elseif t == "alt" then
      for o = 1, #node.options do
        if m(node.options[o], i, k) then return true end
      end
      return false
    elseif t == "bol" then
      if i == 1 then return k(i) end
      return false
    elseif t == "eol" then
      if i == n + 1 then return k(i) end
      return false
    elseif t == "boundary" then
      local at = is_word(cps[i - 1]) ~= is_word(cps[i])
      if node.negate then at = not at end
      if at then return k(i) end
      return false
    elseif t == "look" then
      local hit = m(node.node, i, function() return true end)
      if node.negate then hit = not hit end
      if hit then return k(i) end
      return false
    elseif t == "rep" then
      local inner, min, max = node.node, node.min, node.max
      local try
      if node.lazy then
        try = function(count, j)
          if count >= min and k(j) then return true end
          if count >= max then return false end
          return m(inner, j, function(j2)
            if j2 == j and count >= min then return false end
            return try(count + 1, j2)
          end)
        end
      else
        try = function(count, j)
          if count < max and m(inner, j, function(j2)
            if j2 == j and count >= min then return false end
            return try(count + 1, j2)
          end) then
            return true
          end
          if count >= min then return k(j) end
          return false
        end
      end
      return try(0, i)
    end
    return false
  end
  return m
end

--- RegExp.prototype.test without flags. Returns true or false, or nil when
--- the step budget ran out.
function regex.test(compiled, s)
  local cps = js.code_points(s)
  local budget = { steps = 0, max = MAX_STEPS }
  local m = matcher(cps, budget)
  local ok, res = pcall(function()
    for start = 1, #cps + 1 do
      if m(compiled.node, start, function() return true end) then return true end
    end
    return false
  end)
  if not ok then return nil end
  return res
end

return regex
