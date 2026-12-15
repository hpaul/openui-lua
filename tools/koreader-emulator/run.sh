#!/usr/bin/env bash
# Start the KOReader desktop emulator as a Kobo Libra Colour, with this
# repo's OpenUI plugin and emulator patches linked in (paper look, window on
# top, mouse pen, the plugin loader with hot reload and scenarios).
#
#   KOREADER_DIR   KOReader source checkout with a built emulator (to rebuild
#                  after moving it, delete its CMake cache and run ./kodev build)
#                  (default: .local/koreader in this repo)
#   OPENUI_APP     the plugin app shown at start: paper (default), canvas or none
#                  (patches/2-openui-reload.lua; it reopens the app when a
#                  file under core/, adapters/ or hosts/ changes)
#   OPENUI_SCENARIO  a scenario file (scenarios/*.lua) the reload patch plays
#                  through KOReader's input: pen strokes, taps, screenshots
#   OPENUI_CANVAS_ON_START  0 (default here): the plugin does not open the canvas
#                  at start as well, since the reload patch opens OPENUI_APP
#   OPENUI_MOUSE_PEN=0  the right mouse button stays a finger (2-mouse-pen.lua)
#   EMULATE_READER_FLASH  e-ink flash length in ms for full refreshes (default 100)
#   EMULATE_READER_W, EMULATE_READER_H, EMULATE_READER_DPI  the screen size
#                  (default 632x840 points at 300 dpi; see below)
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
koreader="${KOREADER_DIR:-$repo/.local/koreader}"

emu_dir="$(ls -d "$koreader"/koreader-emulator-*/koreader 2>/dev/null | head -1 || true)"
if [[ -z "$emu_dir" ]]; then
    echo "No built emulator under $koreader. Build it first: (cd \"$koreader\" && ./kodev build)" >&2
    exit 1
fi

# Link every patch from this repo into the emulator's patches folder.
mkdir -p "$emu_dir/patches"
for patch in "$repo"/tools/koreader-emulator/patches/*.lua; do
    ln -sfn "$patch" "$emu_dir/patches/$(basename "$patch")"
done

# The OpenUI plugin, as the device gets it (Tools > OpenUI paper), but from
# the repository itself: its main.lua finds core/, adapters/ and hosts/
# three folders up. Its lib/ gets the Clay module built for the Mac
# (tools/clay/build.sh mac), when there is one.
plugin="$repo/hosts/koreader/openui.koplugin"
ln -sfn "$plugin" "$emu_dir/plugins/openui.koplugin"
if [[ -f "$repo/build/clay/luajit/openui_clay.so" ]]; then
    mkdir -p "$plugin/lib"
    ln -sfn "$repo/build/clay/luajit/openui_clay.so" "$plugin/lib/openui_clay.so"
fi

# Serve the e-ink adapter's handwriting fonts as fonts/openui/.
ln -sfn "$repo/adapters/eink/fonts" "$emu_dir/fonts/openui"

export EMULATE_READER_FLASH="${EMULATE_READER_FLASH:-100}"
export OPENUI_REPO="$repo"
export OPENUI_CANVAS_ON_START="${OPENUI_CANVAS_ON_START:-0}"

# Start the built emulator directly (what `kodev run` does after building).
# This skips kodev's rebuild step, so the build folder can move: the binaries
# use relative paths, only a rebuild needs the original CMake cache.
# 632x840 points = 1264x1680 pixels on a Retina Mac = the Libra Colour panel.
# Without a Retina window (SDL_VIDEO_DRIVER=offscreen), set 1264x1680.
export EMULATE_READER_W="${EMULATE_READER_W:-632}" EMULATE_READER_H="${EMULATE_READER_H:-840}"
export EMULATE_READER_DPI="${EMULATE_READER_DPI:-300}"
cd "$emu_dir"
while true; do
    code=0
    ./luajit reader.lua -d || code=$?
    # KOReader asks for a restart with exit code 85.
    [[ $code -eq 85 ]] || exit "$code"
done
