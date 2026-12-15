#!/bin/bash
# Builds the openui_clay Lua C module (native/clay/openui_clay.c over the
# vendored third_party/clay and third_party/clay_lua_bindings). Development tooling.
#
#   tools/clay/build.sh mac     build/clay/luajit/openui_clay.so (Homebrew LuaJIT 2.1)
#                               build/clay/lua/openui_clay.so    (Homebrew Lua 5.5)
#   LUA54_INC=<dir> tools/clay/build.sh lua54
#                               build/clay/lua54/openui_clay.so, for a Lua 5.4 whose
#                               headers (lua.h, lauxlib.h) are in <dir> (Homebrew has
#                               no Lua 5.4; build one from lua.org, make macosx)
#   tools/clay/build.sh kobo    prebuilt/kobo/openui_clay.so (committed; openui-kobo install
#                               copies it onto the Kobo) and its sources stamp
#                               prebuilt/kobo/openui_clay.sources.sha256, with the official
#                               koxtoolchain "kobo" prebuilt (github.com/koreader/koxtoolchain,
#                               release 2026.08, kobo.tar.zst, 100,371,791 bytes) in an
#                               amd64 Debian container (Docker). Fails unless every GLIBC_
#                               version is <= 2.11, the float ABI is hard-float, and no
#                               libstdc++ is needed.
#
# Every build uses -DCLAY_DISABLE_SIMD, so all runtimes compute the same floats
# and the layout goldens match across Mac and device. No -llua: the Lua C API
# comes from the host process (KOReader's luajit exports it).
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
src="$repo/native/clay/openui_clay.c"
out="$repo/build/clay"
common=(-O2 -shared -fPIC -std=gnu99 -fvisibility=hidden -DCLAY_DISABLE_SIMD -Wall -Wno-unused-variable -Wno-unused-function)

mac() {
  mkdir -p "$out/luajit" "$out/lua"
  cc "${common[@]}" -undefined dynamic_lookup -I/opt/homebrew/opt/luajit/include/luajit-2.1 -o "$out/luajit/openui_clay.so" "$src"
  cc "${common[@]}" -undefined dynamic_lookup -I/opt/homebrew/opt/lua/include/lua -o "$out/lua/openui_clay.so" "$src"
  echo "built $out/luajit/openui_clay.so and $out/lua/openui_clay.so"
}

# The stamp of the Kobo build's sources: one "<sha256>  <path>" line per file, sorted by path. The install
# (bridge/src/kobo-install.ts claySourcesStamp) computes the same and stops when they differ.
stamp() {
  (cd "$repo" && find native/clay third_party/clay third_party/clay_lua_bindings -type f ! -name '._*' ! -name .DS_Store |
    LC_ALL=C sort | while read -r f; do shasum -a 256 "$f"; done)
}

kobo() {
  local tc="$repo/.local/koxtoolchain/kobo.tar.zst"
  if [[ ! -f "$tc" ]]; then
    mkdir -p "$(dirname "$tc")"
    gh release download 2026.08 -R koreader/koxtoolchain -p kobo.tar.zst -D "$(dirname "$tc")"
  fi
  local inc="$repo/.local/koreader/base/build"
  inc=$(find "$inc" -maxdepth 4 -type d -path '*staging/include/luajit-2.1' | head -1)
  [[ -n "$inc" ]] || { echo "LuaJIT headers not found under .local/koreader/base/build (build the emulator first)" >&2; exit 1; }
  local stage; stage=$(mktemp -d)
  mkdir -p "$stage/work/src" "$stage/work/inc" "$stage/work/out"
  zstd -d -q -c "$tc" > "$stage/work/kobo.tar"
  cp -R "$repo/native" "$repo/third_party" "$stage/work/src/"
  local sources; sources=$(stamp)
  cp "$inc"/*.h "$stage/work/inc/"
  cat > "$stage/work/build.sh" <<'EOS'
set -eu
tar -xf /work/kobo.tar -C /opt
T=/opt/x-tools/arm-kobo-linux-gnueabihf/bin/arm-kobo-linux-gnueabihf-
${T}gcc -O2 -fPIC -shared -std=gnu99 -fvisibility=hidden -DCLAY_DISABLE_SIMD \
  -march=armv7-a -mtune=cortex-a53 -mfpu=neon -mthumb -mfloat-abi=hard -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 \
  -I/work/inc -o /work/out/openui_clay.so /work/src/native/clay/openui_clay.c -lm
${T}strip --strip-unneeded /work/out/openui_clay.so
bad=$(${T}objdump -T /work/out/openui_clay.so | grep -o 'GLIBC_[0-9.]*' | sort -u | awk -F'[_.]' '$2 > 2 || ($2 == 2 && $3 > 11)')
[ -z "$bad" ] || { echo "glibc too new: $bad"; exit 1; }
! ${T}objdump -T /work/out/openui_clay.so | grep -q GLIBCXX || { echo "needs libstdc++"; exit 1; }
${T}readelf -A /work/out/openui_clay.so | grep -q 'Tag_ABI_VFP_args: VFP registers' || { echo "not hard-float"; exit 1; }
${T}objdump -T /work/out/openui_clay.so | grep -o 'GLIBC_[0-9.]*' | sort -u | tr '\n' ' '; echo "hard-float, no libstdc++"
EOS
  local c; c=$(docker create --platform linux/amd64 debian:bookworm-slim bash /work/build.sh)
  COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -cf - -C "$stage" work | docker cp - "$c:/"
  docker start -a "$c"
  local prebuilt="$repo/prebuilt/kobo"
  mkdir -p "$prebuilt"
  docker cp "$c:/work/out/openui_clay.so" "$prebuilt/openui_clay.so"
  docker rm "$c" >/dev/null
  printf '%s\n' "$sources" > "$prebuilt/openui_clay.sources.sha256"
  rm -rf "$stage"
  echo "built $prebuilt/openui_clay.so"
}

lua54() {
  local inc=${LUA54_INC:?set LUA54_INC to the folder with the lua.h of Lua 5.4}
  mkdir -p "$out/lua54"
  cc "${common[@]}" -undefined dynamic_lookup -I"$inc" -o "$out/lua54/openui_clay.so" "$src"
  echo "built $out/lua54/openui_clay.so"
}

case "${1:-}" in
  mac) mac ;;
  lua54) lua54 ;;
  kobo) kobo ;;
  *) echo "usage: $0 mac|lua54|kobo" >&2; exit 2 ;;
esac
