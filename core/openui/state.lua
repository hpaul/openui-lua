-- openui.state: the state store, form state and validation rules.
--
-- Spec (spec/language.md): 5.1 the store (a flat map from `$name` to value;
-- defaults apply only to keys with no value yet, a default that was never
-- changed may be replaced by a later parse, parsing again never deletes a
-- key, persisted values win over defaults), 5.3 form state (fields grouped
-- under the nearest form, page-level fields at the top level, each field
-- stored as `{ value, componentType }`), 5.4 validation rules (`required`,
-- `email`, `url`, `numeric`, `minLength`, `maxLength`, `min`, `max`,
-- `pattern`; every rule but `required` skips empty values; the first failing
-- rule gives the field its error).
--
-- The store keeps `$variables`, form objects (key: the form name) and
-- page-level fields (key: the field name) in one ordered map, like the
-- reference store, so a form-state payload is a plain snapshot.
-- Pure module: no I/O, no globals.

local js = require("openui.js")
local regex = require("openui.regex")

local state = {}

local null = js.null

--- Empty: null, "", an empty array, an object with no keys, or a form field
--- {value, componentType} whose value is empty.
local function is_empty(v)
  if v == nil or v == null or v == "" then return true end
  if js.is_array(v) then return #v == 0 end
  if js.is_object(v) then
    local inner = js.get(v, "value")
    if inner ~= nil then return is_empty(inner) end
    return #v.keys == 0
  end
  return false
end
state.is_empty = is_empty

--- Absolute URL with a scheme and a host: `scheme://host...`.
local function is_url(s)
  local scheme, rest = s:match("^([A-Za-z][A-Za-z0-9+.%-]*):(.*)$")
  if not scheme then return false end
  local host = rest:match("^//([^/?#]*)")
  if not host then return false end
  host = host:gsub("^[^@]*@", ""):gsub(":%d*$", "")
  if host == "" or host:find("%s") then return false end
  return true
end

local function number_arg(arg)
  if type(arg) == "number" then return arg end
  if type(arg) == "string" then return js.string_to_number(arg) end
  return js.to_number(arg)
end

local RULES = {}

function RULES.required(v)
  if is_empty(v) then return "This field is required" end
  if js.is_object(v) and #v.keys > 0 then
    local all_bool, any_true = true, false
    for _, k in ipairs(v.keys) do
      local x = v.vals[k]
      if type(x) ~= "boolean" then all_bool = false; break end
      if x then any_true = true end
    end
    if all_bool and not any_true then return "At least one option is required" end
  end
  return nil
end

function RULES.email(v)
  if is_empty(v) then return nil end
  -- ^[^\s@]+@[^\s@]+\.[^\s@]+$
  local bad = "Please enter a valid email"
  if type(v) ~= "string" or v:find("%s") or v:find("\194\160", 1, true) then return bad end
  local local_part, domain = v:match("^([^@]+)@([^@]+)$")
  if not local_part or not domain:find(".%..") then return bad end
  return nil
end

function RULES.url(v)
  if is_empty(v) then return nil end
  if type(v) ~= "string" or not is_url(v) then return "Please enter a valid URL" end
  return nil
end

function RULES.numeric(v)
  if is_empty(v) then return nil end
  if type(v) == "number" and v == v then return nil end
  if type(v) == "string" then
    local n = js.parse_float(v)
    if n == n and js.trim(v) ~= "" then return nil end
  end
  return "Must be a number"
end

local function as_number(v)
  if type(v) == "number" then return v end
  return js.parse_float(js.to_string(v))
end

function RULES.min(v, arg)
  if is_empty(v) then return nil end
  local n = as_number(v)
  if n ~= n then return nil end
  local m = number_arg(arg)
  if n >= m then return nil end
  return "Must be at least " .. js.number_to_string(m)
end

function RULES.max(v, arg)
  if is_empty(v) then return nil end
  local n = as_number(v)
  if n ~= n then return nil end
  local m = number_arg(arg)
  if n <= m then return nil end
  return "Must be no more than " .. js.number_to_string(m)
end

function RULES.minLength(v, arg)
  if is_empty(v) or type(v) ~= "string" then return nil end
  local m = number_arg(arg)
  if js.utf16_length(v) >= m then return nil end
  return "Must be at least " .. js.number_to_string(m) .. " characters"
end

function RULES.maxLength(v, arg)
  if is_empty(v) or type(v) ~= "string" then return nil end
  local m = number_arg(arg)
  if js.utf16_length(v) <= m then return nil end
  return "Must be no more than " .. js.number_to_string(m) .. " characters"
end

function RULES.pattern(v, arg)
  if is_empty(v) or type(v) ~= "string" or type(arg) ~= "string" then return nil end
  local re = regex.compile(arg)
  if not re then return nil end
  local hit = regex.test(re, v)
  if hit == false then return "Invalid format" end
  return nil
end

--- Rules from a rules object ({ required = true, maxLength = 80 }), in key
--- order; false and null values are skipped.
function state.parse_rules(rules)
  local out = {}
  if not js.is_object(rules) then return out end
  for _, k in ipairs(rules.keys) do
    local v = rules.vals[k]
    if v ~= false and v ~= nil and v ~= null then
      out[#out + 1] = { type = k, arg = v ~= true and v or nil }
    end
  end
  return out
end

-- ---------------------------------------------------------------------------
-- The store (spec 5.1)
-- ---------------------------------------------------------------------------

local Store = {}
Store.__index = Store

--- A new empty store.
function state.store()
  return setmetatable({ data = js.object(), pristine = {} }, Store)
end

local function same(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  return js.signature(a) == js.signature(b)
end

--- The raw value of a key (nil when absent).
function Store:get(key)
  return self.data.vals[key]
end

function Store:has(key)
  return self.data.vals[key] ~= nil
end

--- Writes a key. `pristine`: the value is a declared default that a later
--- parse may still replace (@Reset writes defaults this way). Returns true
--- when the stored value changed.
function Store:set(key, value, pristine)
  if value == nil then value = null end
  if pristine then self.pristine[key] = true else self.pristine[key] = nil end
  local old = self.data.vals[key]
  if old ~= nil and same(old, value) then return false end
  js.set(self.data, key, value)
  return true
end

--- Applies declared defaults (an ordered object): a key with no value gets
--- its default; a key still holding an earlier default gets the new one.
--- Values the user or an action produced are kept. Returns the changed keys.
function Store:initialize(defaults)
  local changed = {}
  if not js.is_object(defaults) then return changed end
  for _, key in ipairs(defaults.keys) do
    local v = defaults.vals[key]
    local old = self.data.vals[key]
    if old == nil then
      js.set(self.data, key, v)
      self.pristine[key] = true
      changed[#changed + 1] = key
    elseif self.pristine[key] and not same(old, v) then
      js.set(self.data, key, v)
      changed[#changed + 1] = key
    end
  end
  return changed
end

--- A shallow copy of the whole store, in key order.
function Store:snapshot()
  return js.copy_object(self.data)
end

-- ---------------------------------------------------------------------------
-- Form state (spec 5.3)
-- ---------------------------------------------------------------------------

--- A stored form field `{ value, componentType }` reads as its value.
function state.unwrap(v)
  if js.is_object(v) and v.vals.value ~= nil and v.vals.componentType ~= nil then
    return v.vals.value
  end
  return v
end

--- The store key a field writes to: its form, or its own name at page level.
function state.field_key(form, name)
  if form ~= nil then return form end
  return name
end

--- The current value of a field (nil when it was never written).
function state.field_value(store, form, name)
  if form == nil then return state.unwrap(store:get(name)) end
  local data = store:get(form)
  if not js.is_object(data) then return nil end
  return state.unwrap(data.vals[name])
end

--- Writes a field as `{ value, componentType }` under its form, or at page
--- level when `form` is nil. Returns the store key when it changed.
function state.set_field(store, form, component_type, name, value)
  local wrapped = js.object()
  js.set(wrapped, "value", value == nil and null or value)
  if component_type ~= nil then js.set(wrapped, "componentType", component_type) end
  if form == nil then
    if store:set(name, wrapped) then return name end
    return nil
  end
  local raw = store:get(form)
  local data = js.is_object(raw) and js.copy_object(raw) or js.object()
  js.set(data, name, wrapped)
  if store:set(form, data) then return form end
  return nil
end

--- The form state an event carries (spec 6.3): inside a form, that form's
--- fields under its name; outside, the whole page (`$variables` with plain
--- values and page-level fields).
function state.form_payload(store, form)
  if form ~= nil then
    local raw = store:get(form)
    if js.is_object(raw) then
      local o = js.object()
      js.set(o, form, raw)
      return o
    end
  end
  return store:snapshot()
end

-- ---------------------------------------------------------------------------
-- Validation (spec 5.4)
-- ---------------------------------------------------------------------------

--- Runs rules in order and returns the first error message, or nil.
--- Unknown rule names are ignored.
function state.validate(value, rules, custom)
  for i = 1, #rules do
    local r = rules[i]
    local fn = (custom and custom[r.type]) or RULES[r.type]
    if fn then
      local err = fn(value, r.arg)
      if err then return err end
    end
  end
  return nil
end

return state
