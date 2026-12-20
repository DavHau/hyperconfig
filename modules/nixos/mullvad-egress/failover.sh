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
#
# Data path (FAILOVER_PROBE4/FAILOVER_PROBE6: space-separated URLs, empty
# = that family unchecked; IPv6 only while the tunnel has a global IPv6
# address): a handshake proves only the key exchange. ProtonVPN servers
# that handshake and forward IPv4 but blackhole every IPv6 packet exist
# (MY#10, 2026-12-20: Jackett's IPv6-first connects hung for 100 s), so
# every run fetches the URLs as root through the tunnel (bound to IFACE;
# ./egress.nix routes root's packets bound to it through its probe table,
# which keeps its default routes while the users are on the fallback). A
# family passes when any URL answers (any HTTP status), retried for
# FAILOVER_PROBE_BUDGET (15 s, at least two passes over the list): one
# target, one lost packet or a server still warming up after the
# switch (probe_family) never fails it. The
# relay's grade: 2 both families, 1 one of them, 0 none.
# - A search after a dead handshake (above) accepts the first relay with
#   grade 2. A relay that answers with less is marked `degraded` (grade 1,
#   FAILOVER_DEGRADED_TTL, 6 h) or dead (grade 0) and the search goes on;
#   none with grade 2: the best answering one (first in order) is taken,
#   with a warning, even one with grade 0 (never worse than a handshake
#   check; if it does not answer again, the next best that answered). Relays marked degraded and those in FAILOVER_V4ONLY (keys
#   known to pass no IPv6) come after the fresh ones.
# - The current relay answering with grade < 2 on FAILOVER_DEGRADED_RUNS
#   (2) runs in a row: an upgrade search over the relays not degraded,
#   v4-only or another tunnel's (the recently dead last). A relay with grade 2 is
#   taken; else the best one better than the current; else back to the
#   current relay, and the next upgrade search waits FAILOVER_BACKOFF
#   (1 h), doubled after each fruitless one up to FAILOVER_BACKOFF_MAX
#   (8 h); at least FAILOVER_BACKOFF after an upgrade. Each search moves
#   the users' exit through the candidates, cutting their connections:
#   hence the spacing. A data-path failure never moves
#   the users onto the fallback (only a dead handshake does), and an
#   upgrade search that ends back on the current relay restarts nothing
#   (same exit).
# While a search moves the peer, `searching` in the state directory holds
# its start time: ./portforward.sh skips its rounds then, so a port unit
# restarts once, on the port of the relay the search ends on.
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
probe4=${FAILOVER_PROBE4:-}
probe6=${FAILOVER_PROBE6:-}
probe_table=${FAILOVER_PROBE_TABLE:-}
# seconds a family keeps being retried before it fails (probe_family)
probe_budget=${FAILOVER_PROBE_BUDGET:-15}
[[ $probe_budget =~ ^[0-9]+$ ]] && [ "$probe_budget" -ge 2 ] || probe_budget=15
# (base 10: a leading zero must not read as octal in $((...)))
probe_budget=$((10#$probe_budget))
# of RESTART_UNITS, the tunnel's resolver(s): restarted after a search
# that moved the peer and came back (unbound marks a dead upstream down)
resolver_units=${FAILOVER_RESOLVER_UNITS:-}
v4only=" ${FAILOVER_V4ONLY:-} "
# "<pubkey> <epoch>" per relay that answered with grade 1
degraded="$state/degraded"
degraded_ttl=${FAILOVER_DEGRADED_TTL:-21600}
degraded_runs=${FAILOVER_DEGRADED_RUNS:-2}
# "<pubkey> <grade> <runs in a row>" of the current relay
gradefile="$state/grade"
# "<epoch of the next upgrade search> <backoff seconds>"
upgradefile="$state/upgrade"
backoff_min=${FAILOVER_BACKOFF:-3600}
backoff_max=${FAILOVER_BACKOFF_MAX:-28800}
searching="$state/searching"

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

# in_marks FILE TTL KEY: KEY marked in FILE within TTL seconds
in_marks() {
  [ -s "$1" ] || return 1
  awk -v k="$3" -v min=$(($(date +%s) - $2)) 'NF == 2 && $1 == k && $2 + 0 > min { f = 1 } END { exit !f }' "$1"
}

# set_mark FILE TTL KEY mark|clear; expired entries drop out on the way.
set_mark() {
  local min
  min=$(($(date +%s) - $2))
  [ "$4" = mark ] || in_marks "$1" "$2" "$3" || return 0
  {
    if [ -s "$1" ]; then
      awk -v k="$3" -v min="$min" 'NF == 2 && $1 != k && $2 + 0 > min' "$1"
    fi
    if [ "$4" = mark ]; then
      echo "$3 $(date +%s)"
    fi
  } >"$1.tmp"
  mv "$1.tmp" "$1"
}

is_dead() { in_marks "$dead" "$dead_ttl" "$1"; }
set_dead() { set_mark "$dead" "$dead_ttl" "$1" "$2"; }
is_degraded() { in_marks "$degraded" "$degraded_ttl" "$1"; }
set_degraded() { set_mark "$degraded" "$degraded_ttl" "$1" "$2"; }
is_v4only() { [[ $v4only == *" $1 "* ]]; }
probing() { [ -n "$probe4$probe6" ]; }

has_v6() {
  # (captured, not `| grep -q`: pipefail and an early-exiting grep)
  [[ $(ip -6 addr show dev "$iface" scope global 2>/dev/null || true) == *inet6* ]]
}

# probe_family 4|6 URL...: any URL answers through the tunnel. Passes over
# the list, a second apart, until one answers; a family fails only after
# at least two passes AND FAILOVER_PROBE_BUDGET (15) seconds, so no early
# failure alone fails it. Right after a new handshake ProtonVPN servers
# accept TCP but close every TLS session before the ServerHello for ~4 s
# (som, 2026-12-20, tcpdump: SYN-ACK as fast as later, server FIN ~0.3 s
# after the ClientHello, 4-6 curls in a row, then steady): two quick
# passes there called SG#69, SG#100 and PH#1 "no IPv4" 4 s after the
# switch. (A TCP connect alone is no pass: the server may accept it
# itself, before its upstream works.) A dead family that times out costs
# about as much as before (two passes of timeouts already outlast the
# budget); one refused at once now costs the budget instead of ~2 s.
probe_family() {
  local fam=$1 u pass deadline
  shift
  deadline=$((SECONDS + probe_budget))
  for ((pass = 1; ; pass++)); do
    for u in "$@"; do
      # -k: the path is the question, not the certificate (a wrong
      # clock at boot must not fail every relay)
      if curl -ksS -o /dev/null "-$fam" --interface "$iface" --connect-timeout 3 --max-time 4 -- "$u" 2>/dev/null; then
        return 0
      fi
    done
    # (the pass count only bounds a clock that stands still)
    if [ "$pass" -ge "$probe_budget" ] || { [ "$pass" -ge 2 ] && [ "$SECONDS" -ge "$deadline" ]; }; then
      return 1
    fi
    sleep 1
  done
}

# Sets `grade` (0-2) and `missing` (the failed families) of the current
# peer; grade 2 without probes.
probe_grade() {
  local ok4=1 ok6=1
  # the probe table's routes (networkd's own; put back if lost, so a lost
  # route never reads as every relay failing)
  if [ -n "$probe_table" ]; then
    ip -4 route replace default dev "$iface" table "$probe_table" proto static scope link ||
      echo "<4>cannot put the IPv4 default route of probe table $probe_table back; probes may fail"
    if has_v6; then
      ip -6 route replace default dev "$iface" table "$probe_table" proto static metric 1024 ||
        echo "<4>cannot put the IPv6 default route of probe table $probe_table back; probes may fail"
    fi
  fi
  if [ -n "$probe4" ]; then
    # shellcheck disable=SC2086 # one URL per word
    probe_family 4 $probe4 || ok4=0
  fi
  if [ -n "$probe6" ] && has_v6; then
    # shellcheck disable=SC2086 # one URL per word
    probe_family 6 $probe6 || ok6=0
  fi
  grade=$((ok4 + ok6))
  missing=""
  [ "$ok4" = 1 ] || missing="IPv4"
  [ "$ok6" = 1 ] || missing="${missing:+$missing and }IPv6"
}

# Marks KEY after a probe that gave `grade` below 2.
mark_grade() {
  if [ "$grade" -ge 1 ]; then
    set_degraded "$1" mark
  else
    set_dead "$1" mark
  fi
}

# Runs in a row the current relay KEY passed less than both families
# (any grade below 2, so a relay flickering between 0 and 1 counts on):
# prints them.
count_grade() {
  local k _g n
  read -r k _g n 2>/dev/null <"$gradefile" || true
  if [ "${k:-}" = "$1" ] && [[ ${n:-} =~ ^[0-9]+$ ]]; then
    n=$((n + 1))
  else
    n=1
  fi
  echo "$1 $2 $n" >"$gradefile.tmp"
  mv "$gradefile.tmp" "$gradefile"
  echo "$n"
}

upgrade_due() {
  local next b
  read -r next b 2>/dev/null <"$upgradefile" || true
  [[ ${next:-} =~ ^[0-9]+$ ]] || return 0
  [ "$(date +%s)" -ge "$next" ]
}

# After a fruitless upgrade search: the next one waits, doubled each time.
upgrade_backoff() {
  local next b
  read -r next b 2>/dev/null <"$upgradefile" || true
  if [[ ${b:-} =~ ^[0-9]+$ ]] && [ "$b" -ge "$backoff_min" ]; then
    b=$((b * 2))
  else
    b=$backoff_min
  fi
  [ "$b" -le "$backoff_max" ] || b=$backoff_max
  echo "$(($(date +%s) + b)) $b" >"$upgradefile.tmp"
  mv "$upgradefile.tmp" "$upgradefile"
  echo "$b"
}

# A search ended on a relay passing both families: its bookkeeping starts
# over. After an upgrade search (`hold`) the next one still waits
# FAILOVER_BACKOFF: at most one move for the data path's sake per
# backoff, however often relays degrade. (A search after a dead
# handshake was forced; it holds nothing back.)
grade_ok() {
  set_degraded "$1" clear
  rm -f "$gradefile"
  if [ "${2:-}" = hold ]; then
    echo "$(($(date +%s) + backoff_min)) 0" >"$upgradefile.tmp"
    mv "$upgradefile.tmp" "$upgradefile"
  else
    rm -f "$upgradefile"
  fi
}

# waits up to FAILOVER_WAIT for KEY's handshake
wait_answer() {
  local n
  for ((n = 0; n < wait_s; n++)); do
    answered "$1" && return 0
    sleep 1
  done
  return 1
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
  # check holds the lock for at most one search over the relays (with
  # the data-path probes up to ~8 min)
  if ! flock -w 600 9; then
    echo "a check run still holds the lock after 600 s; restore skipped" >&2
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


# No search runs (this run holds the lock): a pause of the port forwarder
# left by a killed run ends here.
rm -f "$searching"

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
  wait_answer "$current" || true
  read -r current handshake < <(wg show "$iface" latest-handshakes) || true
fi

# try_relays INDEX...: moves the peer through the relays in turn. The
# first that answers and passes the data path (grade 2; without probes:
# the first that answers) ends it. Sets `found` (index, -1: none
# answered) and `found_grade`: that one, else the best that answered
# (the first of equal grades), its failed families in `found_missing`.
# A relay left with grade < 2 is marked (degraded, or dead with none).
try_relays() {
  local i
  found=-1 found_grade=-1 found_missing=""
  # every relay that answered below grade 2: "<grade> <index>", for a
  # relay to fall back on (best first) if the best does not answer again
  answering=()
  date +%s >"$searching"
  for i in "$@"; do
    echo "switching to ${endpoints[$i]}"
    switch_to "$i"
    if ! wait_answer "${keys[$i]}"; then
      echo "${endpoints[$i]} did not answer within $wait_s s"
      set_dead "${keys[$i]}" mark
      continue
    fi
    set_dead "${keys[$i]}" clear
    if ! probing; then
      echo "${endpoints[$i]} answered"
      found=$i found_grade=2
      return 0
    fi
    probe_grade
    if [ "$grade" -eq 2 ]; then
      echo "${endpoints[$i]} answered and passes the data-path check"
      found=$i found_grade=2
      return 0
    fi
    echo "<4>${endpoints[$i]} answered but passes no $missing through the tunnel"
    mark_grade "${keys[$i]}"
    answering+=("$grade $i")
    if [ "$grade" -gt "$found_grade" ]; then
      found=$i found_grade=$grade found_missing=$missing
    fi
  done
}

# settle_on INDEX: the peer (back) on that relay; true once it answers
settle_on() {
  if ! peers | grep -xF -- "${keys[$1]}" >/dev/null; then
    echo "back to ${endpoints[$1]}"
    switch_to "$1"
  fi
  wait_answer "${keys[$1]}"
}

# After a search ended on relay INDEX: its data-path bookkeeping (`hold`:
# an upgrade search, grade_ok). Below grade 2 the next upgrade search
# waits (this one just tried the others).
settled() {
  local b
  probing || return 0
  if [ "$found_grade" -eq 2 ]; then
    grade_ok "${keys[$1]}" "${2:-}"
  else
    echo "${keys[$1]} $found_grade 1" >"$gradefile"
    b=$(upgrade_backoff)
    echo "<4>no relay passes the data-path check; on ${endpoints[$1]} (no $found_missing), next search for a better one in $b s"
  fi
}

# The current relay answers: does data pass both ways? If not, on
# FAILOVER_DEGRADED_RUNS runs in a row, an upgrade search (header).
check_data_path() {
  local runs cur_i cur_grade up=() i k o taken next b name
  probe_grade
  if [ "$grade" -eq 2 ]; then
    # (the upgrade backoff stays: a relay passing on and off does not
    # start a search every few runs)
    set_degraded "$current" clear
    rm -f "$gradefile"
    return 0
  fi
  runs=$(count_grade "$current" "$grade")
  cur_i=$(index_of "$current") || cur_i=-1
  name=$current
  [ "$cur_i" -lt 0 ] || name=${endpoints[$cur_i]}
  echo "<4>$name answers but passes no $missing through the tunnel ($runs run(s) in a row)"
  [ "$runs" -ge "$degraded_runs" ] || return 0
  set_degraded "$current" mark
  if ! upgrade_due; then
    read -r next b 2>/dev/null <"$upgradefile" || true
    echo "next search for a better relay in $((next - $(date +%s))) s"
    return 0
  fi
  if [ "$cur_i" -lt 0 ]; then
    echo "the current relay is not listed; no search"
    return 0
  fi
  cur_grade=$grade
  taken=" "
  for o in $other_ifaces; do
    taken+="$(wg show "$o" peers 2>/dev/null | paste -sd' ' || true) "
  done
  # not degraded, v4-only or another tunnel's; the recently dead last
  local late=()
  for ((n = 1; n < ${#keys[@]}; n++)); do
    i=$(((cur_i + n) % ${#keys[@]}))
    k=${keys[$i]}
    if [[ $taken == *" $k "* ]] || is_degraded "$k" || is_v4only "$k"; then
      continue
    elif is_dead "$k"; then
      late+=("$i")
    else
      up+=("$i")
    fi
  done
  up+=("${late[@]}")
  if ((${#up[@]} == 0)); then
    b=$(upgrade_backoff)
    echo "<4>no other relay to try; staying on ${endpoints[$cur_i]}, next search in $b s"
    return 0
  fi
  echo "searching a relay that passes the data-path check (${#up[@]} candidates)"
  try_relays "${up[@]}"
  if [ "$found" -ge 0 ] && [ "$found_grade" -gt "$cur_grade" ] && settle_on "$found"; then
    echo "moved to ${endpoints[$found]}"
    save_relay "${keys[$found]}"
    add_pending < <(relay_units)
    settled "$found" hold
    return 0
  fi
  # same exit as before: nothing to restart but the resolver, which may
  # have marked its upstream down while the peer was elsewhere
  if [ -n "$resolver_units" ]; then
    # shellcheck disable=SC2086 # one unit per word
    printf '%s\n' $resolver_units | add_pending
  fi
  if ! settle_on "$cur_i"; then
    echo "<3>${endpoints[$cur_i]} did not answer again after the search; the next run moves on"
  fi
  b=$(upgrade_backoff)
  echo "<4>no relay better than ${endpoints[$cur_i]}; back on it, next search in $b s"
}

age=$(($(date +%s) - handshake))
if [ "$handshake" -ne 0 ] && [ "$age" -lt "$max_age" ]; then
  save_relay "$current"
  set_dead "$current" clear
  leave_fallback
  if probing; then
    check_data_path
  fi
  rm -f "$searching"
  restart_after_exit_change
  exit 0
fi
[ -z "$current" ] || set_dead "$current" mark

# Candidates in list order from the one after the current, without it;
# the saved relay first among the fresh ones; then those known or seen to
# pass only part of the data path (weak), the recently dead, another
# tunnel's.
cur=$(index_of "$current") || cur=-1
first=-1
if [ -s "$saved" ]; then
  first=$(index_of "$(<"$saved")") || first=-1
fi
taken=" "
for o in $other_ifaces; do
  taken+="$(wg show "$o" peers 2>/dev/null | paste -sd' ' || true) "
done
fresh=() weak=() stale=() shared=()
for ((n = 1; n <= ${#keys[@]}; n++)); do
  i=$(((cur + n) % ${#keys[@]}))
  [ "$i" -ne "$cur" ] || continue
  if [[ $taken == *" ${keys[$i]} "* ]]; then
    shared+=("$i")
  elif is_dead "${keys[$i]}"; then
    stale+=("$i")
  elif is_degraded "${keys[$i]}" || is_v4only "${keys[$i]}"; then
    weak+=("$i")
  elif [ "$i" -eq "$first" ]; then
    fresh=("$i" "${fresh[@]}")
  else
    fresh+=("$i")
  fi
done
order=("${fresh[@]}" "${weak[@]}" "${stale[@]}" "${shared[@]}")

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

echo "no recent handshake with ${current:-any peer}; trying ${#order[@]} relays (${#weak[@]} passing only part of the data path, ${#stale[@]} recently dead for this key, ${#shared[@]} in use by another tunnel, tried last)"
# On the fallback the users' exit changes only when a relay answers
# (leave_fallback marks the restarts then). A unit already pending (an
# earlier run's restart that failed) stays pending.
if ! in_fallback; then
  add_pending < <(relay_units)
fi

# Restart only once the new relay answers: a unit restarted into a dead
# tunnel fails its startup lookups just the same. Setting the keepalive
# sends one at once, which starts the handshake (retried every 5 s).
try_relays "${order[@]}"
# none passes the data path: the best that answered (never worse than a
# handshake check); if it does not answer again, the next best of those
# that answered in this run
if [ "$found" -ge 0 ] && [ "$found_grade" -lt 2 ]; then
  found=-1
  while read -r g i; do
    if settle_on "$i"; then
      found=$i found_grade=$g
      break
    fi
    echo "${endpoints[$i]} did not answer again"
  done < <(printf '%s\n' "${answering[@]}" | sort -s -k1,1nr)
fi
if [ "$found" -ge 0 ]; then
  save_relay "${keys[$found]}"
  set_dead "${keys[$found]}" clear
  settled "$found"
  leave_fallback
  rm -f "$searching"
  restart_after_exit_change
  exit 0
fi
rm -f "$searching"
no_relay
