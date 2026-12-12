-- openui.serialize: a rendered tree back to OpenUI Lang text.
--
-- Spec (spec/language.md): 9.2 serialization. The entry statement comes
-- first; every other element that came from a named statement becomes its
-- own statement, children before parents. Props are written by position in
-- schema order, `null` holds an unfilled position, trailing nulls of
-- optional props are trimmed. Object keys are written unquoted when they are
-- valid names. Parentheses keep the grouping of expressions. Actions are
-- written back as action calls, and bindings as their `$name`.
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local json = require("openui.json")

local serialize = {}

local null = js.null

local PREC = { ["||"] = 2, ["&&"] = 3, ["=="] = 4, ["!="] = 4, [">"] = 5, ["<"] = 5,
  [">="] = 5, ["<="] = 5, ["+"] = 6, ["-"] = 6, ["*"] = 7, ["/"] = 7, ["%"] = 7 }

local function number_text(v)
  if v ~= v or v == math.huge or v == -math.huge then return "null" end
  return js.number_to_string(v)
end

local function key_text(k)
  if k:match("^[A-Za-z_][A-Za-z0-9_]*$") then return k end
  return json.quote(k)
end

local ast_text

local function operand(node, min, lib, depth)
  local inner = ast_text(node, lib, depth + 1)
  local p = 10
  if node.k == "Ternary" then p = 1
  elseif node.k == "BinOp" then p = PREC[node.op] or 0
  elseif node.k == "UnaryOp" then p = 8 end
  if p < min then return "(" .. inner .. ")" end
  return inner
end

local value_text

--- An AST node as source text.
ast_text = function(node, lib, depth)
  depth = depth or 0
  if depth > 200 then return "null" end
  local k = node.k
  if k == "Str" then return json.quote(node.v) end
  if k == "Num" then return number_text(node.v) end
  if k == "Bool" then return node.v and "true" or "false" end
  if k == "Null" then return "null" end
  if k == "Value" then return value_text(node.v, lib, nil, depth + 1) end
  if k == "Ph" or k == "StateRef" or k == "RuntimeRef" or k == "Ref" then return node.n end
  if k == "Arr" then
    local parts = {}
    for i = 1, #node.els do parts[i] = ast_text(node.els[i], lib, depth + 1) end
    return "[" .. table.concat(parts, ", ") .. "]"
  end
  if k == "Obj" then
    local parts = {}
    for i = 1, #node.entries do
      parts[i] = key_text(node.entries[i][1]) .. ": " .. ast_text(node.entries[i][2], lib, depth + 1)
    end
    return "{" .. table.concat(parts, ", ") .. "}"
  end
  if k == "BinOp" then
    local p = PREC[node.op] or 0
    return operand(node.left, p, lib, depth) .. " " .. node.op .. " " .. operand(node.right, p + 1, lib, depth)
  end
  if k == "UnaryOp" then return node.op .. operand(node.operand, 8, lib, depth) end
  if k == "Ternary" then
    return operand(node.cond, 2, lib, depth) .. " ? " .. operand(node.yes, 2, lib, depth) .. " : "
      .. operand(node.no, 2, lib, depth)
  end
  if k == "Member" then return operand(node.obj, 9, lib, depth) .. "." .. node.field end
  if k == "Index" then
    return operand(node.obj, 9, lib, depth) .. "[" .. ast_text(node.index, lib, depth + 1) .. "]"
  end
  if k == "Assign" then return node.target .. " = " .. ast_text(node.value, lib, depth + 1) end
  if k == "Comp" then
    local parts = {}
    for i = 1, #node.args do parts[i] = ast_text(node.args[i], lib, depth + 1) end
    local prefix = ""
    if lib and lib.calls[node.name] and node.name ~= "Action" then prefix = "@" end
    return prefix .. node.name .. "(" .. table.concat(parts, ", ") .. ")"
  end
  return "null"
end
serialize.ast = ast_text

local function step_text(s, lib, collector, depth)
  if s.type == "continue_conversation" then
    local msg = json.quote(s.message or "")
    if s.context ~= nil and s.context ~= null then
      return "@ToAssistant(" .. msg .. ", " .. value_text(s.context, lib, collector, depth + 1) .. ")"
    end
    return "@ToAssistant(" .. msg .. ")"
  elseif s.type == "open_url" then
    return "@OpenUrl(" .. json.quote(s.url or "") .. ")"
  elseif s.type == "set" then
    return "@Set(" .. s.target .. ", " .. (s.value_ast and ast_text(s.value_ast, lib, depth + 1) or "null") .. ")"
  elseif s.type == "reset" then
    return "@Reset(" .. table.concat(s.targets, ", ") .. ")"
  elseif s.type == "run" then
    return "@Run(" .. s.statement_id .. ")"
  elseif s.type == "custom_action" then
    local def = lib and lib.actions[s.name]
    local parts = {}
    if def then
      for i = 1, #def.params do
        parts[i] = value_text(js.get(s.params, def.params[i].name), lib, collector, depth + 1)
      end
      while #parts > 0 and parts[#parts] == "null" and not def.params[#parts].required do
        parts[#parts] = nil
      end
    end
    return "@" .. s.name .. "(" .. table.concat(parts, ", ") .. ")"
  end
  return nil
end

local element_text

local function element_value(el, lib, collector, depth)
  local id = el.statement_id
  if id and collector then
    if not collector.seen[id] then
      collector.seen[id] = true
      local expr = element_text(el, lib, collector, depth + 1)
      collector.list[#collector.list + 1] = { id = id, text = id .. " = " .. expr }
    end
    return id
  end
  return element_text(el, lib, collector, depth + 1)
end

--- A runtime value (or element, or AST) as source text.
value_text = function(v, lib, collector, depth)
  depth = depth or 0
  if depth > 200 then return "null" end
  local kind = js.kind(v)
  if kind == "undefined" or kind == "null" then return "null" end
  if kind == "string" then return json.quote(v) end
  if kind == "number" then return number_text(v) end
  if kind == "boolean" then return v and "true" or "false" end
  if kind == "element" then return element_value(v, lib, collector, depth) end
  if kind == "ast" then return ast_text(v, lib, depth + 1) end
  if kind == "binding" then return v.target end
  if kind == "plan" then
    local parts = {}
    for i = 1, #v.steps do
      local t = step_text(v.steps[i], lib, collector, depth)
      if t then parts[#parts + 1] = t end
    end
    if #parts == 1 then return parts[1] end
    return "Action([" .. table.concat(parts, ", ") .. "])"
  end
  if kind == "array" then
    local parts = {}
    for i = 1, #v do parts[i] = value_text(v[i], lib, collector, depth + 1) end
    return "[" .. table.concat(parts, ", ") .. "]"
  end
  if kind == "object" then
    local parts = {}
    for _, k in ipairs(v.keys) do
      parts[#parts + 1] = key_text(k) .. ": " .. value_text(v.vals[k], lib, collector, depth + 1)
    end
    return "{" .. table.concat(parts, ", ") .. "}"
  end
  return "null"
end
serialize.value = value_text

element_text = function(el, lib, collector, depth)
  local def = lib and lib.components[el.type]
  local args = {}
  if def then
    for i = 1, #def.params do
      args[i] = value_text(el.props.vals[def.params[i].name], lib, collector, depth + 1)
    end
    while #args > 0 and args[#args] == "null" and not def.params[#args].required do
      args[#args] = nil
    end
  else
    for _, k in ipairs(el.props.keys) do
      args[#args + 1] = value_text(el.props.vals[k], lib, collector, depth + 1)
    end
  end
  return el.type .. "(" .. table.concat(args, ", ") .. ")"
end

--- Serializes a rendered tree (spec 9.2). `state` (optional, an ordered
--- object of $name defaults) adds state declarations after the components;
--- null defaults are left out.
function serialize.tree(root, lib, state)
  local collector = { seen = {}, list = {} }
  local root_id = root.statement_id or "root"
  collector.seen[root_id] = true
  local lines = { root_id .. " = " .. element_text(root, lib, collector, 0) }
  for i = 1, #collector.list do lines[#lines + 1] = collector.list[i].text end
  if state then
    for _, k in ipairs(state.keys) do
      local v = state.vals[k]
      if v ~= null then lines[#lines + 1] = k .. " = " .. value_text(v, lib, collector, 0) end
    end
  end
  return table.concat(lines, "\n")
end

return serialize
