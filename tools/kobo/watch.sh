#!/bin/sh
# A plain live feed for a terminal pane while recording a demo: what the
# Kobo canvas does (its KOReader log, over SSH, read only) and how the
# bridge and Claude answer (.local/kobo-events.jsonl), one line per event,
# with local times. Development tooling (tools/kobo/demo/watch.mts; see
# tools/kobo/README.md).
#
#   tools/kobo/watch.sh [HOST] [--last N] [--all]
#     HOST   the Kobo's address (default $KOBO_HOST); without one, only the bridge
#   KOBO_SSH_PORT (default 2222), KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
exec node "$here/demo/watch.mts" "$@"
