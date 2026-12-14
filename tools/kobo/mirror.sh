#!/bin/sh
# The Kobo's screen, live on this Mac for demos: in this terminal pane (kitty
# graphics: Rex) or in a window titled "Kobo"; --record FILE.mp4 also writes
# a clean video of the Kobo's screen alone.
# Development tooling (tools/kobo/demo/mirror.mts; see tools/kobo/README.md).
#
#   tools/kobo/mirror.sh [HOST] [--term | --window] [--record FILE.mp4] [--fps N] [--height POINTS]
#   tools/kobo/mirror.sh --test [--term | --window]   a test picture, no Kobo
#     HOST   the Kobo's address (default $KOBO_HOST); KOReader's SSH server must run
#   KOBO_SSH_PORT (default 2222), KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519)
#
# --term is the default inside Rex. Ctrl-C, q or closing the window stops it,
# on the Kobo too.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
exec node --disable-warning=ExperimentalWarning "$here/demo/mirror.mts" "$@"
