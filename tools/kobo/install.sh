#!/bin/sh
# Copies the OpenUI plugin onto a Kobo that already runs KOReader
# (installed through NickelMenu). Development tooling.
#
#   tools/kobo/install.sh [mount point]   over USB, default /Volumes/KOBOeReader
#   tools/kobo/install.sh --ssh HOST      over Wi-Fi, to KOReader's SSH server
#                                         (Tools > More tools > SSH server);
#                                         KOBO_SSH_PORT (default 2222) and
#                                         KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519)
#   BRIDGE_URL=http://IP:8787 tools/kobo/install.sh ...   sets the bridge
#                                         address the plugin starts with
#
# It writes two folders on the Kobo and nothing else:
#   .adds/koreader/plugins/openui.koplugin/  the plugin (main.lua, _meta.lua,
#       NOTICE.md), the Clay module in lib/, and under repo/ the core, the
#       e-ink adapter, the KOReader host and the chat library, in the
#       repository's own layout (replaced on every run)
#   .adds/koreader/fonts/openui/             the handwriting fonts, the path
#       hosts/koreader/paint.lua asks KOReader for
# The plugin also gets bridge-url.txt: the address of the bridge
# (tools/bridge/) the plugin connects to until OpenUI settings > Bridge
# address says otherwise. It is BRIDGE_URL, or this Mac's LAN address and
# port BRIDGE_PORT (default 8787): the address of the interface that routes
# to HOST with --ssh, else of the default route.
# The lib/openui_clay.so comes from tools/clay/build.sh kobo; the install
# stops when it is missing or older than its sources.
# The apps are loaded fresh each time they open, so a new version needs no
# restart; changes to the plugin's own menu entries need a KOReader restart.
set -eu

repo=$(cd "$(dirname "$0")/../.." && pwd)
copy() { rsync -r --delete --exclude '._*' --exclude '.DS_Store' "$@"; }
export COPYFILE_DISABLE=1

# The bridge URL the plugin starts with. $1: the Kobo's address, if known.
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

# The Clay module for the Kobo (tools/clay/build.sh kobo). Stops the install
# when it is missing or older than any file it is built from.
clay_so="$repo/build/clay/kobo/openui_clay.so"
check_clay() {
  if [ ! -f "$clay_so" ]; then
    echo "install.sh: $clay_so is missing; build it with tools/clay/build.sh kobo" >&2
    exit 1
  fi
  newer=$(find "$repo/third_party" "$repo/native/clay" -type f -newer "$clay_so" | head -1)
  if [ -n "$newer" ]; then
    echo "install.sh: $clay_so is older than $newer; rebuild it with tools/clay/build.sh kobo" >&2
    exit 1
  fi
}

# Lays out both folders under $1, a KOReader folder. $2: the bridge URL.
stage() {
  plugin="$1/plugins/openui.koplugin"
  mkdir -p "$plugin/repo/adapters" "$plugin/repo/hosts" "$plugin/repo/examples/library" "$plugin/lib" \
    "$1/fonts/openui"
  copy "$repo/hosts/koreader/openui.koplugin/" "$plugin/" --exclude repo --exclude lib
  printf '%s\n' "$2" > "$plugin/bridge-url.txt"
  cp "$repo/NOTICE.md" "$plugin/"
  cp "$clay_so" "$plugin/lib/"
  copy "$repo/core" "$plugin/repo/"
  copy "$repo/adapters/eink" "$plugin/repo/adapters/" --exclude fonts
  copy "$repo/hosts/koreader" "$plugin/repo/hosts/" --exclude openui.koplugin
  cp "$repo/examples/library/openui-chat.json" "$repo/examples/library/LICENSE" "$plugin/repo/examples/library/"
  # Kalam and Patrick Hand are not used (Caveat for all prose, 14 Dec 2026).
  copy "$repo/adapters/eink/fonts/" "$1/fonts/openui/" --exclude 'Kalam-*' --exclude 'PatrickHand-*'
}

check_clay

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
  echo "Bridge: $url (OpenUI settings > Bridge address changes it)"
  echo "Open KOReader: Tools > OpenUI paper."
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
echo "Bridge: $url (OpenUI settings > Bridge address changes it)"
echo "Eject the Kobo, then in KOReader: Tools > OpenUI paper."
