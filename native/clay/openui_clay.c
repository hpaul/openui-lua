/* openui_clay: the vendored clay_lua_bindings under a module name of our own,
   so it cannot clash with another plugin's clay.so on KOReader's shared cpath.
   Built with -fvisibility=hidden: only luaopen_openui_clay is exported.
   Build: tools/clay/build.sh.

   Clay computes in double precision here, not float: with 32-bit floats its
   grow and shrink loops (Clay__SizeContainersAlongAxis) stop making progress
   once sizes pass about 131,072 px (a step under half a float's spacing no
   longer changes a size, and the loop never ends; P7 fuzzing). The system
   and Lua headers are included first, so the macro reaches only the
   vendored Clay and bindings code, which are compiled in this one unit. */
#include "lua.h"
#include "lauxlib.h"
#include <string.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#define float double
#include "../../third_party/clay_lua_bindings/clay_lua_bindings.c"
#undef float

/* Card tilt (plan §19, P9): openui_clay.rotate, in this same module so the
   plugin ships one .so. Compiled after the #undef: it uses real floats
   nowhere, and Clay's layout code is unchanged by it. */
#include "rotate.c"

__attribute__((visibility("default")))
int luaopen_openui_clay(lua_State *L) {
  int n = luaopen_clay(L);
  rotate_register(L);
  return n;
}
