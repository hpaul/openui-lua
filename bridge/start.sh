#!/bin/sh
# Runs the bridge (tablet MCP server + Kobo routes) detached in the
# background, so it outlives the terminal or Claude session that started it.
# For development: an MCP client can also start the bridge itself (cli.ts).
#
#   bridge/start.sh           start it, unless it already answers
#   bridge/start.sh stop      stop the one this script started
#   bridge/start.sh status    say whether it answers
#
# Port: BRIDGE_PORT (default 8787). Reply source: BRIDGE_SOURCE (default
# claude-code, with the Claude Code login of CLAUDE_CONFIG_DIR). Log:
# .local/bridge.log; process id: .local/bridge.pid.
set -eu

bridge=$(cd "$(dirname "$0")" && pwd)
local_dir="$bridge/../.local"
mkdir -p "$local_dir"
log="$local_dir/bridge.log"
pidfile="$local_dir/bridge.pid"
port=${BRIDGE_PORT:-8787}

up() { curl -s -m 2 "http://127.0.0.1:$port/health" >/dev/null 2>&1; }

case "${1:-start}" in
  status)
    if up; then echo "bridge answers on port $port"; else echo "bridge is not running on port $port"; exit 1; fi
    ;;
  stop)
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
      kill "$(cat "$pidfile")"
      rm -f "$pidfile"
      echo "bridge stopped"
    else
      echo "no bridge started by this script is running"
      if up; then echo "(something else answers on port $port)"; fi
    fi
    ;;
  start)
    if up; then
      echo "bridge already answers on port $port"
      exit 0
    fi
    cd "$bridge"
    BRIDGE_SOURCE=${BRIDGE_SOURCE:-claude-code} nohup node src/cli.ts serve >>"$log" 2>&1 </dev/null &
    echo $! >"$pidfile"
    i=0
    while [ $i -lt 20 ]; do
      if up; then
        echo "bridge started on port $port (pid $(cat "$pidfile")), log: $log"
        exit 0
      fi
      sleep 0.5
      i=$((i + 1))
    done
    echo "bridge did not answer within 10 s; see $log" >&2
    exit 1
    ;;
  *)
    echo "usage: bridge/start.sh [start|stop|status]" >&2
    exit 2
    ;;
esac
