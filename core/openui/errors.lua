-- openui.errors: error codes, error objects and named limits.
--
-- Spec (spec/language.md): 8.1 drop and render, 8.2 error codes, 8.3 the
-- error object ({source, code, statementId, component, path, message, hint,
-- severity}). The core never raises on model input: every problem becomes one
-- of these objects, and every resource bound below is a named limit whose
-- overflow is reported with the code `x-limit-exceeded` (not a spec code; the
-- `x-` prefix marks it as an extension).
-- Pure module: no I/O, no globals.

local errors = {}

--- The codes of spec section 8.2, plus the extension code for limits.
errors.CODES = {
  ["unknown-component"] = "parser",
  ["missing-required"] = "parser",
  ["null-required"] = "parser",
  ["type-mismatch"] = "parser",
  ["excess-args"] = "parser",
  ["inline-reserved"] = "parser",
  ["unknown-function"] = "parser",
  ["query-cycle"] = "parser",
  ["no-root"] = "parser",
  ["parse-failed"] = "parser",
  ["parse-exception"] = "parser",
  ["runtime-error"] = "runtime",
  ["render-error"] = "runtime",
  ["tool-not-found"] = "query",
  ["tool-error"] = "query",
  ["mcp-error"] = "query",
  ["x-limit-exceeded"] = "parser",
}

--- Named limits. Hosts may pass their own values in the `limits` option.
errors.LIMITS = {
  -- Nesting of brackets, unary operators and calls in one expression.
  max_depth = 200,
  -- Reference chains followed while hoisting (a -> b -> c ...).
  max_ref_depth = 400,
  -- Evaluation steps for one evaluation of the tree (each node costs one).
  max_steps = 1000000,
  -- Elements produced by one @Each call.
  max_each = 10000,
  -- Errors kept per parse; later ones are dropped and one limit error is added.
  max_errors = 500,
}

--- Returns a limits table with the defaults filled in.
function errors.limits(overrides)
  local out = {}
  for k, v in pairs(errors.LIMITS) do out[k] = v end
  if type(overrides) == "table" then
    for k, v in pairs(overrides) do
      if errors.LIMITS[k] ~= nil and type(v) == "number" and v > 0 then out[k] = v end
    end
  end
  return out
end

local MESSAGES = {
  ["unknown-component"] = function(e)
    return 'Unknown component "' .. (e.component or "") .. '" - not found in the library'
  end,
  ["missing-required"] = function(e)
    return 'missing required field "' .. (e.path or "") .. '"'
  end,
  ["null-required"] = function(e)
    return 'required field "' .. (e.path or "") .. '" cannot be null'
  end,
  ["type-mismatch"] = function(e)
    return 'field "' .. (e.path or "") .. '" expects ' .. (e.expected or "another type")
      .. " but got " .. (e.actual or "another value")
  end,
  ["excess-args"] = function(e)
    return (e.component or "") .. " takes " .. tostring(e.declared) .. " arg(s), got "
      .. tostring(e.got)
  end,
  ["inline-reserved"] = function(e)
    return (e.component or "") .. "() must be a top-level statement, not used inline as a value"
  end,
  ["unknown-function"] = function(e)
    return 'Unknown function "@' .. (e.component or "")
      .. '": not a built-in, an action or a library function. The call evaluates to null'
  end,
  ["query-cycle"] = function(e)
    return "Queries " .. (e.cycle or "") .. " read each other's results, so none of them"
      .. " can run first. They do not run"
  end,
  ["no-root"] = function(e)
    if e.reason == "not-component" then return "root does not evaluate to a component" end
    if e.reason == "fallback" then
      return "No root statement. Rendering the first statement that calls the root component "
        .. (e.component or "")
    end
    if e.component and e.component ~= "" then
      return "No root statement, and no statement calls the root component " .. e.component
    end
    return "No root statement"
  end,
  ["parse-failed"] = function() return "The response has text but yields no statements" end,
  ["parse-exception"] = function(e) return "The parser failed: " .. tostring(e.detail or "") end,
  ["runtime-error"] = function(e) return tostring(e.detail or "Evaluation failed") end,
  ["x-limit-exceeded"] = function(e)
    return "Limit " .. tostring(e.limit) .. " exceeded; the rest was dropped"
  end,
}

--- Builds an error object (spec 8.3). `fields` may hold: statementId,
--- component, path, hint, severity, and message parts (expected, actual,
--- declared, got, reason, cycle, detail, limit) that only shape the message.
function errors.new(code, fields)
  fields = fields or {}
  local e = {
    source = fields.source or errors.CODES[code] or "parser",
    code = code,
    statementId = fields.statementId,
    component = fields.component,
    path = fields.path,
    hint = fields.hint,
    severity = fields.severity,
  }
  if e.path == "" then e.path = nil end
  local m = MESSAGES[code]
  local probe = {
    component = fields.component, path = fields.path, expected = fields.expected,
    actual = fields.actual, declared = fields.declared, got = fields.got,
    reason = fields.reason, cycle = fields.cycle, detail = fields.detail, limit = fields.limit,
  }
  e.message = fields.message or (m and m(probe)) or code
  return e
end

--- Appends an error to a list, respecting max_errors. Returns the error.
function errors.push(list, limits, code, fields)
  local max = limits and limits.max_errors or errors.LIMITS.max_errors
  if #list >= max then
    if not list.overflowed then
      list.overflowed = true
      list[#list + 1] = errors.new("x-limit-exceeded", { limit = "max_errors" })
    end
    return nil
  end
  local e = errors.new(code, fields)
  list[#list + 1] = e
  return e
end

return errors
