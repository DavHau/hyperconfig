# ./failover.sh's decisions without a VM: a fake `wg` keeps each
# interface's peers in files, a relay "answers" when listed as alive, and
# fake `systemctl`/`sleep` log and return at once. Covers the check order
# (saved relay first, recently dead after the fresh ones and expired dead
# marks as fresh, the other tunnel's relay last), garbage in the dead
# file, and restore (back on the saved relay, a saved relay no longer
# listed or recently dead left alone).
{ pkgs }:
let
  fakeWg = pkgs.writeShellScript "wg" ''
    # wg show IFACE peers|latest-handshakes | wg set IFACE (peer K remove | peer K endpoint E ...)...
    d="$FAKE_WG/$2"
    mkdir -p "$d"
    touch "$d/peers"
    case $1 in
    show)
      case $3 in
      peers) cut -d' ' -f1 "$d/peers" ;;
      latest-handshakes)
        if [ -s "$d/slow" ]; then
          n=$(cat "$d/slow")
          if [ "$n" -gt 1 ]; then
            echo $((n - 1)) >"$d/slow"
          else
            rm -f "$d/slow"
            awk -v now="$(date +%s)" '{ $2 = now; print }' "$d/peers" >"$d/peers.tmp"
            mv "$d/peers.tmp" "$d/peers"
          fi
        fi
        awk '{ printf "%s\t%s\n", $1, $2 }' "$d/peers" ;;
      endpoints) awk '{ printf "%s\t%s\n", $1, $3 }' "$d/peers" ;;
      esac
      ;;
    set)
      iface=$2
      shift 2
      while [ $# -gt 0 ]; do
        [ "$1" = peer ] || { echo "fake wg: unexpected $1" >&2; exit 1; }
        k=$2
        shift 2
        if [ "$1" = remove ]; then
          awk -v k="$k" '$1 != k' "$d/peers" >"$d/peers.tmp"
          mv "$d/peers.tmp" "$d/peers"
          shift
          continue
        fi
        e=""
        while [ $# -gt 0 ] && [ "$1" != peer ]; do
          [ "$1" != endpoint ] || e=$2
          shift 2
        done
        hs=0
        if grep -qxF -- "$iface $k" "$FAKE_WG/alive" 2>/dev/null; then hs=$(date +%s); fi
        # a slow relay ("<iface> <key> <polls>" in $FAKE_WG/slow): its
        # handshake shows only after that many `latest-handshakes` polls
        slow=$(awk -v i="$iface" -v k="$k" '$1 == i && $2 == k { print $3 }' "$FAKE_WG/slow" 2>/dev/null)
        if [ -n "$slow" ] && [ "$hs" != 0 ]; then
          hs=0
          echo "$slow" >"$d/slow"
        else
          rm -f "$d/slow"
        fi
        # a relay warming up ("<iface> <key> <n>" in $FAKE_WG/warmup): its
        # first n probes after the switch fail (as Proton's TLS right
        # after a new handshake, som 2026-12-20)
        awk -v i="$iface" -v k="$k" '$1 == i && $2 == k { print $3 }' "$FAKE_WG/warmup" 2>/dev/null >"$d/warmup" || true
        # answers once only: off the alive list after this set
        if grep -qxF -- "$iface $k" "$FAKE_WG/once" 2>/dev/null; then
          grep -vxF -- "$iface $k" "$FAKE_WG/alive" >"$FAKE_WG/alive.tmp" || true
          mv "$FAKE_WG/alive.tmp" "$FAKE_WG/alive"
        fi
        echo "$k $hs $e" >>"$d/peers"
        echo "set $iface $e" >>"$FAKE_WG/log"
      done
      ;;
    esac
  '';
  fakeSystemctl = pkgs.writeShellScript "systemctl" ''echo "systemctl $*" >>"$FAKE_WG/log"'';
  # data path of the current peer: "<iface> <key> <families>" lines in
  # $FAKE_WG/path ("46", "4", "6", "-"); a peer not listed passes both.
  # Logs each probe.
  fakeCurl = pkgs.writeShellScript "curl" ''
    fam="" iface="" url=""
    while [ $# -gt 0 ]; do
      case $1 in
      -4 | -6) fam=''${1#-} ;;
      --interface) iface=$2; shift ;;
      --) url=$2; shift ;;
      esac
      shift
    done
    k=$(cut -d' ' -f1 "$FAKE_WG/$iface/peers" | head -n 1)
    echo "curl -$fam $k" >>"$FAKE_WG/probes"
    # no handshake yet: nothing gets through
    hs=$(cut -d' ' -f2 "$FAKE_WG/$iface/peers" | head -n 1)
    [ "''${hs:-0}" != 0 ] || exit 28
    # warming up: this probe fails (TLS closed by the server: curl 35)
    w=$(cat "$FAKE_WG/$iface/warmup" 2>/dev/null || true)
    if [ -n "$w" ] && [ "$w" -gt 0 ]; then
      echo $((w - 1)) >"$FAKE_WG/$iface/warmup"
      exit 35
    fi
    # a target that never answers, whatever the relay
    [[ $url != *fail* ]] || exit 7
    p=$(awk -v i="$iface" -v k="$k" '$1 == i && $2 == k { print $3 }' "$FAKE_WG/path" 2>/dev/null)
    [ -n "$p" ] || p=46
    [[ $p == *"$fam"* ]]
  '';
  # logs route changes; `ip -6 addr show` reports a global address
  fakeIp = pkgs.writeShellScript "ip" ''
    case "$*" in
    "-6 addr show"*) echo "    inet6 2001:db8::2/128 scope global" ;;
    *) echo "ip $*" >>"$FAKE_WG/log" ;;
    esac
  '';
  fakeSleep = pkgs.writeShellScript "sleep" "true";
in
pkgs.runCommand "mullvad-egress-failover-test"
  {
    nativeBuildInputs = [ pkgs.shellcheck ];
  }
  ''
    shellcheck -s bash ${./failover.sh} ${./register.sh}
    mkdir -p fake
    ln -s ${fakeWg} fake/wg
    ln -s ${fakeSystemctl} fake/systemctl
    ln -s ${fakeIp} fake/ip
    ln -s ${fakeSleep} fake/sleep
    ln -s ${fakeCurl} fake/curl
    export PATH="$PWD/fake:${
      pkgs.lib.makeBinPath [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.util-linux
        pkgs.bash
      ]
    }"
    export FAKE_WG=$PWD/wg STATE_DIRECTORY=$PWD/state RUNTIME_DIRECTORY=$PWD/run FAILOVER_WAIT=2
    A=AAAA B=BBBB C=CCCC D=DDDD
    relays=("$A" a:1 "$B" b:1 "$C" c:1 "$D" d:1)
    reset() {
      rm -rf "$FAKE_WG" "$STATE_DIRECTORY" "$RUNTIME_DIRECTORY"
      mkdir -p "$FAKE_WG/wg0" "$FAKE_WG/wg1" "$STATE_DIRECTORY" "$RUNTIME_DIRECTORY"
      touch "$FAKE_WG/wg0/peers" "$FAKE_WG/wg1/peers" "$FAKE_WG/log" "$FAKE_WG/alive"
    }
    run() { bash -euo pipefail ${./failover.sh} "$1" wg0 "u1.service u2.service" "wg1" "''${relays[@]}" 2>&1 | tee -a "$PWD/out"; }
    expect_sets() {
      local got
      got=$({ grep '^set wg0' "$FAKE_WG/log" || true; } | cut -d' ' -f3 | paste -sd' ')
      [ "$got" = "$1" ] || { echo "FAIL $2: tried '$got', want '$1'"; cat "$FAKE_WG/log"; exit 1; }
      echo "ok: $2"
    }
    now=$(date +%s)

    # 1. A dead; B marked dead 1 h ago (stale), C 4 h ago (expired: fresh),
    #    D is the other tunnel's relay; garbage lines are ignored. Nothing answers.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "$D 1 d:1" >"$FAKE_WG/wg1/peers"
    printf '%s\n' "$B $((now - 3600))" "$C $((now - 14400))" "garbage" "$D notanumber" "$D 1 2" >"$STATE_DIRECTORY/dead"
    run check
    expect_sets "c:1 b:1 d:1" "fresh, then recently dead, then shared; expired TTL counts as fresh"
    grep -q "1 recently dead for this key, 1 in use by another tunnel" out
    ! grep -q garbage "$STATE_DIRECTORY/dead" || { echo "FAIL: garbage kept"; exit 1; }
    ! grep -q notanumber "$STATE_DIRECTORY/dead" || { echo "FAIL: garbage kept"; exit 1; }
    for k in "$A" "$B" "$C" "$D"; do grep -q "^$k " "$STATE_DIRECTORY/dead"; done
    echo "ok: every tried relay marked dead, garbage dropped"
    [ ! -e "$STATE_DIRECTORY/relay" ]
    [ "$(cat "$RUNTIME_DIRECTORY/restart-pending" | paste -sd' ')" = "u1.service u2.service" ]
    echo "ok: restart left pending"

    # 2. The saved relay D comes first among the fresh ones; it answers.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "$D" >"$STATE_DIRECTORY/relay"
    echo "wg0 $D" >"$FAKE_WG/alive"
    run check
    expect_sets "d:1" "saved relay tried first"
    grep -q "systemctl try-restart -- u1.service" "$FAKE_WG/log"
    grep -q "systemctl try-restart -- u2.service" "$FAKE_WG/log"
    [ ! -e "$RUNTIME_DIRECTORY/restart-pending" ]
    echo "ok: units restarted, marker gone"

    # 3. The saved relay is in use by the other tunnel: still last.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "$C 1 c:1" >"$FAKE_WG/wg1/peers"
    echo "$C" >"$STATE_DIRECTORY/relay"
    run check
    expect_sets "b:1 d:1 c:1" "saved relay shared with the other tunnel stays last"

    # 4. A live current relay is saved and left alone.
    reset
    echo "$B $now b:1" >"$FAKE_WG/wg0/peers"
    run check
    expect_sets "" "live relay left alone"
    [ "$(cat "$STATE_DIRECTORY/relay")" = "$B" ]

    # 5. restore: networkd put relays[0] back; the saved C returns.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "$C" >"$STATE_DIRECTORY/relay"
    run restore
    expect_sets "c:1" "restore puts the saved relay back"
    [ "$(cut -d' ' -f1 "$FAKE_WG/wg0/peers")" = "$C" ]

    # 6. restore: the saved relay is no longer listed.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "EEEE" >"$STATE_DIRECTORY/relay"
    run restore
    expect_sets "" "unlisted saved relay left alone"
    grep -q "saved relay EEEE is no longer listed; staying on a:1" out

    # 7. restore: the saved relay is recently dead for this key.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "$C" >"$STATE_DIRECTORY/relay"
    echo "$C $now" >"$STATE_DIRECTORY/dead"
    run restore
    expect_sets "" "recently dead saved relay left alone"
    grep -q "saved relay c:1 recently did not answer this key" out

    # 8. restore: networkd left the saved relay in place (a reload of an
    #    unchanged .netdev): nothing to do.
    reset
    echo "$C $now c:1" >"$FAKE_WG/wg0/peers"
    echo "$C" >"$STATE_DIRECTORY/relay"
    run restore
    expect_sets "" "restore keeps an untouched saved relay"

    # Fallback (FAILOVER_TABLE): no relay answers -> the table's default
    # routes go, the units restart once; again -> no second restart; a
    # relay answers -> routes back, units restart; restore on the fallback
    # removes the routes networkd put back.
    export FAILOVER_TABLE=51832 FAILOVER_FALLBACK=wg-mv
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    run check
    expect_sets "b:1 c:1 d:1" "fallback: every other relay tried first"
    [ -e "$STATE_DIRECTORY/fallback" ]
    grep -q "ip -4 route del default dev wg0 table 51832" "$FAKE_WG/log"
    grep -q "ip -6 route del default dev wg0 table 51832" "$FAKE_WG/log"
    grep -q "moved to wg-mv" out
    [ "$(grep -c 'systemctl try-restart -- u1.service' "$FAKE_WG/log")" = 1 ]
    [ ! -e "$RUNTIME_DIRECTORY/restart-pending" ]
    echo "ok: fallback on, units restarted once"

    : >"$FAKE_WG/log"
    run check
    grep -q "ip -4 route del default dev wg0 table 51832" "$FAKE_WG/log"
    ! grep -q "systemctl try-restart" "$FAKE_WG/log" || { echo "FAIL: restarted again while on the fallback"; cat "$FAKE_WG/log"; exit 1; }
    [ ! -e "$RUNTIME_DIRECTORY/restart-pending" ]
    ! grep -q "route replace" "$FAKE_WG/log"
    echo "ok: still on the fallback, routes removed again, no restart"

    : >"$FAKE_WG/log"
    run restore
    grep -q "ip -4 route del default dev wg0 table 51832" "$FAKE_WG/log"
    [ -e "$STATE_DIRECTORY/fallback" ]
    echo "ok: restore on the fallback removes the routes again"

    : >"$FAKE_WG/log"
    # (the fake answers at `wg set`: the peer left on C stays silent, A answers)
    echo "wg0 $A" >"$FAKE_WG/alive"
    run check
    grep -q "ip -4 route replace default dev wg0 table 51832" "$FAKE_WG/log"
    grep -q "ip -6 route replace default dev wg0 table 51832" "$FAKE_WG/log"
    [ ! -e "$STATE_DIRECTORY/fallback" ]
    grep -q "systemctl try-restart -- u1.service" "$FAKE_WG/log"
    grep -q "systemctl try-restart -- u2.service" "$FAKE_WG/log"
    [ ! -e "$RUNTIME_DIRECTORY/restart-pending" ]
    [ "$(cat "$STATE_DIRECTORY/relay")" = "$A" ]
    echo "ok: a relay answers: off the fallback, units restarted"

    : >"$FAKE_WG/log"
    run check
    ! grep -q "route" "$FAKE_WG/log" || { echo "FAIL: touched routes on a live relay"; cat "$FAKE_WG/log"; exit 1; }
    echo "ok: live relay, nothing touched"

    # FAILOVER_PORT_UNITS (a port-forwarding tunnel, u2 = Webtor): a move
    # onto another relay restarts u1 only (u2 follows its new port via the
    # port forwarder, once); onto the fallback both; back from it u1 only;
    # a u2 restart left pending by an earlier run stays pending.
    export FAILOVER_TABLE=51832 FAILOVER_FALLBACK=wg-mv FAILOVER_PORT_UNITS=u2.service
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "wg0 $B" >"$FAKE_WG/alive"
    run check
    expect_sets "b:1" "port units: next relay answers"
    grep -q "systemctl try-restart -- u1.service" "$FAKE_WG/log"
    ! grep -q "try-restart -- u2.service" "$FAKE_WG/log" || { echo "FAIL: port unit restarted on a relay switch"; cat "$FAKE_WG/log"; exit 1; }
    [ ! -e "$RUNTIME_DIRECTORY/restart-pending" ]
    echo "ok: relay switch leaves the port unit to the port forwarder"

    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    printf '%s\n' u2.service >"$RUNTIME_DIRECTORY/restart-pending"
    echo "wg0 $B" >"$FAKE_WG/alive"
    run check
    [ "$(grep -o 'try-restart -- u[12].service' "$FAKE_WG/log" | paste -sd' ')" = "try-restart -- u1.service try-restart -- u2.service" ] ||
      { echo "FAIL: pending restarts out of RESTART_UNITS order"; cat "$FAKE_WG/log"; exit 1; }
    echo "ok: a pending port-unit restart is kept, in RESTART_UNITS order"

    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    run check
    [ -e "$STATE_DIRECTORY/fallback" ]
    grep -q "try-restart -- u1.service" "$FAKE_WG/log"
    grep -q "try-restart -- u2.service" "$FAKE_WG/log"
    echo "ok: onto the fallback restarts the port unit too"
    : >"$FAKE_WG/log"
    echo "wg0 $A" >"$FAKE_WG/alive"
    run check
    [ ! -e "$STATE_DIRECTORY/fallback" ]
    grep -q "try-restart -- u1.service" "$FAKE_WG/log"
    ! grep -q "try-restart -- u2.service" "$FAKE_WG/log" || { echo "FAIL: port unit restarted back from the fallback"; cat "$FAKE_WG/log"; exit 1; }
    echo "ok: back from the fallback leaves the port unit to the port forwarder"
    unset FAILOVER_PORT_UNITS

    # Without FAILOVER_TABLE nothing touches routes (Mullvad tunnels).
    unset FAILOVER_TABLE FAILOVER_FALLBACK
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    run check
    ! grep -q "^ip " "$FAKE_WG/log"
    [ ! -e "$STATE_DIRECTORY/fallback" ]
    echo "ok: no fallback configured, routes untouched"

    # Data path (FAILOVER_PROBE4/6). The fake curl reads $FAKE_WG/path.
    expect_file() {
      [ "$(cat "$1" 2>/dev/null)" = "$2" ] || { echo "FAIL $3: $1 is '$(cat "$1" 2>/dev/null)', want '$2'"; cat out; exit 1; }
    }
    no_restart() {
      ! grep -q "systemctl try-restart" "$FAKE_WG/log" || { echo "FAIL $1: restarted"; cat "$FAKE_WG/log"; exit 1; }
    }
    reset
    echo "$B $now b:1" >"$FAKE_WG/wg0/peers"
    run check
    [ ! -e "$FAKE_WG/probes" ] || { echo "FAIL: probed without FAILOVER_PROBE4/6"; exit 1; }
    echo "ok: no probe URLs, no probes"

    export FAILOVER_PROBE4="https://p4a/ https://p4b/" FAILOVER_PROBE6="https://p6a/ https://p6b/"
    # (the fake sleep returns at once, so the clock stands still and the
    # pass count bounds a family: 2 passes, as the budget's minimum)
    export FAILOVER_PROBE_BUDGET=2

    # D0. Regression (som 2026-12-20): right after the switch a relay's
    #     handshake comes late and then its first probes fail (Proton
    #     closes TLS for ~4 s after a new handshake). No probe runs before
    #     the handshake, and early failures within the budget do not fail
    #     a family: C (slow, warming up for 3 passes of IPv4) is taken,
    #     not marked degraded or dead.
    reset
    echo "$B 0 b:1" >"$FAKE_WG/wg0/peers"
    echo "$C" >"$STATE_DIRECTORY/relay"
    echo "wg0 $C" >"$FAKE_WG/alive"
    echo "wg0 $C 2" >"$FAKE_WG/slow"
    echo "wg0 $C 6" >"$FAKE_WG/warmup"
    : >out
    FAILOVER_PROBE_BUDGET=15 run check
    expect_sets "c:1" "a slow, warming-up relay is taken"
    expect_file "$STATE_DIRECTORY/relay" "$C" "the warming-up relay is saved"
    grep -q "c:1 answered and passes the data-path check" out
    ! grep -q "^$C " "$STATE_DIRECTORY/degraded" "$STATE_DIRECTORY/dead" 2>/dev/null || { echo "FAIL: warming-up relay marked"; exit 1; }
    [ "$(grep -c "curl -4 $C" "$FAKE_WG/probes")" = 7 ] || { echo "FAIL: want 6 failed + 1 good IPv4 probe"; cat "$FAKE_WG/probes"; exit 1; }
    echo "ok: probes wait for the handshake and ride out the warm-up"
    # the same warm-up with only two quick passes (the old probe): degraded
    reset
    echo "$B 0 b:1" >"$FAKE_WG/wg0/peers"
    echo "$C" >"$STATE_DIRECTORY/relay"
    echo "wg0 $C" >"$FAKE_WG/alive"
    echo "wg0 $C 6" >"$FAKE_WG/warmup"
    : >out
    run check
    grep -q "c:1 answered but passes no IPv4" out || { echo "FAIL: the fixture does not reproduce the bug"; cat out; exit 1; }
    echo "ok: the fixture reproduces the misjudgement with two quick passes"

    # D1. The current relay is dead; B answers but drops IPv6 (MY#10's
    #     shape), C passes both: the search goes on to C.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    printf '%s\n' "wg0 $B" "wg0 $C" >"$FAKE_WG/alive"
    echo "wg0 $B 4" >"$FAKE_WG/path"
    : >out
    run check
    expect_sets "b:1 c:1" "a relay that drops IPv6 is passed over"
    expect_file "$STATE_DIRECTORY/relay" "$C" "the relay passing both is saved"
    grep -q "^$B " "$STATE_DIRECTORY/degraded" || { echo "FAIL: B not marked degraded"; exit 1; }
    grep -q "b:1 answered but passes no IPv6" out
    [ "$(grep -c 'try-restart -- u1.service' "$FAKE_WG/log")" = 1 ]
    [ ! -e "$STATE_DIRECTORY/searching" ]
    echo "ok: moved on past the IPv6-less relay, restarted once"

    # D2. Every relay that answers drops IPv6: the best (first) one is
    #     kept, with a warning and a backoff before the next search.
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    printf '%s\n' "wg0 $B" "wg0 $C" "wg0 $D" >"$FAKE_WG/alive"
    printf '%s\n' "wg0 $B 4" "wg0 $C 4" "wg0 $D 4" >"$FAKE_WG/path"
    : >out
    run check
    expect_sets "b:1 c:1 d:1 b:1" "all IPv4-only: back on the first that answered"
    expect_file "$STATE_DIRECTORY/relay" "$B" "best IPv4-only relay saved"
    grep -q "no relay passes the data-path check; on b:1 (no IPv6), next search for a better one in 3600 s" out
    [ "$(cut -d' ' -f2 "$STATE_DIRECTORY/upgrade")" = 3600 ]
    [ "$(grep -c 'try-restart -- u1.service' "$FAKE_WG/log")" = 1 ]
    echo "ok: all IPv4-only keeps the best one with a warning"

    # D3. ... and does not flap: the next runs stay (backoff).
    : >"$FAKE_WG/log"
    : >out
    run check
    run check
    expect_sets "" "IPv4-only relay kept while the backoff runs"
    no_restart "IPv4-only relay kept"
    grep -q "next search for a better relay in" out
    echo "ok: no flapping while backing off"

    # D4. The current relay loses IPv6 while answering: one run is not
    #     enough (hysteresis), the second searches and B passes both.
    reset
    echo "$A $now a:1" >"$FAKE_WG/wg0/peers"
    echo "wg0 $B" >"$FAKE_WG/alive"
    echo "wg0 $A 4" >"$FAKE_WG/path"
    : >out
    run check
    expect_sets "" "one degraded run: no search yet"
    no_restart "one degraded run"
    expect_file "$STATE_DIRECTORY/grade" "$A 1 1" "degraded run counted"
    run check
    expect_sets "b:1" "second degraded run: upgrade search finds B"
    expect_file "$STATE_DIRECTORY/relay" "$B" "upgraded relay saved"
    grep -q "systemctl try-restart -- u1.service" "$FAKE_WG/log"
    grep -q "^$A " "$STATE_DIRECTORY/degraded"
    # the next upgrade search waits the base backoff (one move per hour)
    [ "$(cut -d' ' -f1 "$STATE_DIRECTORY/upgrade")" -gt "$now" ]
    : >"$FAKE_WG/log"
    run check
    expect_sets "" "upgraded relay left alone"
    no_restart "upgraded relay left alone"
    echo "ok: hysteresis, then an upgrade to a relay passing both"

    # D5. Upgrade search that finds nothing better: back on the current
    #     relay, no restart, no fallback; the backoff doubles; the users
    #     never leave for the fallback over the data path.
    export FAILOVER_TABLE=51832 FAILOVER_FALLBACK=wg-mv
    reset
    echo "$A $now a:1" >"$FAKE_WG/wg0/peers"
    printf '%s\n' "wg0 $A" "wg0 $B" "wg0 $C" "wg0 $D" >"$FAKE_WG/alive"
    printf '%s\n' "wg0 $A 4" "wg0 $B 4" "wg0 $C 4" "wg0 $D 4" >"$FAKE_WG/path"
    echo "$A 1 1" >"$STATE_DIRECTORY/grade"
    : >out
    run check
    expect_sets "b:1 c:1 d:1 a:1" "fruitless upgrade search returns to the current relay"
    no_restart "fruitless upgrade search"
    ! grep -q "route del" "$FAKE_WG/log" || { echo "FAIL: fallback for a data-path problem"; exit 1; }
    [ "$(cut -d' ' -f2 "$STATE_DIRECTORY/upgrade")" = 3600 ]
    : >"$FAKE_WG/log"
    run check
    expect_sets "" "no second search within the backoff"
    # the backoff ran out: the others are marked degraded now, nothing to try
    echo "1 3600" >"$STATE_DIRECTORY/upgrade"
    run check
    expect_sets "" "degraded relays not retried by an upgrade search"
    [ "$(cut -d' ' -f2 "$STATE_DIRECTORY/upgrade")" = 7200 ]
    echo "8 28800" >"$STATE_DIRECTORY/upgrade"
    run check
    [ "$(cut -d' ' -f2 "$STATE_DIRECTORY/upgrade")" = 28800 ]
    no_restart "backoff"
    [ ! -e "$STATE_DIRECTORY/fallback" ]
    # with a resolver among the units: a search that moved the peer and
    # came back restarts only the resolver (it may have marked its
    # upstream down), never the exit-bound units
    export FAILOVER_RESOLVER_UNITS=u1.service
    rm -f "$STATE_DIRECTORY/degraded" "$STATE_DIRECTORY/dead"
    echo "1 3600" >"$STATE_DIRECTORY/upgrade"
    : >"$FAKE_WG/log"
    run check
    [ "$(grep -o 'try-restart -- u[12].service' "$FAKE_WG/log" | paste -sd' ')" = "try-restart -- u1.service" ] ||
      { echo "FAIL: fruitless search with a resolver: want only u1 restarted"; cat "$FAKE_WG/log"; exit 1; }
    unset FAILOVER_RESOLVER_UNITS
    echo "ok: fruitless searches back off (1 h, 2 h, capped at 8 h), no restart, no fallback"
    unset FAILOVER_TABLE FAILOVER_FALLBACK

    # D6. FAILOVER_V4ONLY: a relay measured without IPv6 comes after the
    #     others, even though it is next in the list.
    export FAILOVER_V4ONLY="$B"
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    printf '%s\n' "wg0 $B" "wg0 $C" >"$FAKE_WG/alive"
    run check
    expect_sets "c:1" "v4-only relay tried after the others"
    unset FAILOVER_V4ONLY

    # D7. Relays that answer but pass nothing at all: still better than
    #     the fallback (never worse than a handshake check).
    export FAILOVER_TABLE=51832 FAILOVER_FALLBACK=wg-mv
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    echo "wg0 $B" >"$FAKE_WG/alive"
    echo "wg0 $B -" >"$FAKE_WG/path"
    run check
    expect_sets "b:1 c:1 d:1 b:1" "nothing passes: the relay that answered"
    expect_file "$STATE_DIRECTORY/relay" "$B" "answering relay kept"
    [ ! -e "$STATE_DIRECTORY/fallback" ]
    ! grep -q "^$B " "$STATE_DIRECTORY/dead" || { echo "FAIL: kept relay marked dead"; exit 1; }
    echo "ok: a relay that answers beats the fallback"

    # D7b. The best answering relay does not answer again: the next best
    #      that answered in this run, not the fallback. (fake wg: a key in
    #      $FAKE_WG/once answers only at its first `wg set`)
    reset
    echo "$A 0 a:1" >"$FAKE_WG/wg0/peers"
    printf '%s\n' "wg0 $B" "wg0 $C" >"$FAKE_WG/alive"
    printf '%s\n' "wg0 $B 4" "wg0 $C -" >"$FAKE_WG/path"
    echo "wg0 $B" >"$FAKE_WG/once"
    run check
    expect_sets "b:1 c:1 d:1 b:1 c:1" "best does not answer again: the next answering one"
    expect_file "$STATE_DIRECTORY/relay" "$C" "next answering relay kept"
    [ ! -e "$STATE_DIRECTORY/fallback" ]
    echo "ok: the next answering relay, not the fallback"
    unset FAILOVER_TABLE FAILOVER_FALLBACK

    # D8. One target that never answers fails no family; all of them do.
    export FAILOVER_PROBE6="https://fail/ https://p6b/"
    reset
    echo "$A $now a:1" >"$FAKE_WG/wg0/peers"
    run check
    grep -q "curl -6 $A" "$FAKE_WG/probes"
    [ ! -e "$STATE_DIRECTORY/grade" ]
    echo "ok: one dead target does not fail IPv6"
    export FAILOVER_PROBE6="https://fail1/ https://fail2/"
    : >"$FAKE_WG/probes"
    run check
    expect_file "$STATE_DIRECTORY/grade" "$A 1 1" "every IPv6 target dead: degraded"
    [ "$(grep -c "curl -6 $A" "$FAKE_WG/probes")" = 4 ]
    echo "ok: every IPv6 target dead degrades, after two passes over the list"

    touch $out
  ''
