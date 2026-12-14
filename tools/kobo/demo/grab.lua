--[[
The Kobo side of tools/kobo/mirror.sh: runs under KOReader's LuaJIT on the
Kobo, started over SSH with this file's text on stdin (nothing is written to
the Kobo's storage). Development tooling, never installed.

It reads the framebuffer (/dev/fb0, mmapped, 32 bpp BGRA), and sends only
the rows that changed, as 8-bit grey (the green byte: our UI is grey),
compressed with zstd level 1 (KOReader's own libzstd). The screen is
checked FPS times a second while it changes and every IDLE_MS when it has
been still for IDLE_AFTER_MS. A change is sent once the screen held still
for SETTLE_MS (so a half-painted view is not sent), at most SETTLE_ROUNDS
waits. A check looks at every other row, the other half next time: any
change is seen within two checks, for half the reading.

The Mac prepends the settings (FPS, IDLE_MS, IDLE_AFTER_MS, SETTLE_MS,
SETTLE_ROUNDS) as Lua locals. Messages on stdout, little endian:

  "H" u16 width, u16 height                 once, first
  "B" u16 y0, u16 rows, u32 bytes, f64 t    rows y0.. as zstd grey; t: when
                                            the change was seen (Unix ms)
  "K"                                       alive, after 1 s without output
  "S" u32 cpu ticks (1/100 s), f64 t        every 2 s: this process's CPU
  "P" f64 mac t, f64 t                      answer to a ping

stdin carries pings from the Mac: "p" f64 mac t, one a second. The loop
exits on EOF, after 8 s without a ping, when its parent (the SSH session)
is gone, or when stdout is stuck for 8 s: it never outlives the mirror.
]]

local ffi = require("ffi")
local bit = require("bit")
local C = ffi.C

ffi.cdef[[
int open(const char *path, int flags);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, long off);
int memcmp(const void *a, const void *b, size_t n);
void *memcpy(void *d, const void *s, size_t n);
void *malloc(size_t n);
long read(int fd, void *buf, size_t n);
long write(int fd, const void *buf, size_t n);
int fcntl(int fd, int cmd, ...);
int usleep(unsigned int us);
int getppid(void);
typedef struct { long tv_sec; long tv_nsec; } kg_timespec;
int clock_gettime(int clk, kg_timespec *ts);
typedef struct ZSTD_CCtx_s ZSTD_CCtx;
ZSTD_CCtx *ZSTD_createCCtx(void);
size_t ZSTD_compressCCtx(ZSTD_CCtx *c, void *dst, size_t cap, const void *src, size_t n, int level);
size_t ZSTD_compressBound(size_t n);
unsigned ZSTD_isError(size_t code);
]]

local EAGAIN, F_GETFL, F_SETFL, O_NONBLOCK = 11, 3, 4, 0x800
local DEADMAN_MS = 8000

local function sysfs(name)
  local f = io.open("/sys/class/graphics/fb0/" .. name)
  if not f then return nil end
  local s = f:read("*l")
  f:close()
  return s
end

local W, H = (sysfs("virtual_size") or ""):match("^(%d+),(%d+)")
W, H = tonumber(W), tonumber(H)
local STRIDE = tonumber(sysfs("stride") or "")
assert(W and H and STRIDE, "cannot read the framebuffer size from /sys/class/graphics/fb0")
assert(tonumber(sysfs("bits_per_pixel") or "") == 32, "the framebuffer is not 32 bits per pixel")

local fd = C.open("/dev/fb0", 0)
assert(fd >= 0, "cannot open /dev/fb0")
local fb = ffi.cast("uint8_t *", C.mmap(nil, STRIDE * H, 1, 1, fd, 0)) -- PROT_READ, MAP_SHARED
assert(ffi.cast("intptr_t", fb) ~= -1, "cannot mmap /dev/fb0")

local prev = ffi.cast("uint8_t *", C.malloc(STRIDE * H)) -- the screen as last sent
local grey = ffi.cast("uint8_t *", C.malloc(W * H))
local zstd = ffi.load("/mnt/onboard/.adds/koreader/libs/libzstd.so.1")
local cctx = zstd.ZSTD_createCCtx()
local cap = tonumber(zstd.ZSTD_compressBound(W * H))
local packed = ffi.cast("uint8_t *", C.malloc(cap))
assert(prev ~= nil and grey ~= nil and packed ~= nil and cctx ~= nil, "out of memory")

for _, f in ipairs({ 0, 1 }) do
  C.fcntl(f, F_SETFL, bit.bor(C.fcntl(f, F_GETFL), O_NONBLOCK))
end

local ts = ffi.new("kg_timespec")
local function clock(id)
  C.clock_gettime(id, ts)
  return tonumber(ts.tv_sec) * 1000 + tonumber(ts.tv_nsec) / 1e6
end
local function mono() return clock(1) end
local function unix_ms() return clock(0) end

local last_ping = mono()
local inbuf, inlen = ffi.new("uint8_t[256]"), 0

-- Reads pings and answers each (unless `quiet`: while a message is half
-- written). Returns false when the Mac is gone (EOF).
local send -- forward
local function serve_stdin(quiet)
  local r = C.read(0, inbuf + inlen, 256 - inlen)
  if r == 0 then return false end
  if r < 0 then return ffi.errno() == EAGAIN end
  inlen = inlen + tonumber(r)
  local off = 0
  while inlen - off >= 9 do
    if inbuf[off] == 112 then -- "p"
      local mac = ffi.new("double[1]")
      ffi.copy(mac, inbuf + off + 1, 8)
      last_ping = mono()
      if not quiet then send("P", "dd", mac[0], unix_ms()) end
    end
    off = off + 9
  end
  if off > 0 then
    C.memcpy(inbuf, inbuf + off, inlen - off)
    inlen = inlen - off
  end
  return true
end

local function quit(code) os.exit(code or 0) end

local last_out = mono()
local function write_all(p, n)
  local off, stuck = 0, nil
  while off < n do
    local r = C.write(1, p + off, n - off)
    if r > 0 then
      off, stuck = off + tonumber(r), nil
    elseif r < 0 and ffi.errno() == EAGAIN then
      stuck = stuck or mono()
      if mono() - stuck > DEADMAN_MS then quit(3) end
      if not serve_stdin(true) then quit(0) end
      C.usleep(20000)
    else
      quit(2) -- the SSH session is gone
    end
  end
  last_out = mono()
end

local hdr = ffi.new("uint8_t[32]")
local u16, u32, f64 = ffi.new("uint16_t[1]"), ffi.new("uint32_t[1]"), ffi.new("double[1]")
-- send(kind, fields, ...): fields is a string of "h" (u16), "i" (u32), "d" (f64).
function send(kind, fields, ...)
  hdr[0] = kind:byte()
  local off = 1
  for i = 1, #fields do
    local f, v = fields:sub(i, i), select(i, ...)
    if f == "h" then u16[0] = v; ffi.copy(hdr + off, u16, 2); off = off + 2
    elseif f == "i" then u32[0] = v; ffi.copy(hdr + off, u32, 4); off = off + 4
    else f64[0] = v; ffi.copy(hdr + off, f64, 8); off = off + 8 end
  end
  write_all(hdr, off)
end

-- The first changed row at or after `from` with step `step`, or nil.
local function first_diff(from, step)
  for y = from, H - 1, step do
    local o = y * STRIDE
    if C.memcmp(fb + o, prev + o, STRIDE) ~= 0 then return y end
  end
  return nil
end

-- All changed rows: y0, y1 (inclusive), or nil.
local function changed_band()
  local y0 = first_diff(0, 1)
  if not y0 then return nil end
  local y1 = y0
  for y = H - 1, y0 + 1, -1 do
    local o = y * STRIDE
    if C.memcmp(fb + o, prev + o, STRIDE) ~= 0 then y1 = y; break end
  end
  return y0, y1
end

local function keep(y0, y1)
  C.memcpy(prev + y0 * STRIDE, fb + y0 * STRIDE, (y1 - y0 + 1) * STRIDE)
end

local function send_band(y0, y1, seen)
  local rows = y1 - y0 + 1
  local n = rows * W
  for y = y0, y1 do
    local src = prev + y * STRIDE + 1 -- B G R A: the green byte
    local dst = grey + (y - y0) * W
    for x = 0, W - 1 do dst[x] = src[x * 4] end
  end
  local size = zstd.ZSTD_compressCCtx(cctx, packed, cap, grey, n, 1)
  if zstd.ZSTD_isError(size) ~= 0 then quit(4) end
  send("B", "hhid", y0, rows, tonumber(size), seen)
  write_all(packed, tonumber(size))
end

local function cpu_ticks()
  local f = io.open("/proc/self/stat")
  if not f then return 0 end
  local s = f:read("*l")
  f:close()
  local rest = s:match("%) (.*)$") or ""
  local i, ut, st = 0, 0, 0
  for v in rest:gmatch("%S+") do
    i = i + 1
    if i == 12 then ut = tonumber(v) elseif i == 13 then st = tonumber(v); break end
  end
  return ut + st
end

-- Start: the whole screen.
send("H", "hh", W, H)
keep(0, H - 1)
send_band(0, H - 1, unix_ms())

local parent = C.getppid()
local parity = 0
local last_change, last_stats = mono(), 0
while true do
  local t0 = mono()
  local t = t0
  if not serve_stdin() then quit(0) end
  if t - last_ping > DEADMAN_MS or C.getppid() ~= parent then quit(0) end
  local hit = first_diff(parity, 2)
  parity = 1 - parity
  if hit then
    local seen = unix_ms()
    local y0, y1 = changed_band()
    if y0 then
      keep(y0, y1)
      for _ = 1, SETTLE_ROUNDS do
        C.usleep(SETTLE_MS * 1000)
        local a, b = changed_band()
        if not a then break end
        keep(a, b)
        if a < y0 then y0 = a end
        if b > y1 then y1 = b end
      end
      send_band(y0, y1, seen)
      last_change = mono()
    end
  end
  t = mono()
  if t - last_stats >= 2000 then
    send("S", "id", cpu_ticks(), unix_ms())
    last_stats = t
  elseif t - last_out >= 1000 then
    send("K", "")
  end
  local period = (t - last_change < IDLE_AFTER_MS) and 1000 / FPS or IDLE_MS
  local wait = period - (mono() - t0)
  if wait > 1 then C.usleep(math.floor(wait * 1000)) end
end
