# Usage: mullvad-egress-failover IFACE RESTART_UNITS PUBKEY ENDPOINT [PUBKEY ENDPOINT]...
# Moves the tunnel to the next relay of the list once the current peer has
# gone quiet. With PersistentKeepalive a live peer re-handshakes every two
# minutes, so none (or none for five minutes) means the relay is gone.
# RESTART_UNITS (space-separated, in order): units restarted once the new
# relay has answered, because the exit changed under them: first the
# tunnel's resolver (unbound keeps the old relay's resolver marked down
# and answers SERVFAIL for minutes; 2.5 measured), then egress.nix's
# restartOnExitChange. A switch leaves a marker in the runtime directory
# until that restart ran, so a relay that answers only after this run's
# wait still gets them restarted by the next run.
iface=$1
restart_units=$2
shift 2
keys=()
endpoints=()
while [ $# -ge 2 ]; do
  keys+=("$1")
  endpoints+=("$2")
  shift 2
done
pending="${RUNTIME_DIRECTORY:-/run/mullvad-egress-failover}/restart-pending"

restart_after_exit_change() {
  echo "exit changed; restarting: $restart_units"
  local failed=() unit
  # shellcheck disable=SC2086 # word splitting intended: one unit per word
  for unit in $restart_units; do
    systemctl try-restart "$unit" || failed+=("$unit")
  done
  rm -f "$pending"
  if ((${#failed[@]})); then
    echo "restart failed: ${failed[*]}" >&2
    exit 1
  fi
}

current="" handshake=0
read -r current handshake < <(wg show "$iface" latest-handshakes) || true
age=$(($(date +%s) - handshake))
if [ "$handshake" -ne 0 ] && [ "$age" -lt 300 ]; then
  if [ -e "$pending" ]; then
    restart_after_exit_change
  fi
  exit 0
fi

next=0
for i in "${!keys[@]}"; do
  if [ "${keys[$i]}" = "$current" ]; then
    next=$(((i + 1) % ${#keys[@]}))
  fi
done

echo "no recent handshake with ${current:-any peer}; switching to ${endpoints[$next]}"
args=()
[ -n "$current" ] && args+=(peer "$current" remove)
wg set "$iface" "${args[@]}" peer "${keys[$next]}" endpoint "${endpoints[$next]}" \
  allowed-ips 0.0.0.0/0,::/0 persistent-keepalive 25
[ -n "$restart_units" ] || exit 0
touch "$pending"

# Restart only once the new relay answers: a unit restarted into a dead
# tunnel fails its startup lookups just the same. Keepalive (25 s) starts
# the handshake; give it a minute, else the marker leaves it to the next run.
waited=0
until wg show "$iface" latest-handshakes | awk -v k="${keys[$next]}" '$1 == k && $2 > 0 { ok = 1 } END { exit !ok }'; do
  if [ "$waited" -ge 60 ]; then
    echo "${endpoints[$next]} did not answer within 60 s; restart pending: $restart_units"
    exit 0
  fi
  sleep 1
  waited=$((waited + 1))
done
restart_after_exit_change
