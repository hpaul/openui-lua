-- openui: a pure-Lua client for OpenUI Lang 1.0 (spec/language.md).
--
-- Public API:
--   openui.library(spec)            compile a LibrarySpec (JSON text or a
--                                   decoded openui.json value) -> lib | nil, err
--   openui.parse(text, lib, opts)   parse complete text -> program
--   openui.stream(lib, opts)        streaming parser: s:push(chunk) -> program,
--                                   s:finish() -> program (equals openui.parse)
--   openui.evaluate(program, opts)  evaluate the tree -> root element | nil,
--                                   runtime errors
--   openui.merge(existing, patch)   merge an edit-mode patch -> text
--   openui.session(opts)            the host interface: state, actions,
--                                   queries, stable nodes and changesets
--                                   (see openui/session.lua, core/API.md)
--   openui.json, openui.js, openui.null
-- Options: `limits` (openui.errors.LIMITS); for evaluate also `functions`
-- (library function implementations, name -> function(args)), `get_state`,
-- `resolve_ref`.
-- Nothing here raises on model output. Pure module: no I/O, no globals.

local js = require("openui.js")
local json = require("openui.json")
local library = require("openui.library")
local stream = require("openui.stream")
local evaluate = require("openui.evaluate")
local edit = require("openui.edit")
local session = require("openui.session")
local errors = require("openui.errors")

local openui = {
  VERSION = "0.1.0",
  SPEC = "1.0",
  js = js,
  json = json,
  null = js.null,
  errors = errors,
}

function openui.library(spec)
  if type(spec) == "string" then
    local decoded, err = json.decode(spec)
    if decoded == nil then return nil, "library JSON: " .. tostring(err) end
    spec = decoded
  end
  local ok, lib, err = pcall(library.compile, spec)
  if not ok then return nil, tostring(lib) end
  return lib, err
end

function openui.parse(text, lib, opts)
  return stream.parse(text, lib, opts)
end

function openui.stream(lib, opts)
  return stream.new(lib, opts)
end

function openui.evaluate(program, opts)
  return evaluate.tree(program, opts)
end

function openui.session(opts)
  return session.new(opts)
end

function openui.merge(existing, patch)
  local ok, merged = pcall(edit.merge, existing, patch)
  if not ok then return existing end
  return merged
end

return openui
