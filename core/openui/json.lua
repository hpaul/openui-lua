-- openui.json: JSON that keeps object key order.
--
-- Spec: prompt.md section 2 (a LibrarySpec is JSON, and positional order is
-- the key order of `properties`), language.md Appendix B (fixture files).
-- Objects decode to js.object (ordered keys), arrays to js.array, null to
-- js.null, numbers to floats. Decoding never raises: it returns nil and a
-- message. Encoding writes keys in insertion order and numbers with
-- JavaScript's Number::toString, like JSON.stringify.
-- Pure module: no I/O, no globals.

local js = require("openui.js")

local json = {}

local null = js.null
local byte, sub, find, char, format, concat =
  string.byte, string.sub, string.find, string.char, string.format, table.concat
local tonumber, tostring, type, getmetatable, pairs, ipairs, next =
  tonumber, tostring, type, getmetatable, pairs, ipairs, next

json.null = null

local MAX_DEPTH = 512

-- ---------------------------------------------------------------------------
-- Decode
-- ---------------------------------------------------------------------------

local ESCAPES = { [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f",
  [110] = "\n", [114] = "\r", [116] = "\t" }

local function hex4(s, i)
  local h = sub(s, i, i + 3)
  if #h ~= 4 or not find(h, "^[0-9a-fA-F]+$") then return nil end
  return tonumber(h, 16)
end

--- Decodes the body of a JSON string starting after the opening quote.
--- Returns the decoded text and the index after the closing quote, or nil.
local function decode_string(s, i)
  local parts, n = {}, 0
  local start = i
  while true do
    local j = find(s, '["\\%c]', i)
    if j == nil then return nil, "unterminated string" end
    local b = byte(s, j)
    if b == 34 then
      n = n + 1; parts[n] = sub(s, i, j - 1)
      return concat(parts), j + 1
    elseif b == 92 then
      n = n + 1; parts[n] = sub(s, i, j - 1)
      local e = byte(s, j + 1)
      if e == 117 then
        local cp = hex4(s, j + 2)
        if cp == nil then return nil, "bad unicode escape" end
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
      else
        local c = ESCAPES[e]
        if c == nil then return nil, "bad escape" end
        n = n + 1; parts[n] = c
        i = j + 2
      end
    else
      return nil, "control character in string"
    end
    if i - start > 0x7FFFFFFF then return nil, "string too long" end
  end
end
json.decode_string = decode_string

local decode_value

local function skip_ws(s, i)
  local _, e = find(s, "^[ \t\r\n]*", i)
  return e + 1
end

decode_value = function(s, i, depth)
  if depth > MAX_DEPTH then return nil, nil, "nesting too deep" end
  i = skip_ws(s, i)
  local b = byte(s, i)
  if b == 123 then -- {
    local obj = js.object()
    i = skip_ws(s, i + 1)
    if byte(s, i) == 125 then return obj, i + 1 end
    while true do
      if byte(s, i) ~= 34 then return nil, nil, "expected key at " .. i end
      local key, ni = decode_string(s, i + 1)
      if key == nil then return nil, nil, ni end
      i = skip_ws(s, ni)
      if byte(s, i) ~= 58 then return nil, nil, "expected ':' at " .. i end
      local v, ni2, err = decode_value(s, i + 1, depth + 1)
      if err then return nil, nil, err end
      js.set(obj, key, v)
      i = skip_ws(s, ni2)
      local c = byte(s, i)
      if c == 125 then return obj, i + 1 end
      if c ~= 44 then return nil, nil, "expected ',' or '}' at " .. i end
      i = skip_ws(s, i + 1)
    end
  elseif b == 91 then -- [
    local arr = js.array()
    i = skip_ws(s, i + 1)
    if byte(s, i) == 93 then return arr, i + 1 end
    while true do
      local v, ni, err = decode_value(s, i, depth + 1)
      if err then return nil, nil, err end
      arr[#arr + 1] = v
      i = skip_ws(s, ni)
      local c = byte(s, i)
      if c == 93 then return arr, i + 1 end
      if c ~= 44 then return nil, nil, "expected ',' or ']' at " .. i end
      i = i + 1
    end
  elseif b == 34 then
    local str, ni = decode_string(s, i + 1)
    if str == nil then return nil, nil, ni end
    return str, ni
  elseif b == 116 and sub(s, i, i + 3) == "true" then
    return true, i + 4
  elseif b == 102 and sub(s, i, i + 4) == "false" then
    return false, i + 5
  elseif b == 110 and sub(s, i, i + 3) == "null" then
    return null, i + 4
  else
    -- number: -?(0|[1-9][0-9]*)(.[0-9]+)?([eE][-+]?[0-9]+)?
    local j = i
    if byte(s, j) == 45 then j = j + 1 end
    local _, e = find(s, "^0", j)
    if not e then _, e = find(s, "^[1-9][0-9]*", j) end
    if not e then return nil, nil, "unexpected character at " .. i end
    j = e + 1
    if byte(s, j) == 46 then
      _, e = find(s, "^[0-9]+", j + 1)
      if not e then return nil, nil, "bad number at " .. i end
      j = e + 1
    end
    local c = byte(s, j)
    if c == 101 or c == 69 then
      _, e = find(s, "^[-+]?[0-9]+", j + 1)
      if not e then return nil, nil, "bad number at " .. i end
      j = e + 1
    end
    local v = tonumber(sub(s, i, j - 1))
    if v == nil then return nil, nil, "bad number at " .. i end
    return js.num(v), j
  end
end

--- Decodes JSON text. Returns the value, or nil and an error message.
function json.decode(s)
  if type(s) ~= "string" then return nil, "not a string" end
  local v, i, err = decode_value(s, 1, 0)
  if err then return nil, err end
  i = skip_ws(s, i)
  if i <= #s then return nil, "trailing text at " .. i end
  return v
end

-- ---------------------------------------------------------------------------
-- Encode
-- ---------------------------------------------------------------------------

local function escape_string(s)
  local out = s:gsub('[%c"\\]', function(c)
    local b = byte(c)
    if c == '"' then return '\\"' end
    if c == "\\" then return "\\\\" end
    if b == 8 then return "\\b" end
    if b == 9 then return "\\t" end
    if b == 10 then return "\\n" end
    if b == 12 then return "\\f" end
    if b == 13 then return "\\r" end
    return format("\\u%04x", b)
  end)
  return '"' .. out .. '"'
end
json.quote = escape_string

local encode_value

encode_value = function(v, out, depth)
  if depth > MAX_DEPTH then out[#out + 1] = "null"; return end
  local t = type(v)
  if v == nil or v == null then
    out[#out + 1] = "null"
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then
      out[#out + 1] = "null"
    else
      out[#out + 1] = js.number_to_string(v)
    end
  elseif t == "string" then
    out[#out + 1] = escape_string(v)
  elseif t == "table" then
    local mt = getmetatable(v)
    if mt == js.OBJECT then
      out[#out + 1] = "{"
      local first = true
      for _, k in ipairs(v.keys) do
        local val = v.vals[k]
        if not first then out[#out + 1] = "," end
        first = false
        out[#out + 1] = escape_string(k)
        out[#out + 1] = ":"
        encode_value(val, out, depth + 1)
      end
      out[#out + 1] = "}"
    elseif mt == js.ARRAY or (mt == nil and (v[1] ~= nil or next(v) == nil)) then
      out[#out + 1] = "["
      for i = 1, #v do
        if i > 1 then out[#out + 1] = "," end
        encode_value(v[i], out, depth + 1)
      end
      out[#out + 1] = "]"
    elseif mt == nil then
      -- A plain Lua table with string keys: keys sorted, for stable output.
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = "," end
        out[#out + 1] = escape_string(k)
        out[#out + 1] = ":"
        encode_value(v[k], out, depth + 1)
      end
      out[#out + 1] = "}"
    else
      out[#out + 1] = "null"
    end
  else
    out[#out + 1] = "null"
  end
end

--- Encodes a value as compact JSON text.
function json.encode(v)
  local out = {}
  encode_value(v, out, 0)
  return concat(out)
end

return json
