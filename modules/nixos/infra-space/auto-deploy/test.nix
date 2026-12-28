# auto-deploy.sh's reboot guard (can_auto_unlock) with ssh and nix stubbed:
# a machine's own pending reboot (one this run or an earlier one
# scheduled) never blocks it; a Tang server (vit <-> som) with a pending
# reboot does, and so does one that stays unreachable (after retries); a
# Tang server that answers on a later try does not. Each refusal names
# the server and the reason. Also: plan's retries (plan_facts) and the
# release of held Tang peers.
{ pkgs }:
pkgs.runCommand "auto-deploy-unlock-test"
  {
    nativeBuildInputs = [ pkgs.bash pkgs.gnused pkgs.gnugrep pkgs.coreutils ];
    script = ./auto-deploy.sh;
    unlock = ../../restart-needed/can-auto-unlock.sh;
  }
  ''
    set -uo pipefail
    export script unlock
    cat > h.sh <<'EOF'
    eval "$(sed -n '/^unlock_script=/,/^build() {/p' "$script" | sed '$d')"
    unlock_script=$unlock
    nixc=(fakenix); wt=/x
    fakenix() { case "$*" in *tangPeers*) echo "fe80::1%br0" ;; *) echo "$SERVERS" ;; esac; }
    sleep() { :; }
    r() {
      local m=$1 in st; in=$(cat)
      case $in in *findmnt*) echo "yes: ZFS root z/root (encryption root z/root), Tang peer fe80::1%br0 answers"; return 0 ;; esac
      echo x >> "tries-$m"
      st=$(eval echo "\''${PEND_$m:-none}")
      case $st in
        none) return 0 ;;
        pending) echo auto-deploy-reboot.timer; return 3 ;;
        down) echo "ssh: $m.d: Connection timed out" >&2; return 255 ;;
        flaky) [ "$(wc -l < "tries-$m")" -ge 3 ] && return 0; return 255 ;;
      esac
    }
    v=$(can_auto_unlock "$1"); rc=$?; echo "rc=$rc $v"
    EOF
    t() { # want-rc grep-pattern machine env...
      local want=$1 pat=$2 m=$3; shift 3
      rm -f tries-*
      got=$(env "$@" bash h.sh "$m" 2>/dev/null | tail -n 1)
      echo "$got"
      case $got in "rc=$want "*) ;; *) echo "FAIL: want rc=$want"; exit 1 ;; esac
      echo "$got" | grep -q -- "$pat" || { echo "FAIL: no '$pat'"; exit 1; }
    }
    # own pending reboot (som's detached one) never blocks som
    t 0 "^rc=0 yes: ZFS" som SERVERS=vit PEND_som=pending
    # its Tang peer's pending reboot does, both ways
    t 1 "Tang server vit has a reboot pending" som SERVERS=vit PEND_vit=pending
    t 1 "Tang server som has a reboot pending" vit SERVERS=som PEND_som=pending
    # unreachable Tang server: fail closed, after 6 tries, saying so
    t 1 "Tang server vit unreachable over ssh (6 tries" som SERVERS=vit PEND_vit=down
    [ "$(wc -l < tries-vit)" = 6 ] || { echo "FAIL: not 6 tries"; exit 1; }
    # a mesh path that comes back on try 3 is fine
    t 0 "^rc=0 yes:" som SERVERS=vit PEND_vit=flaky
    # no Tang servers (unencrypted machine): nothing to wait for
    t 0 "^rc=0 yes:" nas SERVERS= PEND_nas=pending
    # a held Tang peer is given back at the end (its hold otherwise lasts an
    # hour), unless a detached reboot still needs it
    cat > held.sh <<'EOF'
    eval "$(sed -n '/^cleanup() {/,/^}/p' "$script")"
    vd= claimed= wt= holder=hermes heldf=$PWD/held
    r() { local m=$1; shift; local in; in=$(cat); case $in in *release*) echo "$m $*" >> released ;; esac; }
    printf 'vit\nbam\n' > held
    cleanup
    EOF
    : > released; bash held.sh
    [ "$(tr '\n' ' ' < released)" = "vit hermes bam hermes " ] || { echo "FAIL: held peers not released: $(cat released)"; exit 1; }
    : > released; keep_held=1 bash held.sh
    [ ! -s released ] || { echo "FAIL: released although the reboot still needs it"; exit 1; }
    # plan: a machine that answers on a later try is not offline, and a
    # failed try's partial answer is not shown; one that never answers is
    cat > facts.sh <<'EOF'
    eval "$(sed -n '/^plan_facts() {/,/^}/p' "$script")"
    facts=x
    sleep() { :; }
    r() { cat > /dev/null; echo x >> tries-facts; [ "$(wc -l < tries-facts)" -ge "$OK_AT" ] || { echo partial; return 124; }; echo "current=$1"; }
    plan_facts som || echo offline
    EOF
    f() { rm -f tries-facts; got=$(OK_AT=$1 bash facts.sh); [ "$got" = "$2" ] || { echo "FAIL: plan_facts ok at try $1: '$got', want '$2'"; exit 1; }; }
    f 1 current=som
    f 3 current=som
    f 4 offline
    touch $out
  ''
