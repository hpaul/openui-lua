-- openui.lexer: source text preparation and tokens.
--
-- Spec (spec/language.md): 1.2 source text (fence extraction, comment
-- stripping, trimming), 1.3 lexical elements (identifiers, keywords, strings,
-- numbers, operators; unknown characters are skipped; lexing never fails).
--
-- A token is a small table {t = type, v = value, s = offset}. Types are the
-- punctuation itself ("(", "==", "&&", ...) or one of "nl", "eof", "str",
-- "num", "ident" (lowercase name), "type" (uppercase name), "state" ($name),
-- "fn" (@name), "true", "false", "null". `s` (1-based byte offset) is set on
-- names and newlines, the tokens that start or end a statement.
-- Pure module: no I/O, no globals.

local js = require("openui.js")

local lexer = {}

local byte, sub, find, concat = string.byte, string.sub, string.find, table.concat
local tonumber = tonumber

-- ---------------------------------------------------------------------------
-- 1.2 Source text
-- ---------------------------------------------------------------------------

--- `name =` or `$name =` at the start of the text (after whitespace), not `==`.
local function starts_statement(s)
  local _, e = find(s, "^%s*%$?[A-Za-z_][A-Za-z0-9_]*%s*=")
  return e ~= nil and byte(s, e + 1) ~= 61
end
lexer.starts_statement = starts_statement

--- Splits text into lines at "\n" (no line keeps its "\n").
local function split_lines(text)
  local lines, pos = {}, 1
  while true do
    local nl = find(text, "\n", pos, true)
    if not nl then
      lines[#lines + 1] = sub(text, pos)
      return lines
    end
    lines[#lines + 1] = sub(text, pos, nl - 1)
    pos = nl + 1
  end
end

--- A fence line: optional spaces, three backticks, a tag, then the rest.
--- Returns tag, rest, or nil when the line is not a fence line.
local function fence_line(line)
  local _, _, tag, rest = find(line, "^[ \t]*```[ \t]*([A-Za-z0-9_.+%-]*)[ \t]*(.-)[ \t]*\r?$")
  return tag, rest
end

--- Code on a fence opener's line (```openui root = ...), or nil.
local function opener_code(tag, rest)
  if starts_statement(rest) then return rest end
  if tag ~= "" and byte(rest, 1) == 61 and byte(rest, 2) ~= 61 then return tag .. " " .. rest end
  return nil
end

--- Tracks an open "..." string and the bracket depth over one line of code.
local function scan_code(line, st)
  local i, n = 1, #line
  while i <= n do
    local c = byte(line, i)
    if st.open then
      if c == 92 then i = i + 1
      elseif c == 34 then st.open = false end
    elseif c == 34 then st.open = true
    elseif c == 40 or c == 91 or c == 123 then st.depth = st.depth + 1
    elseif (c == 41 or c == 93 or c == 125) and st.depth > 0 then st.depth = st.depth - 1
    end
    i = i + 1
  end
end

--- Whether a block's first code line (after blank and comment lines) starts a statement.
local function starts_program(block)
  while true do
    local _, e = find(block, "^%s*//[^\n]*\n")
    if not e then _, e = find(block, "^%s*#[^\n]*\n") end
    if not e then break end
    block = sub(block, e + 1)
  end
  return starts_statement(block)
end

--- Fence extraction (spec 1.2, step 1).
function lexer.strip_fences(input)
  if not find(input, "```", 1, true) then return input end
  local blocks, outside = {}, {}
  local body = nil
  local script = false
  local st = { open = false, depth = 0 }
  local lines = split_lines(input)
  for li = 1, #lines do
    local line = lines[li]
    local tag, rest
    if not st.open then tag, rest = fence_line(line) end
    if tag == nil then
      if not script then
        local target = body or outside
        target[#target + 1] = line
        if st.open or st.depth > 0 or body ~= nil or starts_statement(line) then
          scan_code(line, st)
        end
      end
    else
      st.depth = 0
      if body ~= nil then
        if not script then blocks[#blocks + 1] = concat(body, "\n") end
        body = nil
        script = false
      elseif not find(rest, "```", 1, true) then
        local code = opener_code(tag, rest)
        script = tag:lower() == "openui-js"
        body = code and { code } or {}
      end
    end
  end
  if body ~= nil and not script then blocks[#blocks + 1] = concat(body, "\n") end
  for i = 1, #blocks do
    if starts_program(blocks[i]) then return concat(blocks, "\n") end
  end
  local unfenced = false
  for i = 1, #outside do
    if starts_statement(outside[i]) then unfenced = true; break end
  end
  local all_blank = true
  for i = 1, #blocks do
    if find(blocks[i], "%S") then all_blank = false; break end
  end
  if unfenced or all_blank then return concat(outside, "\n") end
  return concat(blocks, "\n")
end

--- Comment stripping (spec 1.2, step 2): `//` and `#` outside strings, with
--- string state carried across lines.
function lexer.strip_comments(input)
  if not find(input, "[/#]") then return input end
  local lines = split_lines(input)
  local in_str = nil -- byte of the open quote
  for li = 1, #lines do
    local line = lines[li]
    local i, n = 1, #line
    local cut = nil
    while i <= n do
      if in_str then
        local j = find(line, in_str == 34 and '["\\]' or "['\\]", i)
        if not j then break end
        if byte(line, j) == 92 then
          i = j + 2
        else
          in_str = nil
          i = j + 1
        end
      else
        local j = find(line, "[\"'/#]", i)
        if not j then break end
        local c = byte(line, j)
        if c == 34 or c == 39 then
          in_str = c
          i = j + 1
        elseif c == 35 or byte(line, j + 1) == 47 then
          cut = j
          break
        else
          i = j + 1
        end
      end
    end
    if cut then
      local kept = sub(line, 1, cut - 1)
      lines[li] = (kept:gsub("%s+$", ""))
    end
  end
  return concat(lines, "\n")
end

--- Prepares model output for parsing (spec 1.2): fences, comments, trimming.
function lexer.prepare(text)
  local t = js.trim(text)
  t = lexer.strip_fences(t)
  t = lexer.strip_comments(t)
  return js.trim(t)
end

-- ---------------------------------------------------------------------------
-- 1.3 Strings
-- ---------------------------------------------------------------------------

local DQ_ESCAPES = { [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f",
  [110] = "\n", [114] = "\r", [116] = "\t" }

local function hex4(s, i)
  local h = sub(s, i, i + 3)
  if #h ~= 4 or not find(h, "^[0-9a-fA-F]+$") then return nil end
  return tonumber(h, 16)
end

--- Decodes the inside of a double-quoted string with JSON escapes. Raw
--- newlines and other control characters are kept (spec 1.4 rule 2 allows
--- them). An unknown escape keeps its backslash and character. A cut-off
--- \u escape keeps its raw text.
local function decode_dq(s)
  if not find(s, "\\", 1, true) then return s end
  local parts, n, i = {}, 0, 1
  while true do
    local j = find(s, "\\", i, true)
    if not j then
      n = n + 1; parts[n] = sub(s, i)
      break
    end
    n = n + 1; parts[n] = sub(s, i, j - 1)
    local e = byte(s, j + 1)
    if e == nil then
      n = n + 1; parts[n] = "\\"
      break
    elseif e == 117 then
      local cp = hex4(s, j + 2)
      if cp == nil then
        n = n + 1; parts[n] = sub(s, j, j + 1)
        i = j + 2
      else
        local nexti = j + 6
        if cp >= 0xD800 and cp <= 0xDBFF and sub(s, nexti, nexti + 1) == "\\u" then
          local lo = hex4(s, nexti + 2)
          if lo and lo >= 0xDC00 and lo <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
            nexti = nexti + 6
          end
        end
        if cp >= 0xD800 and cp <= 0xDFFF then cp = 0xFFFD end
        n = n + 1; parts[n] = js.utf8_char(cp)
        i = nexti
      end
    else
      local c = DQ_ESCAPES[e]
      n = n + 1; parts[n] = c or sub(s, j, j + 1)
      i = j + 2
    end
  end
  return concat(parts)
end
lexer.decode_dq = decode_dq

--- Decodes the inside of a single-quoted string: \' \\ \n \t, any other
--- escaped character is kept as is (without the backslash).
local function decode_sq(s)
  if not find(s, "\\", 1, true) then return s end
  return (s:gsub("\\(.?)", function(c)
    if c == "n" then return "\n" end
    if c == "t" then return "\t" end
    return c
  end))
end

-- ---------------------------------------------------------------------------
-- 1.3 Tokens
-- ---------------------------------------------------------------------------

local SINGLE = { [40] = "(", [41] = ")", [91] = "[", [93] = "]", [123] = "{", [125] = "}",
  [44] = ",", [58] = ":", [46] = ".", [63] = "?", [43] = "+", [42] = "*", [37] = "%" }

-- Tokens after which `-` is subtraction, not the sign of a number.
local VALUE_TOKENS = { num = true, str = true, ident = true, type = true, [")"] = true,
  ["]"] = true, ["true"] = true, ["false"] = true, ["null"] = true, state = true, fn = true }

local function is_name_start(b)
  return b ~= nil and ((b >= 97 and b <= 122) or (b >= 65 and b <= 90) or b == 95)
end

--- Splits source text into tokens. Never fails. The last token is "eof".
function lexer.tokenize(src)
  local toks, nt = {}, 0
  local i, n = 1, #src
  while i <= n do
    local _, e = find(src, "^[ \t\r]+", i)
    if e then i = e + 1 end
    if i > n then break end
    local c = byte(src, i)
    local single = SINGLE[c]
    if c == 10 then
      nt = nt + 1; toks[nt] = { t = "nl", s = i }
      i = i + 1
    elseif single then
      nt = nt + 1; toks[nt] = { t = single }
      i = i + 1
    elseif c == 61 or c == 33 or c == 62 or c == 60 then -- = ! > <
      local two = byte(src, i + 1) == 61
      local t
      if c == 61 then t = two and "==" or "="
      elseif c == 33 then t = two and "!=" or "!"
      elseif c == 62 then t = two and ">=" or ">"
      else t = two and "<=" or "<" end
      nt = nt + 1; toks[nt] = { t = t }
      i = i + (two and 2 or 1)
    elseif c == 38 or c == 124 then -- & | (single or double)
      nt = nt + 1; toks[nt] = { t = c == 38 and "&&" or "||" }
      i = i + (byte(src, i + 1) == c and 2 or 1)
    elseif c == 35 or (c == 47 and byte(src, i + 1) == 47) then -- comment
      local nl = find(src, "\n", i, true)
      i = nl or (n + 1)
    elseif c == 47 then
      nt = nt + 1; toks[nt] = { t = "/" }
      i = i + 1
    elseif c == 34 then -- "..."
      local j = i + 1
      local closed = false
      while j <= n do
        local k = find(src, '["\\]', j)
        if not k then j = n + 1; break end
        if byte(src, k) == 92 then
          j = k + 2
        else
          j = k + 1
          closed = true
          break
        end
      end
      local inner = sub(src, i + 1, closed and j - 2 or n)
      nt = nt + 1; toks[nt] = { t = "str", v = decode_dq(inner) }
      i = j
    elseif c == 39 then -- '...'
      local j = i + 1
      local closed = false
      while j <= n do
        local k = find(src, "['\\]", j)
        if not k then j = n + 1; break end
        if byte(src, k) == 92 then
          j = k + 2
        else
          j = k + 1
          closed = true
          break
        end
      end
      local inner = sub(src, i + 1, closed and j - 2 or n)
      nt = nt + 1; toks[nt] = { t = "str", v = decode_sq(inner) }
      i = j
    else
      local d1 = byte(src, i + 1)
      local neg = c == 45 and d1 ~= nil and d1 >= 48 and d1 <= 57
      if neg then
        local prev = toks[nt]
        if prev and VALUE_TOKENS[prev.t] then neg = false end
      end
      if c == 45 and not neg then
        nt = nt + 1; toks[nt] = { t = "-" }
        i = i + 1
      elseif neg or (c >= 48 and c <= 57) then
        local j = neg and i + 1 or i
        _, e = find(src, "^[0-9]+", j)
        j = e + 1
        if byte(src, j) == 46 then
          local _, fe = find(src, "^[0-9]+", j + 1)
          if fe then j = fe + 1 end
        end
        local b = byte(src, j)
        if b == 101 or b == 69 then
          j = j + 1
          b = byte(src, j)
          if b == 43 or b == 45 then j = j + 1 end
          local _, xe = find(src, "^[0-9]+", j)
          if xe then j = xe + 1 end
        end
        local text = sub(src, i, j - 1)
        local v = tonumber(text)
        if v == nil then v = 0 / 0 else v = v + 0.0 end
        nt = nt + 1; toks[nt] = { t = "num", v = v }
        i = j
      elseif c == 36 and is_name_start(byte(src, i + 1)) then -- $name
        local _, ne = find(src, "^[A-Za-z0-9_]+", i + 1)
        nt = nt + 1; toks[nt] = { t = "state", v = sub(src, i, ne), s = i }
        i = ne + 1
      elseif is_name_start(c) then
        local _, ne = find(src, "^[A-Za-z0-9_]+", i)
        local word = sub(src, i, ne)
        if word == "true" or word == "false" or word == "null" then
          nt = nt + 1; toks[nt] = { t = word }
        else
          nt = nt + 1; toks[nt] = { t = (c >= 65 and c <= 90) and "type" or "ident", v = word, s = i }
        end
        i = ne + 1
      elseif c == 64 and is_name_start(byte(src, i + 1)) then -- @name
        local _, ne = find(src, "^[A-Za-z0-9_]+", i + 1)
        nt = nt + 1; toks[nt] = { t = "fn", v = sub(src, i + 1, ne) }
        i = ne + 1
      else
        i = i + 1 -- any other character is skipped
      end
    end
  end
  nt = nt + 1; toks[nt] = { t = "eof", s = n + 1 }
  return toks
end

return lexer
