--[[
Streams a reply from the bridge (bridge/) into KOReader without
blocking its UI loop.

    local stream = require("koreader.stream")
    local req = stream.post{
      url = "http://192.168.1.171:8787/turn",
      turns = { { role = "user", text = "Hello", images = { png_base64 } } },
      on_chunk = function(text) end,     -- each piece of the reply, in order
      on_done = function() end,          -- the reply is complete
      on_error = function(message) end,  -- it failed; no more callbacks follow
    }
    req:cancel()                         -- stop; no more callbacks follow

`body = json_text` may replace `turns`. Exactly one of on_done and on_error
is called, unless cancel() comes first. `on_head = function(status, headers)`
sees the reply's status and headers (names in lower case) before the first
piece. `connect_timeout`, `first_chunk_timeout` and `idle_timeout` override
the defaults below for one request. stream.get{ url =, ... } is the same
for a GET without a body.

The tablet MCP server (bridge/src/kobo.ts) adds two helpers:

    local l = stream.listen{
      base = "http://192.168.1.171:8787",
      have = "ab-3",                          -- optional: the last page drawn
                                              -- whole before (a saved document)
      reset = "k1-n1",                        -- optional: the last new-document
                                              -- token acted on (a saved document)
      on_reset = function(token) end,         -- the bridge started a new document
                                              -- (new_document from an agent); before
                                              -- any page of the same answer
      can = "marks,move,view,place",          -- optional: what the app takes beyond
                                              -- pages and edits (the canvas, phase P6)
      on_page = function(id, kind, edit, headers) end, -- a new page starts; kind
                                              -- "answer" (Claude's answer to the user)
                                              -- or "agent" (an agent's show/ask), or nil;
                                              -- with `edit` (a page id) it is not a
                                              -- page but an edit-mode patch for page
                                              -- `edit` (X-OpenUI-Edit), to merge
                                              -- once whole (on_page_done); `headers`:
                                              -- all of the head (names in lower case),
                                              -- for X-OpenUI-Op, -Card, -Place, -Layout
      on_chunk = function(text, id) end,      -- a piece of it
      on_page_done = function(id) end,        -- the whole page came
      on_page_cut = function(id, message) end, -- it broke off; it comes again
      on_status = function(state, message, wait) end, -- "connecting",
                                              -- "connected", "retrying"
    }
    l:kick()   -- reconnect now (after a resume or when Wi-Fi is back)
    l:stop()

listen() long-polls GET /kobo/listen?have=<last whole page> and asks again
at once after each answer. Each answer's head may carry X-OpenUI-Reset: a
token that changes when an agent starts a new document; on_reset runs once
per new token. A page's head carries X-OpenUI-Kind (on_page's `kind`).
After a failure it waits RETRY_DELAYS seconds (longer each time) and tries
again, forever, until stop().

    local box = stream.outbox{}
    box:push(url, json_text, tries)   -- POST in order, one at a time

outbox() sends fire-and-forget POSTs one after the other; a full queue
drops its oldest one-try item.

    local a = stream.ask{
      base = "http://192.168.1.171:8787",
      body = json_text,                     -- a page report with "png"
      on_started = function(id, how) end,   -- how "page": Claude writes page
                                            -- `id`; "edit": Claude writes an edit
                                            -- of page `id`; both come through
                                            -- listen(). "agent": the agent in the
                                            -- user's session got it (id nil);
                                            -- "queued": no Claude session is
                                            -- connected, the bridge keeps it (id nil)
      on_error = function(message, status) end, -- it failed; nothing follows.
                                            -- status: the reply's HTTP status
                                            -- (409: Claude is already answering),
                                            -- or nil when no reply came
    }
    a:cancel()

ask() posts the page to POST /kobo/ask (the tablet asks by itself once the
user underlined their writing, or wrote and the pen left, or a press on an
answer page). The bridge
answers "page <id>" or "edit <id>" once Claude starts writing, "agent"
when an agent (a listening call, or the user's Claude Code session over
its channel) took it, which may take a while (ASK_TIMEOUT), or "queued"
when no Claude session is connected (the bridge gives it to the next one). Exactly one of on_started and on_error is called, unless
cancel() comes first.

listen(), outbox() and ask() take `request` (stream.get or stream.post by
default) and `schedule`/`unschedule`, so the tests drive them without a
network.

The socket is non-blocking and is polled from UIManager:scheduleIn every
POLL_INTERVAL seconds; `schedule = function(seconds, fn)` replaces the
scheduler (for tests). The URL must use plain http and should name the host
by IP address, because a name lookup blocks.

The reply uses HTTP/1.1 chunked transfer encoding. on_chunk receives whole
HTTP chunks only, so a chunk the bridge wrote as whole UTF-8 text arrives
whole. The decoder and the request builder are pure functions, tested by
tests/bridge_stream.lua without KOReader or a network. The reply is
untrusted: malformed input ends in on_error, never in a Lua error.
]]

local json = require("openui.json")

local M = {}

local find, format, lower, sub = string.find, string.format, string.lower, string.sub
local concat, tonumber, tostring, type, pcall = table.concat, tonumber, tostring, type, pcall

-- Timeouts in seconds, and limits on what the bridge may send.
M.POLL_INTERVAL = 0.05
M.CONNECT_TIMEOUT = 5          -- connect and send the request
M.FIRST_CHUNK_TIMEOUT = 180    -- the model may think for a while before it writes
M.IDLE_TIMEOUT = 60            -- silence between two pieces of the reply
M.RECEIVE_BYTES = 8192         -- bytes asked of the socket per read
M.MAX_READS_PER_POLL = 16
M.MAX_HEADER_BYTES = 16384
M.MAX_CHUNK_BYTES = 1048576
M.MAX_REPLY_BYTES = 4194304
M.MAX_ERROR_BYTES = 2000       -- the body of a non-200 reply kept for the message

-- The listener and the outbox (the tablet MCP server).
M.LISTEN_TIMEOUT = 60          -- the bridge holds an idle listen 25 s, then answers
M.LISTEN_IDLE_TIMEOUT = 30     -- silence inside a page
M.RETRY_DELAYS = { 1, 2, 4, 8, 15, 30 } -- seconds before the 1st, 2nd... retry; the last repeats
M.SEND_TIMEOUT = 10            -- an outbox POST, from sent to answered
M.OUTBOX_MAX = 32              -- queued POSTs
M.OUTBOX_RETRY = 2             -- seconds before a failed POST is tried again
M.ASK_TIMEOUT = 200            -- an ask, until Claude writes (the bridge gives up after 170 s)
M.MAX_ASK_REPLY = 200          -- bytes of the reply to an ask kept
M.MAX_TOKEN = 64               -- bytes of a new-document token

-- ---------------------------------------------------------------------------
-- Request
-- ---------------------------------------------------------------------------

--- Splits "http://host[:port][/path]". Returns host, port, path, or nil and a message.
function M.parse_url(url)
  if type(url) ~= "string" then return nil, "the URL is not a string" end
  local rest = url:match("^[Hh][Tt][Tt][Pp]://(.*)$")
  if not rest then return nil, "the URL must start with http://" end
  local authority, path = rest:match("^([^/]*)(.*)$")
  if path == "" then path = "/" end
  local host, port = authority:match("^([^:]+):(%d+)$")
  if not host then host, port = authority, "80" end
  port = tonumber(port)
  if host == "" or host:find("[%s@:]") or not port or port < 1 or port > 65535 then
    return nil, "bad host or port in the URL"
  end
  return host, port, path
end

--- The JSON body for a conversation: {"turns":[{role, text?, images?}, ...]}.
function M.encode_turns(turns)
  local list = {}
  for i = 1, #turns do
    local t = turns[i]
    local out = { role = t.role }
    if t.text ~= nil then out.text = t.text end
    if t.images ~= nil and #t.images > 0 then out.images = t.images end
    list[i] = out
  end
  return '{"turns":' .. (#list == 0 and "[]" or json.encode(list)) .. "}"
end

--- The bytes of an HTTP/1.1 request: a POST with a JSON body, or with
--- method "GET" a GET without one.
function M.build_request(host, port, path, body, method)
  method = method or "POST"
  local lines = {
    method .. " " .. path .. " HTTP/1.1",
    "Host: " .. host .. (port == 80 and "" or ":" .. port),
  }
  if method ~= "GET" then
    lines[#lines + 1] = "Content-Type: application/json"
    lines[#lines + 1] = "Content-Length: " .. #body
  end
  lines[#lines + 1] = "Accept: text/plain"
  lines[#lines + 1] = "Connection: close"
  lines[#lines + 1] = ""
  lines[#lines + 1] = method ~= "GET" and body or ""
  return concat(lines, "\r\n")
end

--- Percent-encodes `s` for a URL query value.
function M.escape(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return format("%%%02X", c:byte()) end))
end

--- The listen URL for a bridge at `base` ("http://host:port"), given the
--- last page drawn whole ("" for none) and, optionally, what the app takes
--- beyond pages and edits (`can`, "marks,move,view,place").
function M.listen_url(base, have, can)
  local url = (base:gsub("/+$", "")) .. "/kobo/listen?have=" .. M.escape(have or "")
  if type(can) == "string" and can ~= "" then url = url .. "&can=" .. M.escape(can):gsub("%%2C", ",") end
  return url
end

--- Seconds to wait before retry number `failures` (1, 2, ...).
function M.retry_delay(failures)
  local d = M.RETRY_DELAYS
  if failures < 1 then failures = 1 end
  return d[failures < #d and failures or #d]
end

-- ---------------------------------------------------------------------------
-- Response decoder
-- ---------------------------------------------------------------------------

local Decoder = {}
Decoder.__index = Decoder

--- A decoder for one HTTP response. Feed it bytes with d:feed(data) and call
--- d:finish() when the connection closes. Both return `pieces, done, err`:
--- the new body pieces (a list, maybe empty), true once the reply is complete,
--- and a message once it failed. After done or err, feeding does nothing.
function M.decoder()
  return setmetatable({
    state = "head",  -- head, size, data, data_end, trailer, length, close, done, failed
    buf = "",
    status = nil,
    remaining = 0,   -- bytes left in the current chunk or Content-Length body
    total = 0,       -- body bytes delivered
    error_body = nil, -- collects the body of a non-200 reply
    headers = {},    -- the reply's headers, names in lower case
  }, Decoder)
end

local NONE = {}

--- Stops the decoder. `pieces` are the good pieces decoded before the fault.
function Decoder:fail(message, pieces)
  self.state, self.buf, self.err = "failed", "", message
  return pieces or NONE, false, message
end

function Decoder:http_error()
  local body = self.error_body and concat(self.error_body) or ""
  body = body:gsub("^%s+", ""):gsub("%s+$", "")
  if #body > M.MAX_ERROR_BYTES then body = sub(body, 1, M.MAX_ERROR_BYTES) .. "..." end
  return self:fail(format("HTTP %d%s", self.status, body ~= "" and (": " .. body) or ""))
end

--- Ends the body: done for a 200 reply, an error with its body otherwise.
function Decoder:complete(pieces)
  if self.status ~= 200 then return self:http_error() end
  self.state, self.buf = "done", ""
  return pieces, true, nil
end

--- Hands one piece of the body on: to the caller for a 200, else to the error text.
function Decoder:emit(pieces, piece)
  if piece == "" then return true end
  self.total = self.total + #piece
  if self.status == 200 then
    if self.total > M.MAX_REPLY_BYTES then return false end
    pieces[#pieces + 1] = piece
  elseif self.total <= M.MAX_ERROR_BYTES + 1 then
    local e = self.error_body
    e[#e + 1] = piece
  end
  return true
end

function Decoder:parse_head(head)
  local status_line, rest = head:match("^([^\r\n]*)\r\n(.*)$")
  status_line = status_line or head
  local status = status_line:match("^HTTP/1%.[01] (%d%d%d)")
  if not status then return "not an HTTP/1.x reply" end
  self.status = tonumber(status)
  local chunked, length = false, nil
  for line in ((rest or "") .. "\r\n"):gmatch("([^\r\n]*)\r\n") do
    local name, value = line:match("^([^:]+):%s*(.-)%s*$")
    if name then
      name = lower(name)
      self.headers[name] = value
      if name == "transfer-encoding" then
        chunked = lower(value):find("chunked", 1, true) ~= nil
      elseif name == "content-length" then
        if not value:match("^%d+$") or #value > 12 then return "bad Content-Length" end
        length = tonumber(value)
      end
    end
  end
  if self.status ~= 200 then self.error_body = {} end
  if self.status == 204 or self.status == 304 or (self.status >= 100 and self.status < 200) then
    return "unexpected HTTP status " .. self.status
  end
  if chunked then
    self.state = "size"
  elseif length then
    self.state, self.remaining = "length", length
  else
    self.state = "close"
  end
  return nil
end

function Decoder:feed(data)
  local st = self.state
  if st == "done" or st == "failed" then return NONE, st == "done", self.err end
  if type(data) ~= "string" then return self:fail("bad input to the decoder") end
  local buf = self.buf .. data
  local pieces = {}
  while true do
    st = self.state
    if st == "head" then
      local e = find(buf, "\r\n\r\n", 1, true)
      if not e then
        if #buf > M.MAX_HEADER_BYTES then return self:fail("the reply headers are too long", pieces) end
        break
      end
      if e > M.MAX_HEADER_BYTES then return self:fail("the reply headers are too long", pieces) end
      local err = self:parse_head(sub(buf, 1, e - 1))
      if err then return self:fail(err, pieces) end
      buf = sub(buf, e + 4)
      if self.state == "length" and self.remaining == 0 then
        self.buf = ""
        return self:complete(pieces)
      end
    elseif st == "size" then
      local e = find(buf, "\r\n", 1, true)
      if not e then
        if #buf > 64 then return self:fail("bad chunk size line", pieces) end
        break
      end
      local hex = buf:match("^(%x+)[ \t]*[;\r]", 1)
      if not hex or #hex > 8 then return self:fail("bad chunk size", pieces) end
      local size = tonumber(hex, 16)
      if size > M.MAX_CHUNK_BYTES then return self:fail("a chunk is too large", pieces) end
      buf = sub(buf, e + 2)
      if size == 0 then
        self.state = "trailer"
      else
        self.state, self.remaining = "data", size
      end
    elseif st == "data" then
      -- Whole chunks only: a chunk the server wrote as whole text stays whole.
      if #buf < self.remaining then break end
      if not self:emit(pieces, sub(buf, 1, self.remaining)) then return self:fail("the reply is too long", pieces) end
      buf = sub(buf, self.remaining + 1)
      self.state = "data_end"
    elseif st == "data_end" then
      if #buf < 2 then break end
      if sub(buf, 1, 2) ~= "\r\n" then return self:fail("a chunk does not end with CRLF", pieces) end
      buf = sub(buf, 3)
      self.state = "size"
    elseif st == "trailer" then
      local e = find(buf, "\r\n", 1, true)
      if not e then
        if #buf > M.MAX_HEADER_BYTES then return self:fail("the reply trailer is too long", pieces) end
        break
      end
      buf = sub(buf, e + 2)
      if e == 1 then
        self.buf = ""
        return self:complete(pieces)
      end
    elseif st == "length" then
      if buf == "" then break end
      local piece = sub(buf, 1, self.remaining)
      buf = sub(buf, #piece + 1)
      self.remaining = self.remaining - #piece
      if not self:emit(pieces, piece) then return self:fail("the reply is too long", pieces) end
      if self.remaining == 0 then
        self.buf = ""
        return self:complete(pieces)
      end
    elseif st == "close" then
      if buf ~= "" and not self:emit(pieces, buf) then return self:fail("the reply is too long", pieces) end
      buf = ""
      break
    else
      return self:fail("decoder in a bad state", pieces)
    end
  end
  self.buf = buf
  return pieces, false, nil
end

function Decoder:finish()
  local st = self.state
  if st == "done" or st == "failed" then return NONE, st == "done", self.err end
  if st == "close" then return self:complete(NONE) end
  if st == "head" and self.buf == "" then return self:fail("the bridge closed the connection without a reply") end
  if self.status and self.status ~= 200 then return self:http_error() end
  return self:fail("the connection closed before the reply was complete")
end

-- ---------------------------------------------------------------------------
-- The request on KOReader (host only below this line)
-- ---------------------------------------------------------------------------

local Request = {}
Request.__index = Request

local function default_schedule()
  local UIManager = require("ui/uimanager")
  return function(seconds, fn) UIManager:scheduleIn(seconds, fn) end,
    function(fn) UIManager:unschedule(fn) end
end

--- Starts a POST (see the top of the file). Returns the request object.
function M.post(opts)
  return M.request(opts, "POST")
end

--- Starts a GET without a body. Returns the request object.
function M.get(opts)
  return M.request(opts, "GET")
end

function M.request(opts, method)
  local socket = require("socket")
  local self = setmetatable({
    opts = opts,
    socket = socket,
    decoder = M.decoder(),
    state = "connecting", -- connecting, sending, receiving, closed
    sent = 0,
    got_chunk = false,
    head_seen = false,
    connect_timeout = opts.connect_timeout or M.CONNECT_TIMEOUT,
    first_chunk_timeout = opts.first_chunk_timeout or M.FIRST_CHUNK_TIMEOUT,
    idle_timeout = opts.idle_timeout or M.IDLE_TIMEOUT,
  }, Request)
  if opts.schedule then
    self.schedule, self.unschedule = opts.schedule, opts.unschedule
  else
    self.schedule, self.unschedule = default_schedule()
  end
  self.poll_fn = function() self:poll() end

  local host, port, path = M.parse_url(opts.url)
  if not host then
    self:defer_error(port)
    return self
  end
  self.where = host .. ":" .. port
  local body = opts.body
  if method == "GET" then
    body = ""
  elseif body == nil then
    local ok, encoded = pcall(M.encode_turns, opts.turns or {})
    if not ok then
      self:defer_error("could not encode the turns: " .. tostring(encoded))
      return self
    end
    body = encoded
  end
  self.request = M.build_request(host, port, path, body, method)

  local sock, err = socket.tcp()
  if not sock then
    self:defer_error("no socket: " .. tostring(err))
    return self
  end
  self.sock = sock
  sock:settimeout(0)
  local ok
  ok, err = sock:connect(host, port)
  if not ok and err ~= "timeout" and err ~= "Operation already in progress" then
    self:defer_error("could not connect to " .. self.where .. ": " .. tostring(err))
    return self
  end
  self.deadline = socket.gettime() + self.connect_timeout
  self.schedule(0, self.poll_fn)
  return self
end

--- Reports an error from the next poll, so on_error never runs inside post().
function Request:defer_error(message)
  self.schedule(0, function() self:fail(message) end)
end

function Request:close()
  if self.state == "closed" then return false end
  self.state = "closed"
  if self.sock then self.sock:close() end
  if self.unschedule then self.unschedule(self.poll_fn) end
  return true
end

--- Stops the request. No callback runs after cancel().
function Request:cancel()
  self:close()
end

--- Calls a user callback; a callback that raises ends the request.
function Request:call(name, arg, arg2)
  local fn = self.opts[name]
  if not fn then return true end
  local ok, err = pcall(fn, arg, arg2)
  if not ok then
    self:close()
    if name ~= "on_error" and self.opts.on_error then pcall(self.opts.on_error, name .. " failed: " .. tostring(err)) end
    return false
  end
  return true
end

function Request:fail(message)
  if self:close() then self:call("on_error", message) end
end

function Request:done()
  if self:close() then self:call("on_done") end
end

--- Hands decoded pieces to on_chunk, then ends the request if the decoder is done.
function Request:deliver(pieces, done, err)
  local d = self.decoder
  if not self.head_seen and d.status and d.state ~= "head" then
    self.head_seen = true
    if not self:call("on_head", d.status, d.headers) then return end
  end
  for i = 1, #pieces do
    if self.state == "closed" or not self:call("on_chunk", pieces[i]) then return end
    self.got_chunk = true
  end
  if err then
    self:fail(err)
  elseif done then
    self:done()
  end
end

function Request:poll()
  if self.state == "closed" then return end
  local socket, sock = self.socket, self.sock
  local now = socket.gettime()

  if self.state == "connecting" then
    local _, writable = socket.select(nil, { sock }, 0)
    if writable and #writable > 0 then
      -- Writable also means the connect failed; only a connected socket has a peer.
      if not sock:getpeername() then
        return self:fail("could not connect to " .. self.where .. " (refused or unreachable)")
      end
      self.state = "sending"
    elseif now > self.deadline then
      return self:fail("could not connect to " .. self.where .. " (timeout)")
    end
  end

  if self.state == "sending" then
    local last, err, partial = sock:send(self.request, self.sent + 1)
    self.sent = last or partial or self.sent
    if self.sent >= #self.request then
      self.state = "receiving"
      self.deadline = now + self.first_chunk_timeout
    elseif err and err ~= "timeout" then
      return self:fail("could not send to " .. self.where .. ": " .. tostring(err))
    elseif now > self.deadline then
      return self:fail("could not send to " .. self.where .. " (timeout)")
    end
  end

  if self.state == "receiving" then
    for _ = 1, M.MAX_READS_PER_POLL do
      local data, err, partial = sock:receive(M.RECEIVE_BYTES)
      data = data or partial
      if data and data ~= "" then
        self.deadline = now + self.idle_timeout
        self:deliver(self.decoder:feed(data))
        if self.state == "closed" then return end
      end
      if err == "closed" then
        return self:deliver(self.decoder:finish())
      elseif err == "timeout" then
        break
      elseif err then
        return self:fail("reading from " .. self.where .. " failed: " .. tostring(err))
      end
    end
    if now > self.deadline then
      return self:fail(self.got_chunk and "the bridge went silent (timeout)" or "no reply from the bridge (timeout)")
    end
  end

  self.schedule(M.POLL_INTERVAL, self.poll_fn)
end

-- ---------------------------------------------------------------------------
-- Listener: the tablet's long poll for pages (bridge/src/kobo.ts)
-- ---------------------------------------------------------------------------

local Listener = {}
Listener.__index = Listener

local function schedulers(opts)
  if opts.schedule then return opts.schedule, opts.unschedule or function() end end
  return default_schedule()
end

--- Starts listening (see the top of the file). Returns the listener.
function M.listen(opts)
  local have = type(opts.have) == "string" and opts.have or ""
  local reset = type(opts.reset) == "string" and opts.reset or ""
  local self = setmetatable({ opts = opts, have = have, reset = reset, failures = 0, state = nil }, Listener)
  self.schedule, self.unschedule = schedulers(opts)
  self.connect_fn = function() self:connect() end
  self:status("connecting")
  self.schedule(0, self.connect_fn)
  return self
end

--- Calls a user callback; an error in it is reported and otherwise ignored.
function Listener:call(name, a, b, c, d)
  local fn = self.opts[name]
  if fn then
    local ok, err = pcall(fn, a, b, c, d)
    if not ok and name ~= "on_status" then self:status(self.state, name .. " failed: " .. tostring(err)) end
  end
end

function Listener:status(state, message, wait)
  if self.state == state and self.message == message then return end
  self.state, self.message = state, message
  self:call("on_status", state, message, wait)
end

function Listener:connect()
  if self.stopped or self.req then return end
  local page -- the id of the page this answer carries, once its head came
  -- `req` names this attempt; callbacks of an attempt dropped by kick() or
  -- stop() do nothing.
  local req = {}
  self.req = req
  local request = self.opts.request or M.get
  local handle = request{
    url = M.listen_url(self.opts.base, self.have, self.opts.can),
    first_chunk_timeout = M.LISTEN_TIMEOUT,
    idle_timeout = M.LISTEN_IDLE_TIMEOUT,
    schedule = self.opts.schedule,
    unschedule = self.opts.unschedule,
    on_head = function(status, headers)
      if req ~= self.req or status ~= 200 then return end
      self.failures = 0
      self:status("connected")
      local token = headers and headers["x-openui-reset"]
      if type(token) == "string" and token ~= "" and #token <= M.MAX_TOKEN and token ~= self.reset then
        self.reset = token
        self:call("on_reset", token)
        if req ~= self.req then return end -- on_reset stopped or kicked the listener
      end
      local id = headers and headers["x-openui-page"]
      if id and id ~= "" and id ~= "none" then
        page = id
        self.page = id
        local kind = headers["x-openui-kind"]
        local edit = headers["x-openui-edit"]
        if type(edit) ~= "string" or edit == "" or #edit > M.MAX_TOKEN then edit = nil end
        self:call("on_page", id, (kind == "answer" or kind == "agent") and kind or nil, edit, headers)
      end
    end,
    on_chunk = function(text)
      if req == self.req and page then self:call("on_chunk", text, page) end
    end,
    on_done = function()
      if req ~= self.req then return end
      self.req, self.handle, self.page = nil, nil, nil
      if page then
        self.have = page
        self:call("on_page_done", page)
      end
      self.schedule(0, self.connect_fn)
    end,
    on_error = function(message)
      if req ~= self.req then return end
      self.req, self.handle, self.page = nil, nil, nil
      if page then self:call("on_page_cut", page, message) end
      self:retry(message)
    end,
  }
  if self.req == req then self.handle = handle end
end

function Listener:retry(message)
  if self.stopped then return end
  self.failures = self.failures + 1
  local wait = M.retry_delay(self.failures)
  self:status("retrying", message, wait)
  self.schedule(wait, self.connect_fn)
end

--- Reconnects now: drops the open request (a page it was carrying comes
--- again) and any pending retry wait.
function Listener:kick()
  if self.stopped then return end
  self.unschedule(self.connect_fn)
  local handle, page = self.req and self.handle, self.page
  self.req, self.handle, self.page = nil, nil, nil
  if handle then handle:cancel() end
  if page then self:call("on_page_cut", page, "reconnecting") end
  self.failures = 0
  self:status("connecting")
  self.schedule(0, self.connect_fn)
end

function Listener:stop()
  self.stopped = true
  self.unschedule(self.connect_fn)
  local handle = self.req and self.handle
  self.req, self.handle = nil, nil
  if handle then handle:cancel() end
end

-- ---------------------------------------------------------------------------
-- Outbox: fire-and-forget POSTs, in order, one at a time
-- ---------------------------------------------------------------------------

local Outbox = {}
Outbox.__index = Outbox

function M.outbox(opts)
  opts = opts or {}
  local self = setmetatable({ opts = opts, queue = {}, busy = false, waiting = false, dropped = 0,
    max = opts.max or M.OUTBOX_MAX }, Outbox)
  self.schedule, self.unschedule = schedulers(opts)
  self.resume_fn = function()
    self.waiting = false
    self:pump()
  end
  return self
end

--- Queues a POST of `body` (JSON text) to `url`, tried up to `tries` times
--- (default 1). When the queue is full, its oldest one-try item is dropped
--- (or else its oldest item).
function Outbox:push(url, body, tries)
  local q = self.queue
  if #q >= self.max then
    local drop = 1
    for i = 1, #q do
      if q[i].tries <= 1 then drop = i; break end
    end
    table.remove(q, drop)
    self.dropped = self.dropped + 1
  end
  q[#q + 1] = { url = url, body = body, tries = tries or 1 }
  self:pump()
end

function Outbox:pump()
  if self.busy or self.waiting or self.stopped or #self.queue == 0 then return end
  local item = table.remove(self.queue, 1)
  self.busy = true
  local request = self.opts.request or M.post
  request{
    url = item.url,
    body = item.body,
    first_chunk_timeout = M.SEND_TIMEOUT,
    idle_timeout = M.SEND_TIMEOUT,
    schedule = self.opts.schedule,
    unschedule = self.opts.unschedule,
    on_done = function()
      self.busy = false
      self:pump()
    end,
    on_error = function(message)
      self.busy = false
      item.tries = item.tries - 1
      if self.opts.on_error then pcall(self.opts.on_error, message, item.tries > 0) end
      if item.tries > 0 then
        table.insert(self.queue, 1, item)
        self.waiting = true
        self.schedule(M.OUTBOX_RETRY, self.resume_fn)
      else
        self:pump()
      end
    end,
  }
end

function Outbox:stop()
  self.stopped = true
  self.unschedule(self.resume_fn)
  self.queue = {}
end

-- ---------------------------------------------------------------------------
-- Ask: a page to Claude (POST /kobo/ask)
-- ---------------------------------------------------------------------------

--- The bridge's reply to an ask: "page <id>" gives id, "page"; "edit <id>"
--- gives id, "edit" (Claude edits page `id`); "agent" gives nil, "agent";
--- "queued" gives nil, "queued". Anything else gives nil.
function M.ask_reply(text)
  if type(text) ~= "string" then return nil end
  if text:match("^agent%s*$") then return nil, "agent" end
  if text:match("^queued%s*$") then return nil, "queued" end
  local how, id = text:match("^(%l+) (%S+)%s*$")
  if (how == "page" or how == "edit") and #id <= 64 then return id, how end
  return nil
end

local Ask = {}
Ask.__index = Ask

--- Starts an ask (see the top of the file). Returns the ask object.
function M.ask(opts)
  local self = setmetatable({ opts = opts, ended = false }, Ask)
  local got, size = {}, 0
  local request = opts.request or M.post
  self.handle = request{
    url = (tostring(opts.base or ""):gsub("/+$", "")) .. "/kobo/ask",
    body = opts.body,
    first_chunk_timeout = M.ASK_TIMEOUT,
    idle_timeout = M.SEND_TIMEOUT,
    schedule = opts.schedule,
    unschedule = opts.unschedule,
    on_chunk = function(text)
      if size + #text <= M.MAX_ASK_REPLY then
        got[#got + 1] = text
        size = size + #text
      end
    end,
    on_head = function(status) self.status = status end,
    on_done = function()
      local id, how = M.ask_reply(concat(got))
      if how then
        self:finish("on_started", id, how)
      else
        self:finish("on_error", "the bridge's reply to the ask is not a page id")
      end
    end,
    on_error = function(message) self:finish("on_error", message, self.status) end,
  }
  return self
end

function Ask:finish(name, arg, arg2)
  if self.ended then return end
  self.ended = true
  local fn = self.opts[name]
  if fn then pcall(fn, arg, arg2) end
end

--- Stops the ask. No callback runs after cancel().
function Ask:cancel()
  self.ended = true
  if self.handle then self.handle:cancel() end
end

return M
