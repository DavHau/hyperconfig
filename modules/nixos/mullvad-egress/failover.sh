# Usage: mullvad-egress-failover IFACE RESTART_UNITS PUBKEY ENDPOINT [PUBKEY ENDPOINT]...
# Moves the tunnel to the next relay of the list once the current peer has
# gone quiet. With PersistentKeepalive a live peer re-handshakes every two
# minutes, so none (or none for five minutes) means the relay is gone.
# RESTART_UNITS (space-separated, in order): units restarted once the new
# relay has answered, because the exit changed under them: first the
# tunnel's resolver (unbound keeps the old relay's resolver marked down
# and answers SERVFAIL for minutes; 2.5 measured), then egress.nix's
# restartOnExitChange. A switch writes them into a marker in the runtime
# directory, and each one leaves the marker once its restart succeeded:
# a relay that answers only after this run's wait, a restart that failed
# or a run killed mid-way (TimeoutStartSec) leaves exactly the units not
# yet restarted, and the next run with a live relay restarts those (a
# unit left failed is a no-op for `try-restart`, so it leaves the marker
# on that next run; recovering it is up to its own Restart=, and it shows
# in `systemctl --failed`).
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

# Replaces the marker's list atomically; an empty list removes it.
write_pending() {
  if [ $# -eq 0 ]; then
    rm -f "$pending"
  else
    printf '%s\n' "$@" >"$pending.tmp"
    mv "$pending.tmp" "$pending"
  fi
}

restart_after_exit_change() {
  local units=() failed=() unit i
  mapfile -t units <"$pending"
  echo "exit changed; restarting: ${units[*]}"
  for i in "${!units[@]}"; do
    unit=${units[$i]}
    [ -n "$unit" ] || continue
    systemctl try-restart -- "$unit" || failed+=("$unit")
    # what is left: the failed ones so far and the ones not yet tried
    write_pending "${failed[@]}" "${units[@]:$((i + 1))}"
  done
  if ((${#failed[@]})); then
    echo "restart failed, retried next run: ${failed[*]}" >&2
    exit 1
  fi
}

current="" handshake=0
read -r current handshake < <(wg show "$iface" latest-handshakes) || true
age=$(($(date +%s) - handshake))
if [ "$handshake" -ne 0 ] && [ "$age" -lt 300 ]; then
  if [ -s "$pending" ]; then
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
# shellcheck disable=SC2086 # word splitting intended: one unit per word
write_pending $restart_units

# Restart only once the new relay answers: a unit restarted into a dead
# tunnel fails its startup lookups just the same. Keepalive (25 s) starts
# the handshake; give it a minute, else the marker leaves it to the next run.
waited=0
until wg show "$iface" latest-handshakes | awk -v k="${keys[$next]}" '$1 == k && $2 > 0 { ok = 1 } END { exit !ok }'; do
  if [ "$waited" -ge "${FAILOVER_WAIT:-60}" ]; then
    echo "${endpoints[$next]} did not answer within ${FAILOVER_WAIT:-60} s; restart pending: $(paste -sd' ' "$pending")"
    exit 0
  fi
  sleep 1
  waited=$((waited + 1))
done
restart_after_exit_change
