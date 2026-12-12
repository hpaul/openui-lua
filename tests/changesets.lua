-- Changeset checks for the session API (core/openui/session.lua).
--
-- Usage: luajit tests/changesets.lua   or   lua tests/changesets.lua
--
-- A test host keeps a mirror of the tree built only from changesets: it
-- copies a node when its id is added or changed and drops it when removed.
-- The checks:
--   1. After every changeset the mirror draws the same tree as the session
--      (nothing changed without being listed), for every fixture program
--      streamed one character at a time.
--   2. Every id in `changed` really differs from the mirror's copy (the
--      content-equality gate: no node is listed without a change).
--   3. Replaying all changesets gives the tree of a batch parse.
--   4. Finished statements stay out of `changed` while later ones stream.
--   5. A state write evaluates and lists only the nodes that read that key.

local function script_dir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return path:match("^(.*)/[^/]*$") or "."
end
package.path = script_dir() .. "/?.lua;" .. package.path

local harness = require("harness")
local openui = harness.openui
local js, json = openui.js, openui.json
local NODE = require("openui.session").NODE

local pass, fail = 0, 0
local function ok(name, cond, detail)
  if cond then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail and (": " .. detail) or ""))
  end
end

-- ---------------------------------------------------------------------------
-- The mirror host
-- ---------------------------------------------------------------------------

local function copy_of(node)
  return { type = node.type, props = node.props, keys = node.prop_keys,
    pending = node.pending, value = node.value, awaiting = node.awaiting }
end

--- One node's own content: child nodes appear as their ids.
local function shallow(c)
  local parts = { c.type, c.pending and "P" or "-" }
  for i = 1, #c.keys do
    parts[#parts + 1] = c.keys[i] .. "=" .. js.signature(c.props[c.keys[i]], function(t)
      if getmetatable(t) == NODE then return "#" .. t.id end
    end)
  end
  parts[#parts + 1] = "value=" .. js.signature(c.value)
  for _, a in ipairs(c.awaiting or {}) do parts[#parts + 1] = "await=" .. a.name end
  return table.concat(parts, " ")
end

--- The whole tree under `id` as text, read through `get(id)`; ids are left
--- out so trees of two sessions compare.
local function draw(get, id, depth)
  depth = depth or 0
  local c = get(id)
  if not c then return "<missing " .. tostring(id) .. ">" end
  if depth > 100 then return "<deep>" end
  local parts = { c.type }
  for i = 1, #c.keys do
    parts[#parts + 1] = c.keys[i] .. "=" .. js.signature(c.props[c.keys[i]], function(t)
      if getmetatable(t) == NODE then return "(" .. draw(get, t.id, depth + 1) .. ")" end
    end)
  end
  parts[#parts + 1] = "value=" .. js.signature(c.value)
  return table.concat(parts, " ")
end

local function new_mirror()
  return { nodes = {}, root = nil, false_changes = 0, problems = {} }
end

--- Applies a changeset to the mirror, checking it against the session.
local function apply(mirror, s, ch)
  for _, id in ipairs(ch.removed) do
    if not mirror.nodes[id] then mirror.problems[#mirror.problems + 1] = "removed unknown " .. id end
    if s:node(id) then mirror.problems[#mirror.problems + 1] = "removed but live " .. id end
    mirror.nodes[id] = nil
  end
  for _, id in ipairs(ch.added) do
    if mirror.nodes[id] then mirror.problems[#mirror.problems + 1] = "added twice " .. id end
    local n = s:node(id)
    if not n then
      mirror.problems[#mirror.problems + 1] = "added but not live " .. id
    else
      mirror.nodes[id] = copy_of(n)
    end
  end
  for _, id in ipairs(ch.changed) do
    local before = mirror.nodes[id]
    local n = s:node(id)
    if not before or not n then
      mirror.problems[#mirror.problems + 1] = "changed unknown " .. id
    else
      local after = copy_of(n)
      if shallow(before) == shallow(after) then mirror.false_changes = mirror.false_changes + 1 end
      mirror.nodes[id] = after
    end
  end
  local root = s:root()
  mirror.root = root and root.id or nil
end

local function mirror_draw(mirror)
  if not mirror.root then return "<none>" end
  return draw(function(id) return mirror.nodes[id] end, mirror.root)
end

local function live_draw(s)
  local root = s:root()
  if not root then return "<none>" end
  return draw(function(id)
    local n = s:node(id)
    return n and copy_of(n)
  end, root.id)
end

local function session(extra)
  local opts = { library = harness.lib, functions = harness.functions }
  for k, v in pairs(extra or {}) do opts[k] = v end
  return openui.session(opts)
end

local function set_of(list)
  local out = {}
  for _, v in ipairs(list) do out[v] = true end
  return out
end

local function by_statement(s, name)
  for _, n in pairs(s.nodes) do
    if n.statement == name then return n end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- 1 to 3: every fixture program, streamed one character at a time
-- ---------------------------------------------------------------------------

local programs, streams, steps = 0, 0, 0
local total_false = 0
for _, id in ipairs(harness.case_dirs()) do
  local files = harness.case_files(id)
  local text = (files["input.oui"] or files["chunks.json"]) and harness.case_text(files) or nil
  if text then
    programs = programs + 1
    local s = session()
    local mirror = new_mirror()
    local first_bad = nil
    for k = 1, #text do
      local ch = s:push(text:sub(k, k))
      apply(mirror, s, ch)
      steps = steps + 1
      if not first_bad and mirror_draw(mirror) ~= live_draw(s) then first_bad = k end
    end
    apply(mirror, s, s:finish())
    streams = streams + 1
    ok(id .. " mirror follows every chunk", first_bad == nil, first_bad and ("differs after char " .. first_bad))
    ok(id .. " changesets are consistent", #mirror.problems == 0, table.concat(mirror.problems, "; "))
    ok(id .. " no unchanged node listed as changed", mirror.false_changes == 0,
      mirror.false_changes .. " false changes")
    total_false = total_false + mirror.false_changes
    local batch = session()
    batch:update(text, false)
    ok(id .. " replay equals batch tree", mirror_draw(mirror) == live_draw(batch),
      mirror_draw(mirror) .. "\n    vs " .. live_draw(batch))
  end
end

-- ---------------------------------------------------------------------------
-- 4: finished statements stay out of `changed`
-- ---------------------------------------------------------------------------

do
  local text = 'root = Stack([title, a, b])\ntitle = Text("Trip")\na = Text("A")\nb = Card("B", [Text("inner")])\n'
  local s = session()
  local done_line = {} -- statement name -> true once its line is finished
  local listed_after_done = {}
  local typed = ""
  for k = 1, #text do
    typed = typed .. text:sub(k, k)
    local ch = s:push(text:sub(k, k))
    local changed = set_of(ch.changed)
    for name in pairs(done_line) do
      local n = by_statement(s, name)
      if n and changed[n.id] then listed_after_done[#listed_after_done + 1] = name .. "@" .. k end
    end
    -- A line is finished once the next statement has started.
    for name in typed:gmatch("\n(%w+) = [^\n]*\n%w") do done_line[name] = true end
  end
  ok("finished statements stay out of changed", #listed_after_done == 0,
    table.concat(listed_after_done, ", "))
  local ch = s:finish()
  local root = s:root()
  ok("finish of a finished text changes nothing visible", #ch.added == 0 and #ch.removed == 0,
    json.encode({ #ch.added, #ch.removed }))
  ok("root has three children", root and #root.children == 3)
end

-- A node is pending while its statement is the open tail of the stream. The
-- stream closes a statement when the next one starts (or the stream ends).
do
  local s = session()
  s:push('root = Stack([a])\na = Text("Hel')
  local a = by_statement(s, "a")
  ok("pending node while its statement streams", a and a.pending == true)
  local ch = s:push('lo")\nb')
  ok("pending cleared when the next statement starts", a and a.pending == false
    and set_of(ch.changed)[a.id] == true)
  ok("node identity kept while streaming", by_statement(s, "a") == a)
end

-- ---------------------------------------------------------------------------
-- 5: a state write touches only the nodes that read the key
-- ---------------------------------------------------------------------------

do
  local text = table.concat({
    '$q = ""',
    'root = Stack([search, echo, other, Card("Box", [deep])])',
    'search = Input("search", "Search", $q)',
    'echo = Text("You typed: " + $q)',
    'other = Text("Static")',
    'deep = Text(@Upper($q))',
  }, "\n")
  local s = session()
  local mirror = new_mirror()
  apply(mirror, s, s:update(text, false))
  local search, echo, other, deep = by_statement(s, "search"), by_statement(s, "echo"),
    by_statement(s, "other"), by_statement(s, "deep")
  local units_before = s.stats.units
  local ch = s:write(search.id, "late")
  apply(mirror, s, ch)
  local changed = set_of(ch.changed)
  ok("write lists the readers", changed[search.id] and changed[echo.id] and changed[deep.id],
    json.encode(ch.changed))
  ok("write lists nothing else", #ch.changed == 3 and #ch.added == 0 and #ch.removed == 0,
    json.encode(ch.changed))
  ok("write evaluates only the readers", s.stats.units - units_before == 3,
    tostring(s.stats.units - units_before) .. " units evaluated")
  ok("unrelated node keeps its props table", not changed[other.id])
  ok("mirror follows the write", mirror_draw(mirror) == live_draw(s))
  ok("store holds the write", s:get("$q") == "late")
  ok("text shows the write", echo.props.text == "You typed: late")
  ok("field value", s:field(search.id).value == "late")

  -- Writing the same value again changes nothing.
  ch = s:write(search.id, "late")
  ok("same write is a no-op", #ch.changed == 0, json.encode(ch.changed))
end

-- A form field write lists only that field.
do
  local s = session()
  s:update(table.concat({
    'root = Stack([Form("trip", [who, when, go]), note])',
    'who = Input("who", "Name", null, {required: true})',
    'when = Input("when", "Date")',
    'go = Button("Book", @ToAssistant("Book"))',
    'note = Text("Fill in the form")',
  }, "\n"), false)
  local who, when = by_statement(s, "who"), by_statement(s, "when")
  ok("field error before typing", s:field(who.id).error ~= nil)
  local valid = s:validate("trip")
  ok("form does not validate when empty", valid == false)
  local ch = s:write(who.id, "Ana")
  ok("form field write lists only that field", #ch.changed == 1 and ch.changed[1] == who.id,
    json.encode(ch.changed))
  ok("other field of the form untouched", not set_of(ch.changed)[when.id])
  ok("form validates after typing", (s:validate("trip")))
  ok("form state stored under the form", json.encode(s:state()) == '{"trip":{"who":{"value":"Ana","componentType":"input"}}}',
    json.encode(s:state()))
end

-- A query result that does not change what a node shows does not list it.
do
  local results = { open = { rows = { 1, 2 } }, closed = { rows = { 3, 4 } } }
  local s = session{ tools = {
    listTickets = function(args) return results[js.get(args, "status")] or { rows = {} } end,
  } }
  s:update(table.concat({
    '$status = "open"',
    'root = Stack([filter, Metric("Tickets", @Count(tickets.rows)), Text("Static")])',
    'filter = Input("status", "Status", $status)',
    'tickets = Query("listTickets", {status: $status}, {rows: []})',
  }, "\n"), false)
  local root = s:root()
  local metric = root.children[2]
  ok("query result shown", metric.props.value == 2, tostring(metric.props.value))
  local ch = s:write(by_statement(s, "filter").id, "closed")
  ok("query rerun with same count lists only the field", #ch.changed == 1, json.encode(ch.changed))
  ok("metric unchanged", metric.props.value == 2)
end

-- Async tools: the result arrives later through on_changes.
do
  local pending_done, delivered = nil, {}
  local s = session{
    tools = { slow = function(_, done) pending_done = done end },
    on_changes = function(ch) delivered[#delivered + 1] = ch end,
  }
  s:update('root = Stack([Metric("N", q.n)])\nq = Query("slow", {}, {n: 0})', false)
  local metric = s:root().children[1]
  ok("async query shows defaults first", metric.props.value == 0)
  pending_done(nil, { n = 5 })
  ok("async result delivered", #delivered == 1 and delivered[1].changed[1] == metric.id,
    json.encode(delivered))
  ok("async result shown", metric.props.value == 5)
end

-- An async mutation is awaited before the next action runs.
do
  local finish, events = nil, {}
  local s = session{
    tools = { save = function(_, done) finish = done end },
    on_action = function(ev) events[#events + 1] = ev.humanFriendlyMessage end,
  }
  s:update('root = Stack([go, Text(m.status)])\nm = Mutation("save", {})\ngo = Button("Go", Action([@Run(m), @ToAssistant("Saved")]))', false)
  local status = s:root().children[2]
  local ch = s:press(by_statement(s, "go").id)
  ok("mutation loading shown", status.props.text == "loading" and set_of(ch.changed)[status.id] == true)
  ok("next action waits for the mutation", #events == 0)
  finish(nil, { id = 1 })
  ok("next action runs after success", #events == 1 and events[1] == "Saved")
  local ch2 = s:take_changes()
  ok("mutation success shown", status.props.text == "success" and set_of(ch2.changed)[status.id] == true)
end

-- Persisted state wins over defaults; defaults never overwrite user values.
do
  local s = session{ state = { ["$n"] = 3 } }
  s:update('$n = 1\nroot = Stack([Text("" + $n)])', false)
  ok("persisted state wins", s:root().children[1].props.text == "3")
  local s2 = session()
  s2:push('$n = 1\nroot = Stack([b, Text("" + $n)])\nb = Button("Up", @Set($n, $n + 1))\n')
  s2:finish()
  s2:press(by_statement(s2, "b").id)
  s2:update(s2.text .. 'x = Text("more")\n', false)
  ok("reparse keeps a user value", s2:get("$n") == 2, tostring(s2:get("$n")))
end

-- Errors reach on_error at stream end; cycles never run; nothing raises.
do
  local reported, calls = nil, 0
  local s = session{
    tools = { t = function() calls = calls + 1; return {} end },
    on_error = function(list) reported = list end,
  }
  s:push('root = Stack([Nope("x"), Text(a.v)])\na = Query("t", {x: b.v}, {v: "1"})\nb = Query("t", {x: a.v}, {v: "2"})\n')
  ok("no error report while streaming", reported == nil)
  s:finish()
  local codes = {}
  for _, e in ipairs(reported or {}) do codes[e.code] = true end
  ok("errors reported at stream end", codes["unknown-component"] and codes["query-cycle"], json.encode(s:errors()))
  ok("queries in a cycle never run", calls == 0, tostring(calls))
  local missing = nil
  local s2 = session{ on_error = function(list) missing = list end }
  s2:update('root = Stack([Text(q.v)])\nq = Query("absent", {}, {v: "d"})', false)
  ok("tool-not-found reported", missing and missing[1] and missing[1].code == "tool-not-found")
  ok("missing tool keeps defaults", s2:root().children[1].props.text == "d")
  local raised = false
  local okc = pcall(function()
    local s3 = session()
    s3:press(999)
    s3:write(999, "x")
    s3:update(string.rep("(", 5000) .. "\0\255 = = $", true)
    s3:update("root = Stack([Text(\"a\")])", false)
    s3:write(s3:root().id, "x")
    s3:push(nil)
    s3:update(nil)
  end)
  ok("hostile calls never raise", okc and not raised)
end

-- Replacing the text (not an extension) keeps state and reuses nodes.
do
  local s = session()
  s:update('$v = "a"\nroot = Stack([t, Text("x")])\nt = Text($v)', false)
  local t = by_statement(s, "t")
  s:update('$v = "b"\nroot = Stack([t, Text("y")])\nt = Text($v)', false)
  ok("replaced text reuses the node", by_statement(s, "t") == t)
  ok("pristine default follows the new text", s:get("$v") == "b")
end

print(string.format("changesets: %d passed, %d failed (%d programs, %d streams, %d chunk steps, %d false changes)",
  pass, fail, programs, streams, steps, total_false))
print(string.format("runtime: %s", jit and jit.version or _VERSION))
if fail > 0 then os.exit(1) end
os.exit(0)
