#!/usr/bin/env bash
# Plays a scenario (scenarios/<name>.lua) in the emulator against the
# OpenUI plugin, with a private bridge whose Claude is a stand-in
# (bridge/test/fake-claude.ts), so no real Claude is called. Runs
# without a window (SDL offscreen, 1264x1680) and quits when the scenario
# ends. Development tooling.
#
#   tools/koreader-emulator/scenario.sh paper
#
# Output in .local/scenarios/<name>/ (replaced on every run): the
# screenshots (KOReader's Screen:shot), steps.log, emu.log, bridge.log,
# events.jsonl (the bridge's event log) and doc/ (the document folder).
#   SCENARIO_APP      the app to open: paper, or canvas (the default for
#                     scenarios named canvas*, which start on a fresh canvas
#                     of the fixture pages in <out>/canvas)
#   SCENARIO_PORT     the private bridge's port (default 8797; never 8787)
#   SCENARIO_TIMEOUT  seconds before the emulator is stopped (default 300)
#   SCENARIO_ANSWER_WHEN  underline, or pause (the default here: the older
#                     scenarios were written for the pause), OPENUI_ANSWER_WHEN
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
name=${1:?usage: tools/koreader-emulator/scenario.sh NAME}
file="$repo/tools/koreader-emulator/scenarios/$name.lua"
[[ -f "$file" ]] || { echo "no scenario $file" >&2; exit 1; }
port=${SCENARIO_PORT:-8797}
out="$repo/.local/scenarios/$name"
rm -rf "$out"
mkdir -p "$out/doc" "$out/canvas"
app=${SCENARIO_APP:-}
if [[ -z "$app" ]]; then
  case "$name" in canvas*) app=canvas ;; *) app=paper ;; esac
fi

answer="$repo/tools/koreader-emulator/scenarios/$name-answer.txt"
[[ -f "$answer" ]] || answer=
(cd "$repo/bridge" && exec env -u ANTHROPIC_API_KEY BRIDGE_PORT="$port" BRIDGE_HOST=127.0.0.1 \
  BRIDGE_SOURCE=claude-code BRIDGE_CLAUDE_BIN="$repo/bridge/test/fake-claude.ts" \
  BRIDGE_EVENTS_FILE="$out/events.jsonl" FAKE_CLAUDE_TEXT="$answer" \
  node src/cli.ts serve >"$out/bridge.log" 2>&1) &
bridge=$!
trap 'kill $bridge 2>/dev/null || true' EXIT
for _ in $(seq 1 40); do
  curl -s -m 1 "http://127.0.0.1:$port/health" >/dev/null && break
  sleep 0.25
done

code=0
OPENUI_SCENARIO="$file" OPENUI_SCENARIO_OUT="$out" OPENUI_BRIDGE_URL="http://127.0.0.1:$port" \
  OPENUI_DOC_DIR="$out/doc" OPENUI_CANVAS_DIR="$out/canvas" OPENUI_CANVAS_SEED=fixtures \
  OPENUI_ANSWER_WHEN="${SCENARIO_ANSWER_WHEN:-pause}" OPENUI_APP="$app" EMU_ON_TOP=0 SDL_VIDEO_DRIVER=offscreen \
  EMULATE_READER_W=1264 EMULATE_READER_H=1680 \
  timeout "${SCENARIO_TIMEOUT:-300}" "$repo/tools/koreader-emulator/run.sh" >"$out/emu.log" 2>&1 || code=$?
echo "scenario $name: emulator exit $code; output in $out"
exit "$code"
