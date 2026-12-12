#!/usr/bin/env bash
# Start the KOReader desktop emulator as a Kobo Libra Colour, with this
# repo's emulator patches linked in (paper look, window on top, demo loader).
#
#   KOREADER_DIR   KOReader source checkout with a built emulator (to rebuild
#                  after moving it, delete its CMake cache and run ./kodev build)
#                  (default: .local/koreader in this repo)
#   OPENUI_DEMO=0  start without the demo screen
#   EMULATE_READER_FLASH  e-ink flash length in ms for full refreshes (default 100)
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

# Serve the e-ink adapter's handwriting fonts as fonts/openui/.
ln -sfn "$repo/adapters/eink/fonts" "$emu_dir/fonts/openui"

export EMULATE_READER_FLASH="${EMULATE_READER_FLASH:-100}"

# Start the built emulator directly (what `kodev run` does after building).
# This skips kodev's rebuild step, so the build folder can move: the binaries
# use relative paths, only a rebuild needs the original CMake cache.
# 632x840 points = 1264x1680 pixels on a Retina Mac = the Libra Colour panel.
export EMULATE_READER_W=632 EMULATE_READER_H=840 EMULATE_READER_DPI=300
cd "$emu_dir"
while true; do
    code=0
    ./luajit reader.lua -d || code=$?
    # KOReader asks for a restart with exit code 85.
    [[ $code -eq 85 ]] || exit "$code"
done
