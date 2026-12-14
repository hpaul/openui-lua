/* openui_clay.rotate: turns an 8-bit grey bitmap by any angle (plan §19, P9).

   A canvas card is drawn upright into a grey bitmap of its paint rect; a
   tilted card's bitmap is then resampled into a bitmap of its paint box (the
   axis-aligned bounds of the turned paint rect). The caller gives the
   inverse map, so this file knows nothing about cards or angles:

     source position of destination pixel (x, y), in source pixel units
     (pixel i's centre at i):
       u = u0 + x * dux + y * duy
       v = v0 + x * dvx + y * dvy

   (eink.canvas.geom sample_map computes it from the card's transform.)

   Lua:
     openui_clay.rotate{
       src = string | address, sw =, sh =, sstride = (default sw),
       dst = address | nil,    dw =, dh =, dstride = (default dw * dstep),
       dstep = 1 | 2,          -- 1: grey (BB8); 2: grey and alpha (BB8A)
       map = { u0, v0, dux, dvx, duy, dvy },
       mode = "crisp" | "bilinear" | "nearest",   -- default "crisp"
     }
     -> nothing when dst is given, else a string of dh * dstride bytes.

   An address is a number (the host passes tonumber(ffi.cast("uintptr_t",
   bb.data))) or a light userdata; a string src is read in place. Pixels with
   no source behind them are paper: grey 255, and alpha 0 when dstep is 2.

   Modes:
     bilinear  the four nearest source pixels, weighted. Greys stay smooth,
               but a black stroke's edge turns grey, and A2 frames (pan, drag)
               show those greys as black or white, so tilted ink looks ragged
               while moving.
     nearest   the nearest source pixel: crisp, but strokes change width by
               a pixel along their length (aliasing).
     crisp     bilinear, then where the source pixels that weigh in span at
               least CRISP_EDGE levels (an ink edge), the result snaps to the
               darkest of them below CRISP_CUT and to the lightest above. So
               black-and-white ink stays black and white, an A2 frame (which
               cuts at the middle grey) shows exactly what it would show of
               the bilinear result, and grey fills and images (small local
               range) stay bilinear. The default: measured in
               tools/clay/rotate_bench.lua.

   Fixed point: 16.16, rounded (not truncated) from the double map, so a
   map that lands on whole pixels (0 and 90 degrees) copies exactly. Each row
   is clipped to the span whose samples touch the source before the inner
   loop, so the fixed-point values stay within the source's size.

   Never reads or writes outside the buffers it is given: sizes are checked
   against MAX_SIDE, strides against widths, a string src against its
   length. Bad arguments raise a Lua error (the host calls it in pcall). */

#define ROT_MAX_SIDE 16384 /* px: any side of src or dst */
#define ROT_CRISP_EDGE 128 /* levels: a local range this wide is an ink edge */
#define ROT_CRISP_CUT 128  /* an ink edge sample this light or lighter snaps light */

enum { ROT_CRISP = 0, ROT_BILINEAR = 1, ROT_NEAREST = 2 };

typedef struct {
  const uint8_t *src;
  int sw, sh;
  size_t sstride;
  uint8_t *dst;
  int dw, dh;
  size_t dstride;
  int dstep;
  double map[6]; /* u0, v0, dux, dvx, duy, dvy */
  int mode;
} RotJob;

static int32_t rot_fix(double v) { return (int32_t)floor(v * 65536.0 + 0.5); }

static void rot_put(uint8_t *p, int step, int grey, int alpha) {
  p[0] = (uint8_t)grey;
  if (step == 2) p[1] = (uint8_t)alpha;
}

/* Crisp mode: a sample whose weighing neighbours span [lo, hi] at least
   ROT_CRISP_EDGE wide (an ink edge) snaps to hi when it is ROT_CRISP_CUT or
   lighter, else to lo; any other sample stays g. */
static int rot_snap(int g, int lo, int hi) {
  if (hi - lo < ROT_CRISP_EDGE) return g;
  return g >= ROT_CRISP_CUT ? hi : lo;
}

/* The blend of two source pixels p, q with weight f/256 on q (crisp: snapped). */
static int rot_mix2(int p, int q, int f, int crisp) {
  int g = (p * (256 - f) + q * f + 128) >> 8;
  if (crisp) g = rot_snap(g, p < q ? p : q, p > q ? p : q);
  return g;
}

/* Narrows the span [*x0, *x1) (inside [0, dw]) to the row positions x where
   a + b * x lies in the open interval (lo, hi). An empty result keeps
   *x0 and sets *x1 = *x0, so both stay inside [0, dw]. */
static void rot_clip(double a, double b, double lo, double hi, int *x0, int *x1) {
  double l = (double)*x0, h = (double)*x1;
  if (b == 0.0) {
    if (!(a > lo && a < hi)) h = l;
  } else {
    double t0 = (lo - a) / b, t1 = (hi - a) / b;
    if (t0 > t1) { double t = t0; t0 = t1; t1 = t; }
    /* x strictly inside (t0, t1): from floor(t0) + 1 up to ceil(t1) - 1 */
    double f0 = floor(t0) + 1.0, f1 = ceil(t1);
    if (f0 > l) l = f0;
    if (f1 < h) h = f1;
  }
  if (!(h > l)) { *x1 = *x0; return; }
  *x0 = (int)l;
  *x1 = (int)h;
}

/* One source pixel, or -1 when (iu, iv) is outside the source. */
static int rot_at(const RotJob *j, int iu, int iv) {
  if (iu < 0 || iv < 0 || iu >= j->sw || iv >= j->sh) return -1;
  return j->src[(size_t)iv * j->sstride + (size_t)iu];
}

/* A sample whose four neighbours may leave the source: missing ones count
   as transparent (alpha), and the grey of those present is used. */
static void rot_edge(const RotJob *j, int32_t u, int32_t v, uint8_t *out) {
  int iu = u >> 16, iv = v >> 16; /* u, v >= -65536 here: arithmetic shift */
  int fu = (u >> 8) & 255, fv = (v >> 8) & 255;
  int p[4] = { rot_at(j, iu, iv), rot_at(j, iu + 1, iv), rot_at(j, iu, iv + 1), rot_at(j, iu + 1, iv + 1) };
  int w[4] = { (256 - fu) * (256 - fv), fu * (256 - fv), (256 - fu) * fv, fu * fv };
  int cover = 0, sum = 0, lo = 255, hi = 0;
  for (int k = 0; k < 4; k++) {
    if (p[k] < 0 || w[k] == 0) continue;
    cover += w[k];
    sum += p[k] * w[k];
    if (p[k] < lo) lo = p[k];
    if (p[k] > hi) hi = p[k];
  }
  if (cover == 0) { rot_put(out, j->dstep, 255, 0); return; }
  int grey = (sum + cover / 2) / cover;
  int alpha = (cover * 255 + 32768) >> 16;
  if (j->mode == ROT_CRISP) {
    grey = rot_snap(grey, lo, hi);
    alpha = alpha >= 128 ? 255 : 0;
  }
  if (j->dstep == 1) grey = 255 - (((255 - grey) * alpha + 127) / 255); /* over paper */
  rot_put(out, j->dstep, grey, alpha);
}

static void rot_run(const RotJob *j) {
  const double *m = j->map;
  int32_t dux = rot_fix(m[2]), dvx = rot_fix(m[3]);
  for (int y = 0; y < j->dh; y++) {
    uint8_t *row = j->dst + (size_t)y * j->dstride;
    double ur = m[0] + y * m[4], vr = m[1] + y * m[5];
    int x0 = 0, x1 = j->dw;
    /* Some source pixel can weigh in: u in (-1, sw), v in (-1, sh). Nearest
       needs round(u) in [0, sw), a narrower span; the loop tests each pixel. */
    rot_clip(ur, m[2], -1.0, (double)j->sw, &x0, &x1);
    rot_clip(vr, m[3], -1.0, (double)j->sh, &x0, &x1);
    for (int x = 0; x < x0; x++) rot_put(row + (size_t)x * j->dstep, j->dstep, 255, 0);
    for (int x = x1; x < j->dw; x++) rot_put(row + (size_t)x * j->dstep, j->dstep, 255, 0);
    if (x1 <= x0) continue;
    int32_t u = rot_fix(ur + x0 * m[2]), v = rot_fix(vr + x0 * m[3]);
    uint8_t *out = row + (size_t)x0 * j->dstep;
    if (j->mode == ROT_NEAREST) {
      for (int x = x0; x < x1; x++, u += dux, v += dvx, out += j->dstep) {
        int iu = (u + 32768) >> 16, iv = (v + 32768) >> 16;
        int p = rot_at(j, iu, iv);
        if (p < 0) rot_put(out, j->dstep, 255, 0); else rot_put(out, j->dstep, p, 255);
      }
      continue;
    }
    const int sw1 = j->sw - 1, sh1 = j->sh - 1;
    const size_t ss = j->sstride;
    const int crisp = j->mode == ROT_CRISP;
    for (int x = x0; x < x1; x++, u += dux, v += dvx, out += j->dstep) {
      if (u < 0 || v < 0) { rot_edge(j, u, v, out); continue; }
      int iu = u >> 16, iv = v >> 16;
      int fu = (u >> 8) & 255, fv = (v >> 8) & 255;
      /* the right or lower neighbour leaves the source, unless its weight is 0 */
      if (iu >= sw1 || iv >= sh1) {
        if ((iu > sw1 || iv > sh1) || (iu == sw1 && fu) || (iv == sh1 && fv)) { rot_edge(j, u, v, out); continue; }
        int p = j->src[(size_t)iv * ss + (size_t)iu]; /* exactly on the last row or column */
        if (iu == sw1 && iv < sh1 && fv) p = rot_mix2(p, j->src[(size_t)(iv + 1) * ss + (size_t)iu], fv, crisp);
        else if (iv == sh1 && iu < sw1 && fu) p = rot_mix2(p, j->src[(size_t)iv * ss + (size_t)iu + 1], fu, crisp);
        rot_put(out, j->dstep, p, 255);
        continue;
      }
      const uint8_t *s = j->src + (size_t)iv * ss + (size_t)iu;
      int a = s[0], b = s[1], c = s[ss], d = s[ss + 1];
      int top = a * (256 - fu) + b * fu;
      int bot = c * (256 - fu) + d * fu;
      int g = (top * (256 - fv) + bot * fv + 32768) >> 16;
      if (crisp) {
        /* the range of the neighbours that weigh in: a sample on a pixel stays it */
        int lo = a, hi = a;
        if (fu) { if (b < lo) lo = b; else if (b > hi) hi = b; }
        if (fv) { if (c < lo) lo = c; else if (c > hi) hi = c; }
        if (fu && fv) { if (d < lo) lo = d; else if (d > hi) hi = d; }
        g = rot_snap(g, lo, hi);
      }
      rot_put(out, j->dstep, g, 255);
    }
  }
}

/* An address argument: a number or a light userdata; NULL when it is neither. */
static uintptr_t rot_addr(lua_State *L, int idx) {
  if (lua_type(L, idx) == LUA_TLIGHTUSERDATA) return (uintptr_t)lua_touserdata(L, idx);
  if (lua_type(L, idx) == LUA_TNUMBER) {
    lua_Number n = lua_tonumber(L, idx);
    if (n > 0 && n == floor(n) && n < 18446744073709551616.0) return (uintptr_t)n;
  }
  return 0;
}

static int rot_int(lua_State *L, const char *key, int def) {
  lua_getfield(L, 1, key);
  int r = def;
  if (lua_type(L, -1) == LUA_TNUMBER) {
    lua_Number n = lua_tonumber(L, -1);
    if (n != floor(n) || n < 0 || n > 4.0 * ROT_MAX_SIDE) luaL_error(L, "rotate: %s must be a whole number in range", key);
    r = (int)n;
  } else if (!lua_isnil(L, -1)) {
    luaL_error(L, "rotate: %s must be a number", key);
  }
  lua_pop(L, 1);
  return r;
}

static int l_rotate(lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  RotJob j;
  memset(&j, 0, sizeof j);
  j.sw = rot_int(L, "sw", -1);
  j.sh = rot_int(L, "sh", -1);
  j.dw = rot_int(L, "dw", -1);
  j.dh = rot_int(L, "dh", -1);
  j.dstep = rot_int(L, "dstep", 1);
  if (j.sw < 1 || j.sh < 1 || j.dw < 1 || j.dh < 1 || j.sw > ROT_MAX_SIDE || j.sh > ROT_MAX_SIDE
      || j.dw > ROT_MAX_SIDE || j.dh > ROT_MAX_SIDE)
    return luaL_error(L, "rotate: sw, sh, dw, dh must be 1..%d", ROT_MAX_SIDE);
  if (j.dstep != 1 && j.dstep != 2) return luaL_error(L, "rotate: dstep must be 1 or 2");
  int ss = rot_int(L, "sstride", j.sw), ds = rot_int(L, "dstride", j.dw * j.dstep);
  if (ss < j.sw) return luaL_error(L, "rotate: sstride is less than sw");
  if (ds < j.dw * j.dstep) return luaL_error(L, "rotate: dstride is less than dw * dstep");
  j.sstride = (size_t)ss;
  j.dstride = (size_t)ds;

  lua_getfield(L, 1, "mode");
  const char *mode = lua_isnil(L, -1) ? "crisp" : lua_tostring(L, -1);
  if (!mode) return luaL_error(L, "rotate: mode must be a string");
  if (strcmp(mode, "crisp") == 0) j.mode = ROT_CRISP;
  else if (strcmp(mode, "bilinear") == 0) j.mode = ROT_BILINEAR;
  else if (strcmp(mode, "nearest") == 0) j.mode = ROT_NEAREST;
  else return luaL_error(L, "rotate: unknown mode '%s'", mode);
  lua_pop(L, 1);

  lua_getfield(L, 1, "map");
  if (!lua_istable(L, -1)) return luaL_error(L, "rotate: map must be { u0, v0, dux, dvx, duy, dvy }");
  for (int k = 0; k < 6; k++) {
    lua_rawgeti(L, -1, k + 1);
    if (lua_type(L, -1) != LUA_TNUMBER) return luaL_error(L, "rotate: map[%d] must be a number", k + 1);
    double v = lua_tonumber(L, -1);
    if (!(v > -1e7 && v < 1e7)) return luaL_error(L, "rotate: map[%d] out of range", k + 1);
    j.map[k] = v;
    lua_pop(L, 1);
  }
  lua_pop(L, 1);
  /* each step at most one source pixel per destination pixel: no fixed-point overflow */
  for (int k = 2; k < 6; k++)
    if (j.map[k] > 1.0001 || j.map[k] < -1.0001) return luaL_error(L, "rotate: map steps must be in [-1, 1]");

  lua_getfield(L, 1, "src"); /* stays on the stack while j.src is used */
  if (lua_type(L, -1) == LUA_TSTRING) {
    size_t n;
    j.src = (const uint8_t *)lua_tolstring(L, -1, &n);
    if (n < j.sstride * (size_t)(j.sh - 1) + (size_t)j.sw) return luaL_error(L, "rotate: src string is too short");
  } else {
    j.src = (const uint8_t *)rot_addr(L, -1);
    if (!j.src) return luaL_error(L, "rotate: src must be a string or an address");
  }

  lua_getfield(L, 1, "dst");
  int returns = lua_isnil(L, -1);
  if (!returns) {
    j.dst = (uint8_t *)rot_addr(L, -1);
    if (!j.dst) return luaL_error(L, "rotate: dst must be an address or nil");
  }
  lua_pop(L, 1);
  size_t n = j.dstride * (size_t)j.dh;
  if (returns) {
    /* A Lua userdata, not malloc: lua_newuserdata and lua_pushlstring raise
       (longjmp) when memory runs out, and Lua's collector frees it then. */
    j.dst = (uint8_t *)lua_newuserdata(L, n);
  }

  rot_run(&j);
  if (returns) {
    lua_pushlstring(L, (const char *)j.dst, n);
    return 1;
  }
  return 0;
}

static void rotate_register(lua_State *L) {
  lua_pushcfunction(L, l_rotate);
  lua_setfield(L, -2, "rotate");
}
