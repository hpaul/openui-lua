# SSH to the Kobo (KOReader's SSH server) for the shell tools and bench.sh,
# with the options of tools/kobo/demo/ssh.mts and bridge/src/kobo-install.ts
# (keep the three in step). Development tooling; sourced, not run:
#
#   . "$repo/tools/kobo/ssh.sh"
#   kobo_ssh HOST [COMMAND]
#
#   KOBO_SSH_PORT (default 2222), KOBO_SSH_KEY (default ~/.ssh/kobo_ed25519),
#   KOBO_SSH_KNOWN_HOSTS (default ~/.ssh/known_hosts_kobo when it exists)

kobo_ssh() {
  kobo_host=$1
  shift
  kobo_known=${KOBO_SSH_KNOWN_HOSTS:-$HOME/.ssh/known_hosts_kobo}
  if [ -e "$kobo_known" ]; then
    set -- -o "UserKnownHostsFile=$kobo_known" "root@$kobo_host" "$@"
  else
    set -- "root@$kobo_host" "$@"
  fi
  ssh -i "${KOBO_SSH_KEY:-$HOME/.ssh/kobo_ed25519}" -p "${KOBO_SSH_PORT:-2222}" \
    -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=6 -o ServerAliveInterval=3 -o ServerAliveCountMax=3 -o LogLevel=ERROR "$@"
}
