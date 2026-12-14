#!/bin/sh
# Runs the canvas benchmark and acceptance run on the Kobo, inside KOReader
# (hosts/koreader/canvas/bench.lua), over SSH, and prints the results as
# they come. Development tooling.
#
#   tools/kobo/bench.sh HOST [request]
#     HOST      the Kobo's address (KOReader: Tools > More tools > SSH server)
#     request   optional settings for the run, for example
#               "runs=8 photo=10" or "skip=refresh,settle" (see bench.lua)
#   KOBO_SSH_PORT (default 2222), KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519),
#   BENCH_TIMEOUT seconds to wait for the end (default 600)
#
# Before: install the plugin (tools/kobo/install.sh --ssh HOST) and open
# Tools > OpenUI canvas on the Kobo. The canvas app looks once a second for
# openui-bench/request in KOReader's folder; this script writes it, then
# reads openui-bench/result.txt until its END line. The screen is the
# benchmark's for one to three minutes; in section 5 it holds each settle
# refresh for a photo (the line says "PHOTO NOW").
#
# Output is also kept on the Kobo (openui-bench/result-<time>.txt) and here
# in .local/kobo-bench/result-<time>.txt.
set -eu

host=${1:?usage: tools/kobo/bench.sh HOST [request]}
request=${2:-}
repo=$(cd "$(dirname "$0")/../.." && pwd)
dir=/mnt/onboard/.adds/koreader/openui-bench
kobo() {
  ssh -i "${KOBO_SSH_KEY:-$HOME/.ssh/kobo_ed25519}" -p "${KOBO_SSH_PORT:-2222}" \
    -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "root@$host" "$@"
}

kobo "mkdir -p $dir && rm -f $dir/result.txt && printf '%s\n' '$request' > $dir/request.tmp && mv $dir/request.tmp $dir/request"
echo "Requested; waiting for OpenUI canvas to start the benchmark (it must be open on the Kobo)."

out="$repo/.local/kobo-bench"
mkdir -p "$out"
local_file="$out/result-$(date +%Y%m%dT%H%M%S).txt"
: > "$local_file"
seen=0
deadline=$(( $(date +%s) + ${BENCH_TIMEOUT:-600} ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  sleep 2
  text=$(kobo "cat $dir/result.txt 2>/dev/null" || true)
  [ -n "$text" ] || continue
  printf '%s\n' "$text" > "$local_file"
  total=$(printf '%s\n' "$text" | wc -l | tr -d ' ')
  if [ "$total" -gt "$seen" ]; then
    printf '%s\n' "$text" | tail -n $((total - seen))
    seen=$total
  fi
  if printf '%s\n' "$text" | grep -q '  END$'; then
    echo "Saved in $local_file"
    exit 0
  fi
done
if kobo "test -e $dir/request"; then
  echo "Nothing started: is Tools > OpenUI canvas open on the Kobo?" >&2
else
  echo "The benchmark did not finish within ${BENCH_TIMEOUT:-600} s; partial results in $local_file" >&2
fi
exit 1
