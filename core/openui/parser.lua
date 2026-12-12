-- openui.parser: statements and expressions.
--
-- Spec (spec/language.md): 1.4 statements (where a statement ends, including
-- multi-line ternaries), 1.5 expressions (Pratt parser, precedence table),
-- 1.6 grammar, 2.1 statement kinds, 4 rule 2 (implicit closing of the open
-- tail).
--
-- AST nodes are plain tables with a `k` field, as in the reference:
--   Str{v} Num{v} Bool{v} Null Arr{els} Obj{entries={{key, node}...}}
--   Ref{n} Ph{n} StateRef{n} RuntimeRef{n, ref_type} Comp{name, args, fn,
--   mapped} BinOp{op, left, right} UnaryOp{op, operand}
--   Ternary{cond, yes, no} Member{obj, field} Index{obj, index}
--   Assign{target, value}
-- A statement is {id, kind = "value"|"state"|"query"|"mutation", expr}.
-- Pure module: no I/O, no globals.

local lexer = require("openui.lexer")
local builtins = require("openui.builtins")

local parser = {}

local byte, sub, find = string.byte, string.sub, string.find

-- ---------------------------------------------------------------------------
-- 1.4 Statement boundaries (characters)
-- ---------------------------------------------------------------------------

--- Scans prepared text from `from` and finds where statements end.
--- A newline ends a statement when it is outside strings and brackets, no
--- ternary is open, no ternary branch is still empty, and the next
--- non-whitespace character has arrived and is not `?`.
--- Returns a list of {start, stop} byte ranges (stop = the newline) and the
--- start of the open tail. Every range starts in a clean scanner state, so
--- scanning a prefix again from a range end gives the same result.
function parser.scan_statements(text, from)
  local ranges = {}
  local n = #text
  local depth, ternary = 0, 0
  local after_colon = false -- a `:` closed a ternary and its branch is still empty
  local in_str = nil
  local start = from
  local i = from
  while i <= n do
    if in_str then
      local j = find(text, in_str == 34 and '["\\]' or "['\\]", i)
      if not j then break end
      if byte(text, j) == 92 then
        i = j + 2
      else
        in_str = nil
        i = j + 1
      end
    else
      local j = find(text, "[%S\n]", i)
      if not j then break end
      local c = byte(text, j)
      i = j + 1
      if c == 10 then
        if depth <= 0 and ternary <= 0 and not after_colon then
          local p = find(text, "[^ \t\r\n]", i)
          if p ~= nil and byte(text, p) ~= 63 then
            ranges[#ranges + 1] = { start, j }
            start = j + 1
          end
        end
      else
        after_colon = false
        if c == 34 or c == 39 then
          in_str = c
        elseif c == 40 or c == 91 or c == 123 then
          depth = depth + 1
        elseif c == 41 or c == 93 or c == 125 then
          if depth > 0 then depth = depth - 1 end
        elseif c == 63 and depth == 0 then
          ternary = ternary + 1
        elseif c == 58 and depth == 0 and ternary > 0 then
          ternary = ternary - 1
          after_colon = true
        end
      end
    end
  end
  return ranges, start
end

--- Implicit closing (spec 4 rule 2): closes an open string (adding `\` first
--- when the text ends mid-escape), then open brackets in reverse order. A
--- closing bracket that does not match the innermost open one is ignored.
--- Returns the closed text and whether anything had to be closed.
function parser.auto_close(input)
  local stack, sp = {}, 0
  local in_str = nil
  local esc = false
  local i, n = 1, #input
  while i <= n do
    if in_str then
      local j = find(input, in_str == 34 and '["\\]' or "['\\]", i)
      if not j then
        i = n + 1
        break
      end
      if byte(input, j) == 92 then
        if j == n then
          esc = true
          i = n + 1
          break
        end
        i = j + 2
      else
        in_str = nil
        i = j + 1
      end
    else
      local j = find(input, "[\"'%(%)%[%]{}]", i)
      if not j then break end
      local c = byte(input, j)
      if c == 34 or c == 39 then
        in_str = c
      elseif c == 40 or c == 91 or c == 123 then
        sp = sp + 1; stack[sp] = c
      elseif sp > 0 and ((c == 41 and stack[sp] == 40) or (c == 93 and stack[sp] == 91)
        or (c == 125 and stack[sp] == 123)) then
        stack[sp] = nil; sp = sp - 1
      end
      i = j + 1
    end
  end
  if not in_str and sp == 0 then return input, false end
  local out = { input }
  if in_str then
    if esc then out[#out + 1] = "\\" end
    out[#out + 1] = string.char(in_str)
  end
  for k = sp, 1, -1 do
    local c = stack[k]
    out[#out + 1] = c == 40 and ")" or (c == 91 and "]" or "}")
  end
  return table.concat(out), true
end

-- ---------------------------------------------------------------------------
-- 1.4 Statement boundaries (tokens)
-- ---------------------------------------------------------------------------

--- Splits tokens into raw statements {id, id_type, first, last, start, stop}:
--- `first..last` are the expression's token indexes (newlines skipped later),
--- `start` the offset of the name, `stop` the offset of the ending newline
--- or end of text. Lines that do not start with `name =` are skipped.
function parser.split(toks)
  local out = {}
  local pos, n = 1, #toks
  while pos <= n do
    while pos <= n and toks[pos].t == "nl" do pos = pos + 1 end
    if pos > n or toks[pos].t == "eof" then break end
    local tok = toks[pos]
    local tt = tok.t
    local skip = true
    if tt == "ident" or tt == "type" or tt == "state" then
      if toks[pos + 1] and toks[pos + 1].t == "=" then skip = false end
    end
    if skip then
      while pos <= n and toks[pos].t ~= "nl" and toks[pos].t ~= "eof" do pos = pos + 1 end
    else
      pos = pos + 2
      local first = pos
      local depth, ternary = 0, 0
      local after_colon = false
      local count = 0
      while pos <= n and toks[pos].t ~= "eof" do
        local t = toks[pos].t
        if t == "nl" then
          if depth <= 0 and ternary <= 0 and not after_colon then
            local peek = pos + 1
            while peek <= n and toks[peek].t == "nl" do peek = peek + 1 end
            local nt = toks[peek] and toks[peek].t or "eof"
            if nt ~= "?" then break end
          end
        else
          after_colon = false
          if t == "(" or t == "[" or t == "{" then depth = depth + 1
          elseif (t == ")" or t == "]" or t == "}") and depth > 0 then depth = depth - 1
          elseif t == "?" and depth == 0 then ternary = ternary + 1
          elseif t == ":" and depth == 0 and ternary > 0 then
            ternary = ternary - 1
            after_colon = true
          end
          count = count + 1
        end
        pos = pos + 1
      end
      if count > 0 then
        out[#out + 1] = {
          id = tok.v, id_type = tt, first = first, last = pos - 1,
          start = tok.s, stop = toks[pos] and toks[pos].s,
        }
      end
    end
  end
  return out
end

-- ---------------------------------------------------------------------------
-- 1.5 Expressions
-- ---------------------------------------------------------------------------

local PREC = {
  ["?"] = 1, ["||"] = 2, ["&&"] = 3, ["=="] = 4, ["!="] = 4,
  [">"] = 5, ["<"] = 5, [">="] = 5, ["<="] = 5, ["+"] = 6, ["-"] = 6,
  ["*"] = 7, ["/"] = 7, ["%"] = 7, ["."] = 9, ["["] = 9,
}
local PREC_UNARY = 8
local BINARY = { ["||"] = true, ["&&"] = true, ["=="] = true, ["!="] = true, [">"] = true,
  ["<"] = true, [">="] = true, ["<="] = true, ["+"] = true, ["-"] = true, ["*"] = true,
  ["/"] = true, ["%"] = true }

local EOF = { t = "eof" }
local NULL_NODE = { k = "Null" }

--- Field and object-key text: names, strings, numbers (as JavaScript prints
--- them), `$name` without the `$`; any other token reads as "?".
local function key_text(tok, number_to_string)
  local t = tok.t
  if t == "ident" or t == "type" or t == "str" then return tok.v end
  if t == "num" then return number_to_string(tok.v) end
  if t == "state" then return sub(tok.v, 2) end
  return "?"
end

--- Parses the expression tokens toks[first..last] (newlines are ignored).
--- Never fails. Nesting deeper than `max_depth` becomes Null and sets
--- `state.too_deep`.
function parser.parse_expression(toks, first, last, max_depth, number_to_string)
  local list, n = {}, 0
  for i = first, last do
    local t = toks[i]
    if t.t ~= "nl" then n = n + 1; list[n] = t end
  end
  local pos = 1
  local depth = 0
  local too_deep = false

  local function cur() return list[pos] or EOF end

  local parse_expr

  local function parse_comp()
    local name = list[pos].v
    pos = pos + 2 -- name and "("
    local args = {}
    while true do
      local t = cur().t
      if t == ")" or t == "eof" then break end
      args[#args + 1] = parse_expr(0)
      if cur().t == "," then pos = pos + 1 end
    end
    if cur().t == ")" then pos = pos + 1 end
    return { k = "Comp", name = name, args = args }
  end

  local function parse_prefix()
    local tok = cur()
    local t = tok.t
    if t == "str" then pos = pos + 1; return { k = "Str", v = tok.v } end
    if t == "num" then pos = pos + 1; return { k = "Num", v = tok.v } end
    if t == "true" then pos = pos + 1; return { k = "Bool", v = true } end
    if t == "false" then pos = pos + 1; return { k = "Bool", v = false } end
    if t == "null" then pos = pos + 1; return { k = "Null" } end
    if t == "[" then
      pos = pos + 1
      local els = {}
      while true do
        local tt = cur().t
        if tt == "]" or tt == "eof" then break end
        els[#els + 1] = parse_expr(0)
        if cur().t == "," then pos = pos + 1 end
      end
      if cur().t == "]" then pos = pos + 1 end
      return { k = "Arr", els = els }
    end
    if t == "{" then
      pos = pos + 1
      local entries = {}
      while true do
        local kt = cur()
        if kt.t == "}" or kt.t == "eof" then break end
        local key = key_text(kt, number_to_string)
        pos = pos + 1
        if cur().t == ":" then pos = pos + 1 end
        entries[#entries + 1] = { key, parse_expr(0) }
        if cur().t == "," then pos = pos + 1 end
      end
      if cur().t == "}" then pos = pos + 1 end
      return { k = "Obj", entries = entries }
    end
    if t == "state" then
      pos = pos + 1
      if cur().t == "=" then
        pos = pos + 1
        return { k = "Assign", target = tok.v, value = parse_expr(0) }
      end
      return { k = "StateRef", n = tok.v }
    end
    if t == "type" then
      local nxt = list[pos + 1]
      if nxt and nxt.t == "(" and (not builtins.is_builtin(tok.v) or tok.v == "Action") then
        return parse_comp()
      end
      pos = pos + 1
      return { k = "Ref", n = tok.v }
    end
    if t == "fn" then
      local nxt = list[pos + 1]
      if nxt and nxt.t == "(" then
        local call = parse_comp()
        if not builtins.is_builtin(call.name) then call.fn = true end
        return call
      end
      pos = pos + 1
      return { k = "Ref", n = tok.v }
    end
    if t == "ident" then pos = pos + 1; return { k = "Ref", n = tok.v } end
    if t == "!" or t == "-" then
      pos = pos + 1
      return { k = "UnaryOp", op = t, operand = parse_expr(PREC_UNARY) }
    end
    if t == "(" then
      pos = pos + 1
      local inner = parse_expr(0)
      if cur().t == ")" then pos = pos + 1 end
      return inner
    end
    pos = pos + 1 -- unknown token: skip it
    return { k = "Null" }
  end

  local function parse_infix(left)
    local t = cur().t
    pos = pos + 1
    if BINARY[t] then
      return { k = "BinOp", op = t, left = left, right = parse_expr(PREC[t]) }
    end
    if t == "?" then
      local yes = parse_expr(0)
      if cur().t == ":" then pos = pos + 1 end
      local no = parse_expr(0)
      return { k = "Ternary", cond = left, yes = yes, no = no }
    end
    if t == "." then
      local ft = cur()
      pos = pos + 1
      return { k = "Member", obj = left, field = key_text(ft, number_to_string) }
    end
    -- "["
    local index = parse_expr(0)
    if cur().t == "]" then pos = pos + 1 end
    return { k = "Index", obj = left, index = index }
  end

  parse_expr = function(min_prec)
    depth = depth + 1
    if depth > max_depth then
      too_deep = true
      -- Skip the rest: the statement is cut at this depth.
      pos = n + 1
      depth = depth - 1
      return NULL_NODE
    end
    local left = parse_prefix()
    while true do
      local p = PREC[cur().t]
      if p == nil or p <= min_prec then break end
      left = parse_infix(left)
    end
    depth = depth - 1
    return left
  end

  local expr = parse_expr(0)
  return expr, too_deep
end

--- Calls visit(node) for a node and every node below it (pre-order).
local function walk(node, visit, depth)
  depth = depth or 0
  if type(node) ~= "table" or depth > 10000 then return end
  visit(node)
  local k = node.k
  if k == "Comp" then
    for i = 1, #node.args do walk(node.args[i], visit, depth + 1) end
  elseif k == "Arr" then
    for i = 1, #node.els do walk(node.els[i], visit, depth + 1) end
  elseif k == "Obj" then
    for i = 1, #node.entries do walk(node.entries[i][2], visit, depth + 1) end
  elseif k == "BinOp" then
    walk(node.left, visit, depth + 1); walk(node.right, visit, depth + 1)
  elseif k == "UnaryOp" then
    walk(node.operand, visit, depth + 1)
  elseif k == "Ternary" then
    walk(node.cond, visit, depth + 1); walk(node.yes, visit, depth + 1)
    walk(node.no, visit, depth + 1)
  elseif k == "Member" then
    walk(node.obj, visit, depth + 1)
  elseif k == "Index" then
    walk(node.obj, visit, depth + 1); walk(node.index, visit, depth + 1)
  elseif k == "Assign" then
    walk(node.value, visit, depth + 1)
  end
end
parser.walk = walk

-- ---------------------------------------------------------------------------
-- 2.1 Statement kinds
-- ---------------------------------------------------------------------------

--- Classifies a statement: Query and Mutation as the whole right side first,
--- then `$name` on the left (state), then a value statement.
function parser.classify(id, id_type, expr)
  if expr.k == "Comp" and expr.name == "Query" then
    return { id = id, kind = "query", expr = expr }
  end
  if expr.k == "Comp" and expr.name == "Mutation" then
    return { id = id, kind = "mutation", expr = expr }
  end
  if id_type == "state" then return { id = id, kind = "state", expr = expr } end
  return { id = id, kind = "value", expr = expr }
end

--- Parses statement text (already prepared, already closed) into statements.
--- `opts.max_depth` bounds nesting; `opts.number_to_string` formats number
--- keys. Returns the statements and a list of ids cut at the depth limit.
function parser.parse_statements(text, opts)
  local toks = lexer.tokenize(text)
  local raws = parser.split(toks)
  local out, cut = {}, nil
  for i = 1, #raws do
    local r = raws[i]
    local expr, too_deep = parser.parse_expression(toks, r.first, r.last, opts.max_depth,
      opts.number_to_string)
    local st = parser.classify(r.id, r.id_type, expr)
    st.start, st.stop = r.start, r.stop
    out[#out + 1] = st
    if too_deep then
      cut = cut or {}
      cut[#cut + 1] = r.id
    end
  end
  return out, cut
end

return parser
