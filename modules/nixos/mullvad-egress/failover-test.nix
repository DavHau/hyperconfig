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
      latest-handshakes) awk '{ printf "%s\t%s\n", $1, $2 }' "$d/peers" ;;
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
        echo "$k $hs $e" >>"$d/peers"
        echo "set $iface $e" >>"$FAKE_WG/log"
      done
      ;;
    esac
  '';
  fakeSystemctl = pkgs.writeShellScript "systemctl" ''echo "systemctl $*" >>"$FAKE_WG/log"'';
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

    touch $out
  ''
