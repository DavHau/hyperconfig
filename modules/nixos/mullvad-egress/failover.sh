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
# nothing else answers. Among the fresh ones the saved relay (below) comes
# first, the rest in list order from the one after the current. A live
# relay is saved in the state directory. Two tunnels that ended up on one
# relay stay there while it answers: sharing is sticky by design (both
# work; moving one off a live relay could only make it worse).
#
# restore (after every networkd start, restart and reload): networkd
# (re)applies the .netdev, whose peer is the list's first relay, at boot,
# at every restart (deploys) and at a reload of a changed .netdev. Put the
# saved relay back, if it is still in the list and not recently dead for
# this key, once networkd has applied its own; so a deploy keeps the relay
# that worked instead of resetting it to one this key may be refused on.
# If networkd's peer shows up only after restore's wait, the next check
# run tries the saved relay first.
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
#
# FAILOVER_PORT_UNITS (space-separated): those of RESTART_UNITS that the
# tunnel's port forwarder (./portforward.sh) restarts when its forwarded
# port changes. A move onto a relay (another relay, or back from the
# fallback) leaves them to it: a new server hands out a new port, and a
# restart here would come before the port forwarder knew it, so the unit
# would start on the old port and be restarted again a minute later (a
# Webtor stream cut twice per switch). Only a move onto the fallback
# restarts them here (no port forwarding there).
#
# Fallback (FAILOVER_TABLE set: the tunnel has `fallback`, ./egress.nix):
# when no relay of the list answered in a run, the tunnel's default
# routes are deleted from its table FAILOVER_TABLE, so its users' lookups
# fall through to the 6002 rules into the fallback tunnel's table (another
# tunnel; the kill switch lets them out through either interface, never
# the uplink). The state file `fallback` marks it; restore re-applies it
# after networkd put the routes back. The peer keeps cycling through the
# list (its handshakes go over the uplink, not through the table): the
# first run that sees one answer puts the routes back and clears the
# mark. Both directions restart RESTART_UNITS (the exit changed; back on
# a relay without FAILOVER_PORT_UNITS, below).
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
# a handshake older than this: the relay is gone (tests shorten it)
max_age=${FAILOVER_MAX_AGE:-300}
restore_wait=${FAILOVER_RESTORE_WAIT:-30}
table=${FAILOVER_TABLE:-}
fallback_name=${FAILOVER_FALLBACK:-the fallback tunnel}
port_units=" ${FAILOVER_PORT_UNITS:-} "
fallback_mark="$state/fallback"

# The tunnel's default routes out of its table: its users go on to the
# fallback tunnel's rules. Idempotent (networkd may have put them back).
fallback_on() {
  ip -4 route del default dev "$iface" table "$table" 2>/dev/null || true
  ip -6 route del default dev "$iface" table "$table" 2>/dev/null || true
  if [ ! -e "$fallback_mark" ]; then
    date +%s >"$fallback_mark"
    echo "<3>no relay answers: users of $iface moved to $fallback_name"
    return 0
  fi
  return 1
}

# Back on the tunnel: its default routes (networkd's own, proto static);
# IPv6 only if the tunnel has an IPv6 address.
fallback_off() {
  ip -4 route replace default dev "$iface" table "$table" proto static scope link
  # (captured, not `| grep -q`: pipefail and an early-exiting grep)
  if [[ $(ip -6 addr show dev "$iface" scope global 2>/dev/null || true) == *inet6* ]]; then
    ip -6 route replace default dev "$iface" table "$table" proto static metric 1024
  fi
  rm -f "$fallback_mark"
  echo "users of $iface back on it (off $fallback_name)"
}

in_fallback() { [ -n "$table" ] && [ -e "$fallback_mark" ]; }

# RESTART_UNITS without FAILOVER_PORT_UNITS: what a move onto a relay
# restarts (the port forwarder restarts the rest on its new port)
relay_units() {
  local u
  for u in $restart_units; do
    [[ $port_units == *" $u "* ]] || echo "$u"
  done
}

# A relay answers: if the users were on the fallback, bring them back and
# restart the units (their exit changed).
leave_fallback() {
  if in_fallback; then
    fallback_off
    add_pending < <(relay_units)
  fi
}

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
  awk -v k="$1" -v min=$(($(date +%s) - dead_ttl)) 'NF == 2 && $1 == k && $2 + 0 > min { f = 1 } END { exit !f }' "$dead"
}

# set_dead KEY mark|clear; expired entries drop out on the way.
set_dead() {
  local min
  min=$(($(date +%s) - dead_ttl))
  [ "$2" = mark ] || is_dead "$1" || return 0
  {
    if [ -s "$dead" ]; then
      awk -v k="$1" -v min="$min" 'NF == 2 && $1 != k && $2 + 0 > min' "$dead"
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

# Adds the units on stdin (one per line) to the marker; an earlier run's
# restart that failed stays pending. The marker keeps RESTART_UNITS' order
# (the resolver first), the pending ones not listed there at the end.
add_pending() {
  local old=() new=" " units=() u
  [ ! -s "$pending" ] || mapfile -t old <"$pending"
  while read -r u; do
    new+="$u "
  done
  for u in $restart_units; do
    if [[ $new == *" $u "* || " ${old[*]} " == *" $u "* ]]; then
      units+=("$u")
    fi
  done
  for u in "${old[@]}"; do
    [ -n "$u" ] || continue
    [[ " $restart_units " == *" $u "* ]] || units+=("$u")
  done
  write_pending "${units[@]}"
}

restart_after_exit_change() {
  local units=() failed=() unit i
  [ -s "$pending" ] || return 0
  # The peer is settled: let a waiting restore run while units restart
  # (a slow stop can take minutes). The marker is check's alone.
  flock -u 9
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
  local key i n limit
  if in_fallback; then
    # networkd (re)configured the link and its peer route; the users stay
    # on the fallback until a check run sees a relay answer. Its route may
    # come after this; then the next check run removes it.
    for ((n = 0; n < restore_wait; n++)); do
      [ -z "$(ip -4 route show default dev "$iface" table "$table" 2>/dev/null || true)" ] || break
      sleep 1
    done
    fallback_on || echo "still on $fallback_name: default routes of $iface removed again"
  fi
  [ -s "$saved" ] || exit 0
  key=$(<"$saved")
  if ! i=$(index_of "$key"); then
    echo "saved relay $key is no longer listed; staying on ${endpoints[0]}"
    exit 0
  fi
  [ "$i" -ne 0 ] || exit 0
  if is_dead "$key"; then
    echo "saved relay ${endpoints[$i]} recently did not answer this key; staying on ${endpoints[0]}"
    exit 0
  fi
  # networkd applies the .netdev's peer (the first relay) asynchronously,
  # maybe after this unit started: wait for it, so it cannot overwrite
  # the saved one. No first relay within the wait: networkd left the
  # peer alone (a reload of an unchanged .netdev; or the failover moved
  # it since). Still on the saved relay: 10 s, enough for networkd's
  # restart, as a reload that changes nothing (the usual case) leaves it
  # so; otherwise FAILOVER_RESTORE_WAIT (30 s).
  limit=$restore_wait
  if peers | grep -xF -- "$key" >/dev/null; then
    limit=10
  fi
  for ((n = 0; n < limit; n++)); do
    if peers | grep -xF -- "${keys[0]}" >/dev/null; then
      switch_to "$i"
      echo "back on the saved relay ${endpoints[$i]} (networkd had set ${endpoints[0]})"
      exit 0
    fi
    sleep 1
  done
  echo "no ${endpoints[0]} from networkd within $limit s, peer: $(peers | paste -sd' ') (saved: ${endpoints[$i]}); left as is"
}

# one run at a time per tunnel: restore and check both move the peer
exec 9>"$state/lock"

case $mode in
restore)
  # check holds the lock for at most one pass over the relays
  if ! flock -w 150 9; then
    echo "a check run still holds the lock after 150 s; restore skipped" >&2
    exit 0
  fi
  restore
  exit 0
  ;;
check) flock 9 ;;
*)
  echo "unknown mode $mode" >&2
  exit 2
  ;;
esac

current="" handshake=0
# On the fallback, a networkd reconfigure may have put the tunnel's routes
# back meanwhile: out again at once (the users stay on the fallback until
# a relay answers, below).
if in_fallback; then
  fallback_on || true
fi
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
if [ "$handshake" -ne 0 ] && [ "$age" -lt "$max_age" ]; then
  save_relay "$current"
  set_dead "$current" clear
  leave_fallback
  restart_after_exit_change
  exit 0
fi
[ -z "$current" ] || set_dead "$current" mark

# Candidates in list order from the one after the current, without it;
# the saved relay first among the fresh ones.
cur=$(index_of "$current") || cur=-1
first=-1
if [ -s "$saved" ]; then
  first=$(index_of "$(<"$saved")") || first=-1
fi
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
  elif [ "$i" -eq "$first" ]; then
    fresh=("$i" "${fresh[@]}")
  else
    fresh+=("$i")
  fi
done
order=("${fresh[@]}" "${stale[@]}" "${shared[@]}")

# No relay answered (or none to try): the users go to the fallback tunnel,
# restarted there once (the exit changed); a run already on it changes
# nothing for them.
no_relay() {
  if [ -n "$table" ]; then
    if fallback_on; then
      if [ -n "$restart_units" ]; then
        # shellcheck disable=SC2086 # word splitting intended: one unit per word
        write_pending $restart_units
      fi
      restart_after_exit_change
    fi
  elif [ -s "$pending" ]; then
    echo "no relay answered; restart pending: $(paste -sd' ' "$pending")"
  fi
}

if ((${#order[@]} == 0)); then
  echo "no other relay to try" >&2
  no_relay
  exit 0
fi

echo "no recent handshake with ${current:-any peer}; trying ${#order[@]} relays (${#stale[@]} recently dead for this key, ${#shared[@]} in use by another tunnel, tried last)"
# On the fallback the users' exit changes only when a relay answers
# (leave_fallback marks the restarts then). A unit already pending (an
# earlier run's restart that failed) stays pending.
if ! in_fallback; then
  add_pending < <(relay_units)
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
      leave_fallback
      restart_after_exit_change
      exit 0
    fi
    sleep 1
  done
  echo "${endpoints[$i]} did not answer within $wait_s s"
  set_dead "${keys[$i]}" mark
done
no_relay
