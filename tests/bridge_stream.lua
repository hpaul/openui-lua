-- Checks the pure parts of hosts/koreader/stream.lua: the URL parser, the
-- request builder, the JSON body and the HTTP/1.1 chunked decoder. No
-- KOReader and no network.
--
-- Usage: luajit tests/bridge_stream.lua   or   lua tests/bridge_stream.lua

local L = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or ".") .. "/lib.lua")
local ROOT = L.ROOT
package.path = ROOT .. "/core/?.lua;" .. ROOT .. "/core/?/init.lua;" .. ROOT .. "/hosts/?.lua;" .. package.path

local stream = require("koreader.stream")
local json = require("openui.json")
local js = require("openui.js")

local S = L.suite("bridge_stream")
local ok = S.ok

local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- An HTTP response as Node writes it: one chunk per piece.
local function chunked(pieces, extra_head)
  local out = { "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n" .. (extra_head or "")
    .. "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" }
  for _, p in ipairs(pieces) do
    out[#out + 1] = string.format("%x\r\n%s\r\n", #p, p)
  end
  out[#out + 1] = "0\r\n\r\n"
  return table.concat(out)
end

-- Feeds `parts` in order, then finish(). Returns the pieces, done, err; and
-- whether any call raised.
local function run(parts, no_finish)
  local d = stream.decoder()
  local got, done, err = {}, false, nil
  local raised = false
  local function take(ok_, pieces, d_, e_)
    if not ok_ then raised = pieces; return end
    for _, p in ipairs(pieces) do got[#got + 1] = p end
    done = done or d_
    err = err or e_
  end
  for _, part in ipairs(parts) do take(pcall(d.feed, d, part)) end
  if not no_finish then take(pcall(d.finish, d)) end
  return got, done, err, raised
end

local function split_every(text, size)
  local parts = {}
  for i = 1, #text, size do parts[#parts + 1] = text:sub(i, i + size - 1) end
  return parts
end

-- parse_url ------------------------------------------------------------------

do
  local h, p, path = stream.parse_url("http://192.168.1.171:8787/turn")
  ok("url ip:port/path", h == "192.168.1.171" and p == 8787 and path == "/turn")
  h, p, path = stream.parse_url("http://example.local")
  ok("url default port and path", h == "example.local" and p == 80 and path == "/")
  ok("url https refused", stream.parse_url("https://x/turn") == nil)
  ok("url bad port", stream.parse_url("http://x:99999/") == nil)
  ok("url empty host", stream.parse_url("http://:80/") == nil)
  ok("url not a string", stream.parse_url(nil) == nil)
end

-- build_request ----------------------------------------------------------------

do
  local req = stream.build_request("10.0.0.2", 8787, "/turn", '{"turns":[]}')
  local want = "POST /turn HTTP/1.1\r\nHost: 10.0.0.2:8787\r\nContent-Type: application/json\r\n"
    .. "Content-Length: 12\r\nAccept: text/plain\r\nConnection: close\r\n\r\n" .. '{"turns":[]}'
  ok("request bytes", req == want, req)
  ok("request port 80 host", stream.build_request("h", 80, "/", ""):find("\r\nHost: h\r\n", 1, true) ~= nil)
end

-- encode_turns -------------------------------------------------------------------

do
  local body = stream.encode_turns({
    { role = "user", text = "Café \"quoted\"\nline", images = { "iVBORw0KGgo=", "AAAA" } },
    { role = "assistant", text = "root = Card([])" },
    { role = "user", images = {} , text = "next" },
  })
  local v = json.decode(body)
  local turns = v and js.get(v, "turns")
  ok("turns decode", turns ~= nil, body)
  if turns then
    ok("turn count", #turns == 3)
    ok("turn 1 text", js.get(turns[1], "text") == "Café \"quoted\"\nline")
    ok("turn 1 images", #js.get(turns[1], "images") == 2 and js.get(turns[1], "images")[1] == "iVBORw0KGgo=")
    ok("turn 2 role", js.get(turns[2], "role") == "assistant")
    ok("empty images left out", js.get(turns[3], "images") == nil)
  end
  ok("no turns", stream.encode_turns({}) == '{"turns":[]}')
end

-- decoder: the examples, whole and cut everywhere ------------------------------------

local examples = { "tests/fixtures/pages/cafe/1-try.oui", "tests/fixtures/pages/hotels.oui", "tests/fixtures/pages/trip.oui" }
for _, rel in ipairs(examples) do
  local text = read(ROOT .. "/" .. rel)
  -- Pieces of 6 bytes, as the fake bridge sends them (bytes here, so some cut
  -- a UTF-8 character: the decoder must not care).
  local pieces = split_every(text, 6)
  local resp = chunked(pieces)

  local got, done, err = run({ resp })
  ok(rel .. " whole: done", done and not err, err)
  ok(rel .. " whole: text", table.concat(got) == text)
  ok(rel .. " whole: pieces kept", #got == #pieces)

  got, done, err = run(split_every(resp, 1))
  ok(rel .. " byte by byte", done and table.concat(got) == text and #got == #pieces, err)

  local bad = 0
  for cut = 0, #resp do
    got, done, err = run({ resp:sub(1, cut), resp:sub(cut + 1) })
    if not done or err or table.concat(got) ~= text then bad = bad + 1 end
  end
  ok(rel .. " every two-part cut (" .. (#resp + 1) .. ")", bad == 0, bad .. " bad cuts")

  -- A reply without its last chunk is an error, even when all text came.
  got, done, err = run({ resp:sub(1, #resp - 5) })
  ok(rel .. " no last chunk is an error", not done and err ~= nil and table.concat(got) == text, err)
  got, done, err = run({ resp:sub(1, math.floor(#resp / 2)) })
  ok(rel .. " cut in the middle is an error", not done and err ~= nil and #table.concat(got) < #text, err)
end

-- decoder: other shapes ---------------------------------------------------------------

do
  local got, done, err = run({ chunked({ "héllo ", "wörld" }, "X-Extra: 1\r\n") })
  ok("utf-8 pieces whole", done and got[1] == "héllo " and got[2] == "wörld", err)

  local resp = "HTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n"
    .. "5;ext=1\r\nhello\r\n0\r\nX-Trailer: a\r\n\r\n"
  got, done, err = run({ resp })
  ok("chunk extension and trailer", done and table.concat(got) == "hello", err)

  got, done, err = run({ "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhel", "lo" }, true)
  ok("content-length body", done and table.concat(got) == "hello", err)

  got, done, err = run({ "HTTP/1.1 200 OK\r\n\r\nhello ", "world" })
  ok("body until close", done and table.concat(got) == "hello world", err)

  got, done, err = run({ "HTTP/1.1 400 Bad Request\r\nContent-Length: 48\r\n\r\n"
    .. "Bad request: the last turn must be a user turn.\n" }, true)
  ok("400 reports the body", not done and err == "HTTP 400: Bad request: the last turn must be a user turn.", err)
  ok("400 delivers no text", #got == 0)

  got, done, err = run({ "HTTP/1.1 502 Bad Gateway\r\nTransfer-Encoding: chunked\r\n\r\n4\r\noops\r\n0\r\n\r\n" })
  ok("502 chunked reports the body", err == "HTTP 502: oops" and #got == 0, err)

  got, done, err = run({})
  ok("closed without a reply", not done and err ~= nil)

  -- After done, more bytes change nothing.
  local d = stream.decoder()
  local _, dn = d:feed(chunked({ "a" }))
  local more, dn2 = d:feed("garbage")
  ok("feed after done", dn and dn2 and #more == 0)
end

-- decoder: bad input never raises ------------------------------------------------------

do
  local cases = {
    { "not http", { "SMTP ready\r\n\r\n" } },
    { "bad status", { "HTTP/1.1 abc\r\n\r\n" } },
    { "bad hex", { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nhi\r\n" } },
    { "hex too long", { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n123456789\r\n" } },
    { "chunk too large", { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nfffffff\r\n" } },
    { "missing CRLF", { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhiXX0\r\n\r\n" } },
    { "bad length", { "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n" } },
    { "header flood", { "HTTP/1.1 200 OK\r\n" .. string.rep("X-A: b\r\n", 4000) } },
    { "size line flood", { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" .. string.rep("0", 100) } },
    { "not a string", { {} } },
  }
  for _, c in ipairs(cases) do
    local got, done, err, raised = run(c[2])
    ok("bad input: " .. c[1], not raised and not done and err ~= nil, raised or err)
  end

  -- Random bytes after a valid head, and random bytes alone.
  local seed = 12345
  local function rnd(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % n
  end
  local raised_count = 0
  for _ = 1, 500 do
    local bytes = {}
    for i = 1, rnd(200) do bytes[i] = string.char(rnd(256)) end
    local junk = table.concat(bytes)
    local head = rnd(2) == 0 and "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" or ""
    local _, _, _, raised = run({ head .. junk })
    if raised then raised_count = raised_count + 1 end
  end
  ok("500 random inputs never raise", raised_count == 0, raised_count)

  -- A reply longer than MAX_REPLY_BYTES is cut with an error.
  local saved = stream.MAX_REPLY_BYTES
  stream.MAX_REPLY_BYTES = 10
  local got, done, err = run({ chunked({ "12345", "67890", "abc" }) })
  stream.MAX_REPLY_BYTES = saved
  ok("reply limit", not done and err == "the reply is too long" and table.concat(got) == "1234567890", err)
end

-- GET, headers and URL helpers ---------------------------------------------------------

do
  local req = stream.build_request("10.0.0.2", 8787, "/kobo/listen?have=a-1", nil, "GET")
  ok("get request bytes", req == "GET /kobo/listen?have=a-1 HTTP/1.1\r\nHost: 10.0.0.2:8787\r\n"
    .. "Accept: text/plain\r\nConnection: close\r\n\r\n", req)
  local post = stream.build_request("h", 80, "/kobo/event", "{}", "POST")
  ok("explicit POST is the default POST", post == stream.build_request("h", 80, "/kobo/event", "{}"))

  local d = stream.decoder()
  d:feed("HTTP/1.1 200 OK\r\nX-OpenUI-Page: k1-3\r\nContent-Length: 0\r\n\r\n")
  ok("headers kept in lower case", d.headers["x-openui-page"] == "k1-3" and d.headers["content-length"] == "0")

  ok("escape", stream.escape("a b/é-1_.~") == "a%20b%2F%C3%A9-1_.~", stream.escape("a b/é-1_.~"))
  ok("listen url", stream.listen_url("http://10.0.0.2:8787/", "k1-3") == "http://10.0.0.2:8787/kobo/listen?have=k1-3")
  ok("listen url, no page", stream.listen_url("http://h:1", nil) == "http://h:1/kobo/listen?have=")
  local d1, d2, d6, d9 = stream.retry_delay(1), stream.retry_delay(2), stream.retry_delay(6), stream.retry_delay(9)
  ok("retry delays grow, then stay", d1 == 1 and d2 == 2 and d6 == 30 and d9 == 30 and stream.retry_delay(0) == 1)
end

-- A clock and scheduler for the listener and the outbox ------------------------------------

local function fake_time()
  local T = { now = 0, tasks = {} }
  function T.schedule(sec, fn) T.tasks[#T.tasks + 1] = { at = T.now + sec, fn = fn } end
  function T.unschedule(fn)
    for i = #T.tasks, 1, -1 do
      if T.tasks[i].fn == fn then table.remove(T.tasks, i) end
    end
  end
  --- Runs every task due by `now + sec`, in time order.
  function T.advance(sec)
    local stop = T.now + sec
    while true do
      local best
      for i, t in ipairs(T.tasks) do
        if t.at <= stop and (not best or t.at < T.tasks[best].at) then best = i end
      end
      if not best then break end
      local t = table.remove(T.tasks, best)
      T.now = t.at
      t.fn()
    end
    T.now = stop
  end
  return T
end

-- A fake stream.get/post: records each request; the test answers it.
local function fake_requests()
  local R = { list = {} }
  function R.request(opts)
    local r = { opts = opts, cancelled = false }
    function r:cancel() self.cancelled = true end
    R.list[#R.list + 1] = r
    return r
  end
  function R.last() return R.list[#R.list] end
  return R
end

do
  local T, R = fake_time(), fake_requests()
  local log = {}
  local function note(s) log[#log + 1] = s end
  local l = stream.listen{
    base = "http://10.0.0.2:8787",
    request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_page = function(id) note("page " .. id) end,
    on_chunk = function(text, id) note("chunk " .. id .. " " .. text) end,
    on_page_done = function(id) note("done " .. id) end,
    on_page_cut = function(id, m) note("cut " .. id .. " " .. m) end,
    on_status = function(st, m, wait) note("status " .. st .. (wait and (" " .. wait) or "")) end,
  }
  ok("listen: no request inside listen()", #R.list == 0)
  T.advance(0)
  ok("listen: first request", #R.list == 1 and R.last().opts.url == "http://10.0.0.2:8787/kobo/listen?have=")
  ok("listen: long timeout", R.last().opts.first_chunk_timeout == stream.LISTEN_TIMEOUT)

  -- An empty answer: ask again at once, same `have`.
  R.last().opts.on_head(200, { ["x-openui-page"] = "none" })
  R.last().opts.on_done()
  T.advance(0)
  ok("listen: again after an empty answer", #R.list == 2 and R.last().opts.url:match("have=$") ~= nil)

  -- A page.
  local o = R.last().opts
  o.on_head(200, { ["x-openui-page"] = "b-1" })
  o.on_chunk("root = ")
  o.on_chunk("Card([])")
  o.on_done()
  T.advance(0)
  ok("listen: page callbacks", table.concat(log, "|"):find(
    "page b-1|chunk b-1 root = |chunk b-1 Card([])|done b-1", 1, true) ~= nil, table.concat(log, "|"))
  ok("listen: have = the page", #R.list == 3 and R.last().opts.url:match("have=b%-1$") ~= nil, R.last().opts.url)

  -- A drop mid-page: cut, then retries that wait longer each time.
  log = {}
  o = R.last().opts
  o.on_head(200, { ["x-openui-page"] = "b-2" })
  o.on_chunk("root")
  o.on_error("closed")
  ok("listen: cut", log[2] == "chunk b-2 root" and log[3] == "cut b-2 closed" and log[4] == "status retrying 1",
    table.concat(log, "|"))
  T.advance(0.5)
  ok("listen: waits before the retry", #R.list == 3)
  T.advance(0.6)
  ok("listen: retry keeps the old have", #R.list == 4 and R.last().opts.url:match("have=b%-1$") ~= nil)
  R.last().opts.on_error("refused")
  ok("listen: second wait is longer", log[#log] == "status retrying 2", log[#log])
  T.advance(2)
  ok("listen: second retry", #R.list == 5)
  R.last().opts.on_head(200, { ["x-openui-page"] = "none" })
  ok("listen: connected again", log[#log] == "status connected", log[#log])
  R.last().opts.on_done()
  T.advance(0)
  R.last().opts.on_error("refused")
  ok("listen: a success resets the wait", log[#log] == "status retrying 1", log[#log])

  -- kick: reconnect at once, and an old attempt's callbacks do nothing.
  T.advance(1)
  local old = R.last()
  old.opts.on_head(200, { ["x-openui-page"] = "b-3" })
  l:kick()
  ok("kick: cancels and cuts", old.cancelled and log[#log - 1] == "cut b-3 reconnecting", table.concat(log, "|"))
  old.opts.on_chunk("late")
  old.opts.on_done()
  T.advance(0)
  ok("kick: reconnects, stale callbacks ignored", R.last() ~= old and not table.concat(log, "|"):find("late", 1, true)
    and R.last().opts.url:match("have=b%-1$") ~= nil)
  local n = #R.list
  T.advance(0)
  ok("kick: exactly one new request", #R.list == n)

  -- A raising callback is reported, not raised.
  local l2 = stream.listen{ base = "http://h:1", request = R.request, schedule = T.schedule,
    unschedule = T.unschedule, on_page = function() error("boom") end }
  T.advance(0)
  local raised = not pcall(R.last().opts.on_head, 200, { ["x-openui-page"] = "x-1" })
  ok("listen: a raising callback does not raise", not raised)
  l2:stop()

  l:stop()
  local before = #R.list
  T.advance(60)
  ok("stop: no more requests", #R.list == before and R.last().cancelled)

  -- A saved document starts with the last page it drew whole.
  local l3 = stream.listen{ base = "http://h:1", have = "ab-7", request = R.request, schedule = T.schedule,
    unschedule = T.unschedule }
  T.advance(0)
  ok("listen: starts with the given have", R.last().opts.url == "http://h:1/kobo/listen?have=ab-7", R.last().opts.url)
  l3:stop()
  local l4 = stream.listen{ base = "http://h:1", have = 5, request = R.request, schedule = T.schedule,
    unschedule = T.unschedule }
  T.advance(0)
  ok("listen: a have that is not a string is ignored", R.last().opts.url:match("have=$") ~= nil)
  l4:stop()
end

-- An edit: X-OpenUI-Edit names the page it changes; its own id is the have.
do
  local T, R = fake_time(), fake_requests()
  local log = {}
  local l = stream.listen{
    base = "http://h:1", request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_page = function(id, kind, edit) log[#log + 1] = id .. " " .. tostring(kind) .. " " .. tostring(edit) end,
    on_chunk = function(text, id) log[#log + 1] = "chunk " .. id .. " " .. text end,
    on_page_done = function(id) log[#log + 1] = "done " .. id end,
  }
  T.advance(0)
  R.last().opts.on_head(200, { ["x-openui-page"] = "k-e1", ["x-openui-edit"] = "k-3", ["x-openui-kind"] = "agent" })
  R.last().opts.on_chunk('a = Text("x")')
  R.last().opts.on_done()
  T.advance(0)
  ok("listen: an edit names its page", table.concat(log, "|") == 'k-e1 agent k-3|chunk k-e1 a = Text("x")|done k-e1',
    table.concat(log, "|"))
  ok("listen: after an edit the have is the edit's id", R.last().opts.url:match("have=k%-e1$") ~= nil)
  log = {}
  R.last().opts.on_head(200, { ["x-openui-page"] = "k-e2", ["x-openui-edit"] = string.rep("x", stream.MAX_TOKEN + 1) })
  ok("listen: an edit header over the limit is ignored", log[1] == "k-e2 nil nil", log[1])
  l:stop()
end

-- The page's kind, and the bridge's new-document token.
do
  local T, R = fake_time(), fake_requests()
  local log = {}
  local function note(s) log[#log + 1] = s end
  local l = stream.listen{
    base = "http://h:1", reset = "k-n1",
    request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_reset = function(token) note("reset " .. token) end,
    on_page = function(id, kind) note("page " .. id .. " " .. tostring(kind)) end,
  }
  T.advance(0)
  R.last().opts.on_head(200, { ["x-openui-page"] = "a-1", ["x-openui-kind"] = "answer" })
  R.last().opts.on_done()
  T.advance(0)
  R.last().opts.on_head(200, { ["x-openui-page"] = "a-2", ["x-openui-kind"] = "agent" })
  R.last().opts.on_done()
  T.advance(0)
  R.last().opts.on_head(200, { ["x-openui-page"] = "a-3", ["x-openui-kind"] = "poem" })
  ok("listen: on_page gets the page's kind, nil for an unknown one",
    table.concat(log, "|") == "page a-1 answer|page a-2 agent|page a-3 nil", table.concat(log, "|"))
  R.last().opts.on_done()
  T.advance(0)
  ok("listen: the have is the last whole delivery", R.last().opts.url:match("have=a%-3$") ~= nil, R.last().opts.url)

  log = {}
  R.last().opts.on_head(200, { ["x-openui-page"] = "none", ["x-openui-reset"] = "k-n1" })
  ok("listen: the token already acted on is not a reset", #log == 0)
  R.last().opts.on_done()
  T.advance(0)
  R.last().opts.on_head(200, { ["x-openui-page"] = "b-1", ["x-openui-reset"] = "k-n2", ["x-openui-kind"] = "agent" })
  ok("listen: a new token resets before the page of the same answer",
    table.concat(log, "|") == "reset k-n2|page b-1 agent", table.concat(log, "|"))
  R.last().opts.on_done()
  T.advance(0)
  R.last().opts.on_head(200, { ["x-openui-page"] = "none", ["x-openui-reset"] = "k-n2" })
  ok("listen: once per token", #log == 2)
  R.last().opts.on_head(200, { ["x-openui-page"] = "none", ["x-openui-reset"] = string.rep("x", stream.MAX_TOKEN + 1) })
  ok("listen: a token over the limit is ignored", #log == 2)
  ok("listen: the token is remembered", l.reset == "k-n2")
  l:stop()
end

do
  local T, R = fake_time(), fake_requests()
  local box = stream.outbox{ request = R.request, schedule = T.schedule, unschedule = T.unschedule, max = 3 }
  box:push("http://h:1/kobo/event", "e1")
  box:push("http://h:1/kobo/action", "a1", 3)
  ok("outbox: one at a time", #R.list == 1 and R.last().opts.body == "e1")
  R.last().opts.on_done()
  ok("outbox: next after done", #R.list == 2 and R.last().opts.body == "a1")
  R.last().opts.on_error("refused")
  ok("outbox: waits before a retry", #R.list == 2)
  box:push("http://h:1/kobo/event", "e2")
  ok("outbox: order kept while waiting", #R.list == 2)
  T.advance(stream.OUTBOX_RETRY)
  ok("outbox: retry of the action first", #R.list == 3 and R.last().opts.body == "a1")
  -- Fill up while busy: the oldest one-try item goes, the action stays.
  box:push("u", "e3")
  box:push("u", "e4")
  box:push("u", "e5")
  ok("outbox: full queue drops the oldest event", box.dropped == 1 and box.queue[1].body == "e3"
    and #box.queue == 3, box.queue[1] and box.queue[1].body)
  R.last().opts.on_done()
  ok("outbox: continues in order", R.last().opts.body == "e3")
  R.last().opts.on_error("x")
  ok("outbox: a one-try item is not retried", R.last().opts.body == "e4")
  box:stop()
  R.last().opts.on_done()
  ok("outbox: stop", R.last().opts.body == "e4" and #box.queue == 0)
end

-- Ask: a page to Claude ----------------------------------------------------------------------

ok("ask_reply: a page id", stream.ask_reply("page mk3x-5\n") == "mk3x-5")
ok("ask_reply: no trailing newline", stream.ask_reply("page ab-1") == "ab-1")
ok("ask_reply: anything else", stream.ask_reply("ok\n") == nil and stream.ask_reply("page \n") == nil
  and stream.ask_reply("page a b") == nil and stream.ask_reply(nil) == nil)
ok("ask_reply: an id too long", stream.ask_reply("page " .. string.rep("x", 65)) == nil)
do
  local id, how = stream.ask_reply("edit ab-3\n")
  ok("ask_reply: an edit of a page", id == "ab-3" and how == "edit")
  id, how = stream.ask_reply("agent\n")
  ok("ask_reply: the agent took it", id == nil and how == "agent")
  id, how = stream.ask_reply("page ab-4")
  ok("ask_reply: a page says how", id == "ab-4" and how == "page")
  id, how = stream.ask_reply("queued\n")
  ok("ask_reply: queued for a Claude session", id == nil and how == "queued")
  ok("ask_reply: other words are nothing", select(2, stream.ask_reply("poem ab-4")) == nil
    and select(2, stream.ask_reply("agent x")) == nil)
end

do
  local T, R = fake_time(), fake_requests()
  local log = {}
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_started = function(id, how) log[#log + 1] = tostring(id) .. " " .. how end,
    on_error = function(m) log[#log + 1] = "error " .. m end }
  R.last().opts.on_chunk("edit u-1\n")
  R.last().opts.on_done()
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_started = function(id, how) log[#log + 1] = tostring(id) .. " " .. how end,
    on_error = function(m) log[#log + 1] = "error " .. m end }
  R.last().opts.on_chunk("agent\n")
  R.last().opts.on_done()
  ok("ask: on_started says edit or agent", table.concat(log, "|") == "u-1 edit|nil agent", table.concat(log, "|"))
end

do -- an error reply gives its HTTP status too (409: Claude is already answering, koreader.remote waits)
  local T, R = fake_time(), fake_requests()
  local got = {}
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_started = function() got.started = true end,
    on_error = function(m, status) got.m, got.status = m, status end }
  R.last().opts.on_head(409, {})
  R.last().opts.on_error("HTTP 409: Claude is already answering a page.")
  ok("ask: an error reply's status goes with its message", got.status == 409 and got.m:find("409", 1, true) ~= nil
    and not got.started, tostring(got.status))
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule, unschedule = T.unschedule,
    on_error = function(m, status) got.m2, got.status2 = m, status end }
  R.last().opts.on_error("the connection closed before the reply was complete")
  ok("ask: no reply, no status", got.m2 ~= nil and got.status2 == nil, tostring(got.status2))
end

do
  local T, R = fake_time(), fake_requests()
  local log = {}
  local a = stream.ask{ base = "http://h:1/", body = '{"page":"p1"}', request = R.request, schedule = T.schedule,
    unschedule = T.unschedule,
    on_started = function(id) log[#log + 1] = "started " .. id end,
    on_error = function(m) log[#log + 1] = "error " .. m end }
  local r = R.last()
  ok("ask: posts to /kobo/ask", r.opts.url == "http://h:1/kobo/ask" and r.opts.body == '{"page":"p1"}', r.opts.url)
  ok("ask: waits long for Claude", r.opts.first_chunk_timeout == stream.ASK_TIMEOUT)
  r.opts.on_chunk("page ")
  r.opts.on_chunk("mk-7\n")
  r.opts.on_done()
  ok("ask: started with the page id", #log == 1 and log[1] == "started mk-7", log[1])
  r.opts.on_error("late")
  ok("ask: one callback only", #log == 1)
  a:cancel()
  ok("ask: cancel after the end cancels the request", r.cancelled)
end

do
  local T, R = fake_time(), fake_requests()
  local log = {}
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule,
    unschedule = T.unschedule,
    on_started = function(id) log[#log + 1] = "started " .. id end,
    on_error = function(m) log[#log + 1] = "error " .. m end }
  R.last().opts.on_error("HTTP 409: Claude is already answering a page.")
  ok("ask: an error", #log == 1 and log[1] == "error HTTP 409: Claude is already answering a page.", log[1])

  local log2 = {}
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule,
    unschedule = T.unschedule,
    on_started = function(id) log2[#log2 + 1] = "started " .. id end,
    on_error = function(m) log2[#log2 + 1] = "error " .. m end }
  R.last().opts.on_chunk("ok\n")
  R.last().opts.on_done()
  ok("ask: a reply that is not a page id is an error", #log2 == 1 and log2[1]:match("^error ") ~= nil, log2[1])

  local log3 = {}
  local a3 = stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule,
    unschedule = T.unschedule,
    on_started = function(id) log3[#log3 + 1] = id end,
    on_error = function(m) log3[#log3 + 1] = m end }
  a3:cancel()
  R.last().opts.on_chunk("page x-1\n")
  R.last().opts.on_done()
  ok("ask: nothing after cancel", #log3 == 0 and R.last().cancelled)

  local log4 = {}
  stream.ask{ base = "http://h:1", body = "{}", request = R.request, schedule = T.schedule,
    unschedule = T.unschedule,
    on_started = function() error("boom") end,
    on_error = function(m) log4[#log4 + 1] = m end }
  R.last().opts.on_chunk("page x-2\n")
  R.last().opts.on_done()
  ok("ask: a callback that raises is contained", #log4 == 0)
end

S.done()
