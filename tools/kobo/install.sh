#!/bin/sh
# Copies the OpenUI demo plugin onto a Kobo that already runs KOReader
# (installed through NickelMenu). Development tooling.
#
#   tools/kobo/install.sh [mount point]   over USB, default /Volumes/KOBOeReader
#   tools/kobo/install.sh --ssh HOST      over Wi-Fi, to KOReader's SSH server
#                                         (Tools > More tools > SSH server);
#                                         KOBO_SSH_PORT (default 2222) and
#                                         KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519)
#   BRIDGE_URL=http://IP:8787 tools/kobo/install.sh ...   sets the bridge
#                                         address for the demo's remote example
#
# It writes two folders on the Kobo and nothing else:
#   .adds/koreader/plugins/openui.koplugin/  the plugin, with the core, the
#       e-ink adapter, the KOReader painter, the demo and the examples under
#       repo/ in the repository's own layout (replaced on every run)
#   .adds/koreader/fonts/openui/             the handwriting fonts, the path
#       hosts/koreader/paint.lua asks KOReader for
# The plugin also gets bridge-url.txt: the address of the bridge
# (tools/bridge/) the demo's remote example connects to. It is BRIDGE_URL, or
# this Mac's LAN address and port BRIDGE_PORT (default 8787): the address of
# the interface that routes to HOST with --ssh, else of the default route.
# The demo is loaded fresh each time it opens, so a new version needs no
# restart; changes to the plugin's own menu entries need a KOReader restart.
set -eu

repo=$(cd "$(dirname "$0")/../.." && pwd)
copy() { rsync -r --delete --exclude '._*' --exclude '.DS_Store' "$@"; }
export COPYFILE_DISABLE=1

# The bridge URL for the remote example. $1: the Kobo's address, if known.
bridge_url() {
  if [ -n "${BRIDGE_URL:-}" ]; then
    echo "$BRIDGE_URL"
    return
  fi
  iface=$(route -n get "${1:-default}" 2>/dev/null | awk '/interface:/ { print $2; exit }')
  ip=
  if [ -n "$iface" ]; then ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true); fi
  if [ -z "$ip" ]; then
    ip=$(ifconfig 2>/dev/null | awk '/inet / && $2 != "127.0.0.1" { print $2; exit }')
  fi
  if [ -z "$ip" ]; then
    echo "install.sh: no LAN address found; set BRIDGE_URL=http://IP:8787" >&2
    ip=127.0.0.1
  fi
  echo "http://$ip:${BRIDGE_PORT:-8787}"
}

# Lays out both folders under $1, a KOReader folder. $2: the bridge URL.
stage() {
  plugin="$1/plugins/openui.koplugin"
  mkdir -p "$plugin/repo/adapters" "$plugin/repo/hosts" \
    "$plugin/repo/tests/fixtures/openui-1.0" "$plugin/repo/tools/koreader-emulator/demo" \
    "$1/fonts/openui"
  copy "$repo/hosts/koreader/openui.koplugin/" "$plugin/" --exclude repo
  printf '%s\n' "$2" > "$plugin/bridge-url.txt"
  copy "$repo/core" "$plugin/repo/"
  copy "$repo/adapters/eink" "$plugin/repo/adapters/" --exclude fonts
  copy "$repo/hosts/koreader" "$plugin/repo/hosts/" --exclude openui.koplugin
  copy "$repo/examples" "$plugin/repo/"
  cp "$repo/tests/fixtures/openui-1.0/library.json" "$plugin/repo/tests/fixtures/openui-1.0/"
  cp "$repo/tools/koreader-emulator/demo/hand.lua" "$plugin/repo/tools/koreader-emulator/demo/"
  copy "$repo/adapters/eink/fonts/" "$1/fonts/openui/"
}

if [ "${1:-}" = "--ssh" ]; then
  host=${2:?usage: tools/kobo/install.sh --ssh HOST}
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  url=$(bridge_url "$host")
  stage "$tmp" "$url"
  # ustar without macOS metadata, so the Kobo's busybox tar reads it cleanly.
  tar -C "$tmp" --format ustar --no-xattrs --no-mac-metadata -cf - plugins fonts |
    ssh -i "${KOBO_SSH_KEY:-$HOME/.ssh/kobo_ed25519}" -p "${KOBO_SSH_PORT:-2222}" \
      -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new "root@$host" \
      'cd /mnt/onboard/.adds/koreader && rm -rf plugins/openui.koplugin fonts/openui && tar -xf - && sync &&
       echo "Installed in $PWD/plugins/openui.koplugin ($(du -sh plugins/openui.koplugin | cut -f1))."'
  echo "Bridge for the remote example: $url"
  echo "Open KOReader: Tools > OpenUI demo."
  exit 0
fi

kobo=${1:-/Volumes/KOBOeReader}
koreader="$kobo/.adds/koreader"
if [ ! -d "$koreader/plugins" ]; then
  echo "No KOReader at $koreader. Is the Kobo mounted, with KOReader installed?" >&2
  exit 1
fi
url=$(bridge_url)
stage "$koreader" "$url"
find "$kobo/.adds" -name '._*' -exec rm -f {} +
sync
echo "Installed in $koreader/plugins/openui.koplugin ($(du -sh "$koreader/plugins/openui.koplugin" | cut -f1)), fonts in $koreader/fonts/openui."
echo "Bridge for the remote example: $url"
echo "Eject the Kobo, then in KOReader: Tools > OpenUI demo."
