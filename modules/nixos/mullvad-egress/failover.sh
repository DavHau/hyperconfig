# Keeps a Mullvad tunnel on a relay that answers its key.
# Usage: mullvad-egress-failover check|restore IFACE RESTART_UNITS OTHER_IFACES PUBKEY ENDPOINT [PUBKEY ENDPOINT]...
#
# check (timer): moves the tunnel to another relay of the list once the
# current peer has gone quiet. With PersistentKeepalive a live peer
# re-handshakes every two minutes, so none (or none for five minutes)
# means the relay is gone, or refuses this device's key: Mullvad refuses
# a key per relay, so a relay dead for one tunnel may serve another. One
# run tries the candidates in turn, FAILOVER_WAIT (15) seconds each:
# first the relays not marked dead for this key, then those marked dead
# within FAILOVER_DEAD_TTL (3 h), then those another tunnel (OTHER_IFACES,
# space-separated) is on right now, so two tunnels share a relay only if
# nothing else answers. A live relay is saved in the state directory.
#
# restore (after every networkd start): networkd (re)applies the .netdev,
# whose peer is the list's first relay, at boot and at every restart
# (deploys). Put the saved relay back, if it is still in the list, once
# networkd has applied its own; so a deploy keeps the relay that worked
# instead of resetting it to one this key may be refused on.
#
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
mode=$1
iface=$2
restart_units=$3
other_ifaces=$4
shift 4
keys=()
endpoints=()
while [ $# -ge 2 ]; do
  keys+=("$1")
  endpoints+=("$2")
  shift 2
done
pending="${RUNTIME_DIRECTORY:-/run/mullvad-egress-failover}/restart-pending"
state="${STATE_DIRECTORY:-/var/lib/mullvad-egress-failover}"
saved="$state/relay"
# "<pubkey> <epoch>" per relay that did not answer this key
dead="$state/dead"
dead_ttl=${FAILOVER_DEAD_TTL:-10800}
wait_s=${FAILOVER_WAIT:-15}

index_of() {
  local i
  for i in "${!keys[@]}"; do
    if [ "${keys[$i]}" = "$1" ]; then
      echo "$i"
      return 0
    fi
  done
  return 1
}

peers() { wg show "$iface" peers 2>/dev/null || true; }

answered() {
  wg show "$iface" latest-handshakes | awk -v k="$1" '$1 == k && $2 > 0 { ok = 1 } END { exit !ok }'
}

save_relay() {
  if [ "$(cat "$saved" 2>/dev/null)" != "$1" ]; then
    printf '%s\n' "$1" >"$saved.tmp"
    mv "$saved.tmp" "$saved"
  fi
}

is_dead() {
  [ -s "$dead" ] || return 1
  awk -v k="$1" -v min=$(($(date +%s) - dead_ttl)) '$1 == k && $2 > min { f = 1 } END { exit !f }' "$dead"
}

# set_dead KEY mark|clear; expired entries drop out on the way.
set_dead() {
  local min
  min=$(($(date +%s) - dead_ttl))
  [ "$2" = mark ] || is_dead "$1" || return 0
  {
    if [ -s "$dead" ]; then
      awk -v k="$1" -v min="$min" '$1 != k && $2 > min' "$dead"
    fi
    if [ "$2" = mark ]; then
      echo "$1 $(date +%s)"
    fi
  } >"$dead.tmp"
  mv "$dead.tmp" "$dead"
}

# Replaces the peer (all of them) with relay number $1.
switch_to() {
  local args=() p
  for p in $(peers); do
    args+=(peer "$p" remove)
  done
  wg set "$iface" "${args[@]}" peer "${keys[$1]}" endpoint "${endpoints[$1]}" \
    allowed-ips 0.0.0.0/0,::/0 persistent-keepalive 25
}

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
  [ -s "$pending" ] || return 0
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

restore() {
  local key i n
  [ -s "$saved" ] || exit 0
  key=$(<"$saved")
  if ! i=$(index_of "$key"); then
    echo "saved relay $key is no longer listed; staying on ${endpoints[0]}"
    exit 0
  fi
  [ "$i" -ne 0 ] || exit 0
  # networkd applies the .netdev's peer (the first relay) asynchronously,
  # maybe after this unit started: wait for it, so it cannot overwrite
  # the saved one. No first relay after 10 s: networkd left the peer
  # alone (or the failover moved it since).
  for ((n = 0; n < 10; n++)); do
    if peers | grep -xF -- "${keys[0]}" >/dev/null; then
      switch_to "$i"
      echo "back on the saved relay ${endpoints[$i]} (networkd had set ${endpoints[0]})"
      exit 0
    fi
    sleep 1
  done
  echo "peer after 10 s: $(peers | paste -sd' ') (saved: ${endpoints[$i]}); left as is"
}

# one run at a time per tunnel: restore and check both move the peer
exec 9>"$state/lock"
flock 9

case $mode in
restore)
  restore
  exit 0
  ;;
check) ;;
*)
  echo "unknown mode $mode" >&2
  exit 2
  ;;
esac

current="" handshake=0
read -r current handshake < <(wg show "$iface" latest-handshakes) || true
# A peer set moments ago (restore, a networkd restart) has no handshake
# yet: give it one wait before calling it dead.
if [ -n "$current" ] && [ "$handshake" -eq 0 ]; then
  for ((n = 0; n < wait_s; n++)); do
    answered "$current" && break
    sleep 1
  done
  read -r current handshake < <(wg show "$iface" latest-handshakes) || true
fi
age=$(($(date +%s) - handshake))
if [ "$handshake" -ne 0 ] && [ "$age" -lt 300 ]; then
  save_relay "$current"
  set_dead "$current" clear
  restart_after_exit_change
  exit 0
fi
[ -z "$current" ] || set_dead "$current" mark

# Candidates in list order from the one after the current, without it.
cur=$(index_of "$current") || cur=-1
taken=" "
for o in $other_ifaces; do
  taken+="$(wg show "$o" peers 2>/dev/null | paste -sd' ' || true) "
done
fresh=() stale=() shared=()
for ((n = 1; n <= ${#keys[@]}; n++)); do
  i=$(((cur + n) % ${#keys[@]}))
  [ "$i" -ne "$cur" ] || continue
  if [[ $taken == *" ${keys[$i]} "* ]]; then
    shared+=("$i")
  elif is_dead "${keys[$i]}"; then
    stale+=("$i")
  else
    fresh+=("$i")
  fi
done
order=("${fresh[@]}" "${stale[@]}" "${shared[@]}")
if ((${#order[@]} == 0)); then
  echo "no other relay to try" >&2
  exit 0
fi

echo "no recent handshake with ${current:-any peer}; trying ${#order[@]} relays (${#stale[@]} recently dead for this key, ${#shared[@]} in use by another tunnel, tried last)"
if [ -n "$restart_units" ]; then
  # shellcheck disable=SC2086 # word splitting intended: one unit per word
  write_pending $restart_units
fi

# Restart only once the new relay answers: a unit restarted into a dead
# tunnel fails its startup lookups just the same. Setting the keepalive
# sends one at once, which starts the handshake (retried every 5 s).
for i in "${order[@]}"; do
  echo "switching to ${endpoints[$i]}"
  switch_to "$i"
  for ((n = 0; n < wait_s; n++)); do
    if answered "${keys[$i]}"; then
      echo "${endpoints[$i]} answered"
      save_relay "${keys[$i]}"
      set_dead "${keys[$i]}" clear
      restart_after_exit_change
      exit 0
    fi
    sleep 1
  done
  echo "${endpoints[$i]} did not answer within $wait_s s"
  set_dead "${keys[$i]}" mark
done
if [ -s "$pending" ]; then
  echo "no relay answered; restart pending: $(paste -sd' ' "$pending")"
fi
