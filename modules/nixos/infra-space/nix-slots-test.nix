# ./nix-slots.nix with a stub nix and 3 places, no VM: 5 parallel `nix
# eval` (each holds ~1 s) never run more than 2 at once (one place is left
# for deploys) and all finish, first come, first served; a deploy's run
# (NIX_SLOT_DEPLOY=1) starts at once behind a line of waiting agents, also
# when a script holds every file it can find in the directory with a flock
# of its own (2026-12-28: the deploys' slot file, for an hour); a killed
# waiter leaves the line; one says it waits, and after a while who holds
# the places; `nix copy` passes while every place is taken; a nested nix
# under a held place passes; global options before the subcommand don't
# hide it; a heavy nix that leaves a background child behind frees its place
# at once; nix's exit code passes through; a SIGTERM to the wrapper ends nix
# and frees the place; a running nix alone raises its oom_score_adj, and one
# that is killed is reported as killed;
# nix-store (a link to the multi-call nix) runs the real nix under its own
# name. nix-slot: a sequence waits once and keeps one place, its runs one
# at a time; past its limit others get their turn and it waits in line
# again; killed, it frees the place; inside a deploy's, no nix call waits.
# Memory: an agent's run waits for room below the container's limit, says
# so, and starts after a while all the same; a deploy's never waits for it.
# The host: a run beside another waits for room there, the evictable ZFS
# cache counted in, not for ever, and alone never.
# Turns: one run of another owner goes between ten of one; dead tickets
# delay nobody and are removed, living ones stay; --help and an expression
# that loads nothing don't wait.
# Repairs (--repair, NIX_SLOT_REPAIR) start at once, whatever runs, waits or
# fills the memory, also when the journal hangs, and so does a deploy in one;
# without a reason they don't. So does who has the secrets store's lock.
#
# Nothing here depends on how fast the builder is: a `long` run lasts until
# `go NAME`, so what must not wait for it is given 60 s, and what must wait
# can only fail by running.
{ pkgs }:
let
  # until_ CONDITION: 60 s for it; started CALL; go NAME...: ends long runs
  helpers = [
    (pkgs.writeShellScriptBin "until_" ''exec timeout 60 ${pkgs.runtimeShell} -c "until $1; do sleep 0.05; done"'')
    (pkgs.writeShellScriptBin "started" ''exec until_ "grep -qx '$1' $CALLS"'')
    (pkgs.writeShellScriptBin "go" ''for n in "$@"; do : > "/build/go/$n"; done'')
  ];
  # Records how many stub runs are live at its start; `hold` lasts 1 s,
  # `long` until its go.
  stub = (pkgs.writeShellScriptBin "nix" ''
    # nix's multi-call links (nix-store -> nix): which name ran it
    [ "''${0##*/}" = nix ] || { echo "argv0 ''${0##*/}"; exit 0; }
    touch "$RUN/$$"
    ls "$RUN" | wc -l >> "$LOG"
    echo "$*" >> "$CALLS"
    echo $$ > "$PIDS/$*"
    cat /proc/self/oom_score_adj > "$ADJ/$*"
    case "$*" in
      *long*) until [ -e "/build/go/''${!#}" ]; do sleep 0.05; done ;;
      *hold*) sleep 1 ;;
      # like nix starting an ssh ControlMaster that outlives it
      *spawn*) sleep 600 >/dev/null 2>&1 & ;;
      *rc7*) rm "$RUN/$$"; exit 7 ;;
    esac
    rm "$RUN/$$"
  '').overrideAttrs (old: {
    buildCommand = old.buildCommand + "ln -s nix $out/bin/nix-store\n";
  });
  nixSlots = import ./nix-slots.nix {
    inherit pkgs;
    nix = stub;
    slotDir = "/build/slots";
    maxAgent = 600;
    oomAdj = 1000;
    # a journal that hangs
    logger = pkgs.writeShellScript "logger" ''echo "$*" >> /build/journal; exec sleep 600'';
    hostGiB = 0;
  };
  # the same line with a memory limit: 34 GiB, 12 for a run
  memSlots = tightMax: import ./nix-slots.nix {
    inherit pkgs;
    nix = stub;
    slotDir = "/build/slots";
    limitGiB = 34;
    inherit tightMax;
    memStat = "/build/memory.stat";
    hostGiB = 0;
  };
  # and with a host that needs 9 GiB for a run beside another
  hostSlots = tightMax: import ./nix-slots.nix {
    inherit pkgs;
    nix = stub;
    slotDir = "/build/slots";
    inherit tightMax;
    memInfo = "/build/meminfo";
    arcStats = "/build/arcstats";
  };
  # both limits, and no end of patience
  bothSlots = import ./nix-slots.nix {
    inherit pkgs;
    nix = stub;
    slotDir = "/build/slots";
    limitGiB = 34;
    tightMax = 100000;
    memStat = "/build/memory.stat";
    memInfo = "/build/meminfo";
    arcStats = "/build/arcstats";
  };
in
pkgs.runCommand "nix-slots-test"
  {
    nativeBuildInputs = [
      nixSlots
      pkgs.util-linux
    ]
    ++ helpers;
  }
  ''
    set -euo pipefail
    mkdir -p /build/slots /build/run /build/pids /build/adj /build/go
    # nix-store runs the real nix as nix-store, not through the wrapper
    [ "$(nix-store -r x)" = "argv0 nix-store" ] || { echo "FAILED: nix-store ran as $(nix-store -r x)"; exit 1; }
    export RUN=/build/run LOG=/build/live CALLS=/build/calls PIDS=/build/pids ADJ=/build/adj
    # no lines yet: runs anyway
    nix eval x 2>/build/noslot.err
    grep -q "running without one" /build/noslot.err
    : > $LOG
    mkdir /build/slots/agents /build/slots/deploys
    # nobody has a place or waits for one
    soon() { until_ "[ -z \"\$(ls -A /build/slots/agents /build/slots/deploys | grep -v :)\" ]"; }

    pids=()
    for i in 1 2 3 4 5; do
      nix eval long-h$i 2>/build/err-$i & pids+=($!)
    done
    until_ '[ "$(wc -l < $LOG)" -ge 2 ] && [ "$(grep -l "waiting for an eval slot" /build/err-* | wc -l)" -ge 3 ]' || { echo "FAILED: not 2 that run and 3 that wait"; exit 1; }
    go long-h{1..5}
    for p in "''${pids[@]}"; do wait "$p"; done
    max=$(sort -n $LOG | tail -1)
    echo "max concurrent: $max over $(wc -l < $LOG) runs"
    [ "$max" -le 2 ] || { echo "FAILED: $max at once"; exit 1; }
    [ "$(wc -l < $LOG)" = 5 ] || { echo "FAILED: not all 5 ran"; exit 1; }
    echo "ok: 5 evals, at most 2 at once"

    # agents hold their slots and more wait in line; a deploy starts at once
    : > $LOG; : > $CALLS
    export NIX_SLOT_STATUS=
    for i in 1 2; do nix build long-a$i & done
    started "build long-a1"; started "build long-a2"
    for i in 1 2 3 4; do
      nix eval hold-w$i 2>/build/line-$i &
      waiter[$i]=$!
      until_ "grep -q waiting /build/line-$i"
    done
    NIX_SLOT_DEPLOY=1 nix eval hold-deploy1 & d1=$!
    started "eval hold-deploy1" || { echo "FAILED: a deploy waits behind agents' runs"; exit 1; }
    # a waiter that is killed must not block the ones behind it
    kill -TERM "''${waiter[2]}"
    wait "$d1"
    # one place for the line: they start one after the other
    go long-a1
    wait "''${waiter[1]}" "''${waiter[3]}" "''${waiter[4]}"
    go long-a2
    wait
    [ "$(sort -n $LOG | tail -1)" -le 3 ] || { echo "FAILED: more than 3 runs at once"; exit 1; }
    got=$(grep -o 'hold-w[0-9]' $CALLS | tr '\n' ' ')
    [ "$got" = "hold-w1 hold-w3 hold-w4 " ] || { echo "FAILED: served in the order $got"; exit 1; }
    soon || { echo "FAILED: tickets left behind"; ls -A /build/slots/*; exit 1; }
    echo "ok: a deploy passes the line at once, the line keeps its order"

    # every slot busy: light commands and nested calls don't wait
    : > $LOG
    for i in 1 2; do nix --option a b build long-b$i & done
    NIX_SLOT_DEPLOY=1 nix --option a b build long-b3 &
    until_ '[ "$(ls /build/run | wc -l)" = 3 ]'
    timeout 60 nix copy --to x y
    timeout 60 nix flake update
    NIX_SLOT_HELD=1 timeout 60 nix eval nested
    # another heavy one (behind `--option a b`, `flake check`) does wait
    if timeout 2 nix --option a b flake check 2>/dev/null; then
      echo "FAILED: flake check ran with every slot busy"; exit 1
    fi
    # options with values before the subcommand don't hide it
    if timeout 2 nix --system x -I a=b eval y 2>/dev/null; then
      echo "FAILED: eval behind --system/-I ran with every slot busy"; exit 1
    fi
    go long-b{1,2,3}
    wait
    echo "ok: copy, flake update and nested pass; flake check waits"

    # leftovers of nix keep no slot: 3 runs each leave a child behind,
    # then a 4th run still gets a slot at once
    for i in 1 2 3; do timeout 60 nix eval spawn-$i; done
    timeout 60 nix eval after-spawn || { echo "FAILED: a leftover child holds a slot"; exit 1; }
    soon || { echo "FAILED: a place is still taken"; exit 1; }
    echo "ok: leftover children hold no slot"

    # exit code passes through, light ones too
    rc=0; nix eval rc7 || rc=$?
    [ "$rc" = 7 ] || { echo "FAILED: heavy rc $rc, not 7"; exit 1; }
    rc=0; nix copy rc7 || rc=$?
    [ "$rc" = 7 ] || { echo "FAILED: light rc $rc, not 7"; exit 1; }
    echo "ok: exit codes pass through"

    # a running heavy nix is first in line for the OOM killer (1000 here: a
    # builder's own score may be 700 already); light ones, and the wrappers
    # that wait for a place or for their nix, are not
    base=$(cat /proc/self/oom_score_adj)
    [ "$base" -lt 1000 ] || { echo "FAILED: this builder's oom_score_adj is $base, the test shows nothing"; exit 1; }
    [ "$(cat "/build/adj/eval after-spawn")" = 1000 ] || { echo "FAILED: eval oom_score_adj $(cat "/build/adj/eval after-spawn")"; exit 1; }
    [ "$(cat "/build/adj/copy rc7")" = "$base" ] || { echo "FAILED: copy raised to $(cat "/build/adj/copy rc7")"; exit 1; }
    AGENT_RUN_LAST=1 nix eval of-a-deploy
    [ "$(cat "/build/adj/eval of-a-deploy")" = "$base" ] || { echo "FAILED: a deploy job's eval raised to $(cat "/build/adj/eval of-a-deploy")"; exit 1; }
    nix build long-o1 & r1=$!
    nix build long-o2 & r2=$!
    started "build long-o1"; started "build long-o2"
    nix eval oomwait 2>/build/oomwait.err & w=$!
    until_ "grep -q waiting /build/oomwait.err"
    for p in $w $r1 $r2; do
      [ "$(cat /proc/$p/oom_score_adj)" = "$base" ] || { echo "FAILED: a wrapper is first in line for the OOM killer"; exit 1; }
    done
    # stopped while it waits: its log says so
    kill -TERM $w; rc=0; wait $w || rc=$?
    [ "$rc" = 143 ] && grep -q "^stopped (SIGTERM) while waiting" /build/oomwait.err || { echo "FAILED: a stopped waiter says nothing (rc $rc)"; cat /build/oomwait.err; exit 1; }
    go long-o1 long-o2
    wait
    # nix killed as the OOM killer does it, and its unit stopped with it
    for also in no yes; do
      nix build long-k$also 2>/build/killed.err & w=$!
      started "build long-k$also"
      kill -KILL "$(cat "/build/pids/build long-k$also")"
      [ $also = no ] || kill -TERM $w
      rc=0; wait $w || rc=$?
      [ "$rc" = 137 ] && grep -q "^nix: KILLED (signal 9) .*long-k$also" /build/killed.err || { echo "FAILED: a killed nix looks like nothing (rc $rc)"; cat /build/killed.err; exit 1; }
    done
    rm -f /build/run/*
    echo "ok: only a running nix is first for the OOM killer, a killed one says so"

    # SIGTERM to the wrapper (bash, waiting): nix ends, the slot is free
    nix eval long-term & w=$!
    until_ '[ -s "/build/pids/eval long-term" ]'
    n=$(cat "/build/pids/eval long-term")
    kill -TERM "$w"
    until_ "! kill -0 $n 2>/dev/null" \
      || { echo "FAILED: nix survived a SIGTERM to its wrapper"; exit 1; }
    timeout 60 nix eval after-term || { echo "FAILED: the place is held after SIGTERM"; exit 1; }
    wait "$w" || :
    [ "$(ls /build/run | wc -l)" = 1 ] || { echo "FAILED: live runs: $(ls /build/run | wc -l), not the killed stub's leftover"; exit 1; }
    rm /build/run/*
    echo "ok: SIGTERM ends nix and frees the slot"

    # a script holds whatever it can open in the directory, takes files of
    # the old names and waits in the line's own style: a deploy starts at
    # once all the same, and so does an agent
    soon || { echo "FAILED: tickets left behind"; exit 1; }
    : > $CALLS
    touch /build/slots/slot-{1,2,3}
    grab=()
    for f in /build/slots /build/slots/* ; do flock --no-fork "$f" sleep 600 & grab+=($!); done
    sleep 0.3
    NIX_SLOT_DEPLOY=1 timeout 60 nix eval under-grab || { echo "FAILED: a flock keeps a deploy waiting"; exit 1; }
    timeout 60 nix eval under-grab2 || { echo "FAILED: a flock keeps an agent waiting"; exit 1; }
    kill "''${grab[@]}"; wait "''${grab[@]}" 2>/dev/null || :
    echo "ok: taking files directly changes nothing"

    # a sequence: in line like the others (behind a2, before a4), then its
    # three runs without another wait although others wait
    : > $CALLS; : > $LOG
    for i in 1 2; do nix build long-s$i & done
    started "build long-s1"; started "build long-s2"
    # waits TEXT: a ticket with it is in the agents' line
    waits() { until_ "nix-slot --list | grep -q '^agents waits .*$1'"; }
    nix eval hold-before & waits hold-before
    nix-slot -- sh -c 'nix eval hold-seq1; nix eval seq2 & nix eval seq3; wait; exit 5' 2>/build/seq.err & seq=$!
    waits hold-seq1 || { echo "FAILED: the sequence is not in the line"; nix-slot --list; exit 1; }
    nix-slot --list > /build/list
    grep -q "^agents runs .*long-s1" /build/list || { echo "FAILED: --list:"; nix-slot --list; exit 1; }
    nix eval hold-after1 & a1=$!
    waits hold-after1
    # one place for the line
    go long-s1
    rc=0; wait "$seq" || rc=$?
    [ "$rc" = 5 ] || { echo "FAILED: nix-slot rc $rc, not 5"; cat /build/seq.err; exit 1; }
    [ "$(grep -c "^waiting for an eval slot" /build/seq.err)" = 1 ] || { echo "FAILED: the sequence did not wait exactly once:"; cat /build/seq.err; exit 1; }
    wait $a1
    go long-s2
    wait
    [ "$(sort -n $LOG | tail -1)" -le 2 ] || { echo "FAILED: $(sort -n $LOG | tail -1) at once beside a sequence"; exit 1; }
    got=$(grep -oE 'before|seq[0-9]|after1' $CALLS | sed 's/seq[23]/seq/' | tr '\n' ' ')
    [ "$got" = "before seq1 seq seq after1 " ] || { echo "FAILED: order with a sequence: $got"; exit 1; }
    soon || { echo "FAILED: a sequence left its place behind"; ls -A /build/slots/*; exit 1; }
    echo "ok: a sequence waits once, in line, and runs one at a time"

    # past its limit: the next one gets the place, the sequence's further
    # runs wait in line; a run in progress is not cut off
    : > $CALLS
    nix build long-l1 & started "build long-l1"
    nix-slot --max 1 -- sh -c 'nix eval hold-l2; until_ "[ -e /build/go/l3 ]"; nix eval l3' 2>/build/limit.err & seq=$!
    started "eval hold-l2"
    timeout 40 nix eval next || { echo "FAILED: the place is kept past the limit"; cat /build/limit.err; exit 1; }
    go l3 long-l1
    wait "$seq" || { echo "FAILED: the sequence did not finish"; cat /build/limit.err; exit 1; }
    grep -q "the place goes to the next" /build/limit.err || { echo "FAILED: nothing said about the limit"; exit 1; }
    wait
    nix-slot --max 9h -- true 2>&1 | grep -q "at most 600 s" || { echo "FAILED: any limit is taken"; exit 1; }
    echo "ok: a sequence gives its place back at its limit"

    # runs already queued inside it at the limit don't keep the place either
    : > $CALLS
    nix build long-m1 & started "build long-m1"
    nix-slot --max 1 -- sh -c 'for i in 1 2 3 4 5 6; do nix eval long-q$i & done; wait' 2>/build/limit2.err & seq=$!
    # one of the six goes on; the other five wait in the agents' line
    until_ '[ "$(nix-slot --list | grep -c "^agents waits .*long-q")" = 5 ]' || { echo "FAILED: queued runs keep the place past the limit"; nix-slot --list; cat /build/limit2.err; exit 1; }
    [ "$(grep -c "eval long-q" $CALLS)" = 1 ] || { echo "FAILED: more than one ran in the sequence"; exit 1; }
    go long-m1 long-q{1..6}
    wait "$seq"; wait
    [ "$(grep -c "eval long-q" $CALLS)" = 6 ] || { echo "FAILED: runs lost at the limit"; exit 1; }
    echo "ok: queued runs of a sequence go to the line at its limit"

    # a killed sequence, also with -9, keeps no place
    for sig in TERM KILL; do
      nix-slot -- sh -c "echo up-$sig >> $CALLS; exec sleep 600" & seq=$!
      nix build long-$sig & other=$!
      started "up-$sig"; started "build long-$sig"
      kill -$sig "$seq"
      timeout 60 nix eval after-$sig || { echo "FAILED: a sequence killed with $sig keeps its place"; exit 1; }
      go long-$sig
      wait "$seq" "$other" || :
    done
    echo "ok: a killed sequence keeps no place"

    # a deploy: one place for all its calls (NIX_SLOT_DEPLOY as the tools
    # set it), whatever waits; a third deploy waits, says so, and later who
    # holds the places
    : > $CALLS
    for i in 1 2 3; do nix build long-x$i 2>/dev/null & done
    # whichever two of them
    until_ '[ "$(grep -c "build long-x" $CALLS)" = 2 ]'
    nix-slot --deploy --name "deploy one" -- sh -c 'nix eval hold-d1; nix eval hold-d2; nix eval long-d3' 2>/build/dep.err & d1=$!
    started "eval hold-d1"
    NIX_SLOT_DEPLOY=1 NIX_PLACE= nix-slot --deploy --name "deploy two" -- until_ "[ -e /build/go/d2 ]" & d2=$!
    until_ "nix-slot --list | grep -q '^deploys runs .*deploy two'"
    NIX_SLOT_TELL=1 NIX_SLOT_STATUS=/build/status nix-slot --deploy -- nix eval d4 & d3=$!
    until_ 'grep -q "^still waiting .*held by: pid .*deploy one.*; pid .*deploy two" /build/status' || { echo "FAILED: the holders are not in the status file:"; cat /build/status; exit 1; }
    started "eval long-d3" || { echo "FAILED: a deploy's later call waits"; exit 1; }
    go long-d3 d2
    wait "$d1" "$d2" "$d3"
    [ ! -s /build/dep.err ] || { echo "FAILED: a call of a deploy waited:"; cat /build/dep.err; exit 1; }
    grep -q "^waiting for an eval slot" /build/status && grep -q "^got an eval slot" /build/status || { echo "FAILED: the wait is not in the status file"; exit 1; }
    go long-x{1,2,3}
    wait
    echo "ok: a deploy keeps one place, and a wait names who holds them"

    # --done: the place goes back while the command goes on; what it still
    # evaluates waits in line, and under the deploy lock it waits for nothing
    nix-slot --deploy --name done1 -- sh -c 'nix eval dn1; nix-slot --done; echo gave >> $CALLS; until_ "[ -e /build/go/dn ]"; NIX_SLOT_LOCK=7 nix eval dn2; nix eval dn3' 2>/build/dn.err & n1=$!
    started gave
    until_ '! nix-slot --list | grep "^deploys runs" | grep done1 > /dev/null' || { echo "FAILED: --done keeps the place"; nix-slot --list; exit 1; }
    kill -0 $n1 || { echo "FAILED: --done ends the command"; exit 1; }
    NIX_PLACE= nix-slot --deploy --name full1 -- nix build long-dn1 & n2=$!
    NIX_PLACE= nix-slot --deploy --name full2 -- nix build long-dn2 & n3=$!
    started "build long-dn1"; started "build long-dn2"
    touch /build/go/dn
    started "eval dn2" || { echo "FAILED: under the deploy lock it waits for a place"; exit 1; }
    go long-dn1 long-dn2
    wait $n1 $n2 $n3
    grep -qx "eval dn3" $CALLS || { echo "FAILED: nothing runs after --done"; exit 1; }
    ls /build/slots/deploys | grep . && { echo "FAILED: --done leaves something behind"; exit 1; }
    nix-slot --done || { echo "FAILED: --done outside a place"; exit 1; }
    echo "ok: a place given back early"
    # every file and directory of a running deploy's place flocked by a
    # script: its next run starts at once
    nix-slot --deploy -- sh -c 'nix eval dg1; echo first >> $CALLS; until_ "[ -e /build/go/dg ]"; nix eval dg2; echo second >> $CALLS' & d1=$!
    started first
    grab=()
    for f in $(find /build/slots); do flock --no-fork "$f" sleep 600 & grab+=($!); done
    sleep 0.3
    go dg
    started second || { echo "FAILED: a flock stops a running deploy"; exit 1; }
    wait "$d1"
    kill "''${grab[@]}"; wait "''${grab[@]}" 2>/dev/null || :
    # clan with the secrets store's lock inside an agent's sequence: not
    # behind that sequence's build
    nix-slot -- sh -c 'nix build long-c1 & started "build long-c1"; NIX_SLOT_DEPLOY=1 timeout 40 nix eval clan1 || echo late >> $CALLS; go long-c1; wait'
    ! grep -qx late $CALLS || { echo "FAILED: clan waits behind its agent's build"; exit 1; }
    # a status file that is gone (its directory removed) changes nothing
    for i in 1 2; do nix build long-g$i & done
    started "build long-g1"; started "build long-g2"
    NIX_SLOT_STATUS=/build/none/status nix-slot -- sh -c '[ -n "$NIX_PLACE" ]' 2>/build/nostatus.err & w=$!
    until_ "grep -q waiting /build/nostatus.err"
    go long-g1 long-g2
    wait $w || { echo "FAILED: no place without a status file"; exit 1; }
    wait
    soon || { echo "FAILED: tickets left behind"; ls -A /build/slots/*; exit 1; }
    echo "ok: flocks, clan in a sequence, a lost status file"

    # a ticket that is renamed back and forth (a run that steps back) under
    # many lookers is never taken for a dead one
    cat > flip.sh <<'EOF'
    read -r s < /proc/$$/stat; s=''${s##*) }; set -- $s
    id=1.$$.''${20}; d=/build/slots/agents
    echo x > $d/w.$id
    end=$((SECONDS + 5)); n=0
    while [ $SECONDS -lt $end ]; do
      mv $d/w.$id $d/r.$id && mv $d/r.$id $d/w.$id || { echo "lost after $n flips"; exit 1; }
      n=$((n + 1))
    done
    rm $d/w.$id; echo "$n flips"
    EOF
    bash flip.sh > flip.out & flip=$!
    for i in 1 2 3 4; do while kill -0 $flip 2>/dev/null; do nix-slot --list > /dev/null; done & done
    wait $flip || { echo "FAILED: a living ticket was removed: $(cat flip.out)"; exit 1; }
    wait
    echo "ok: a living ticket stays ($(cat flip.out))"

    # the same, forced: missing at the first look, back at the next
    sed '/^if \[ "$cmd" = nix-slot/,$d' "$(readlink -f "$(command -v nix-slot)")" > funcs
    grep -q '^owned()' funcs || { echo "FAILED: no functions cut out"; exit 1; }
    cat > forced.sh <<'EOF'
    . "$PWD/funcs"
    started $$
    w=$dir/agents/w.1.$$.$since r=$dir/agents/r.1.$$.$since
    echo x > "$r"
    eval "$(declare -f owned | sed '1s/owned/owned0/')"
    owned() { owned0 "$1"; local rc=$?; [ ! -e "$r" ] || mv "$r" "$w"; return $rc; }
    alive "$w"
    [ -e "$w" ] || [ -e "$r" ] || exit 1
    rm -f "$w" "$r"
    EOF
    bash forced.sh || { echo "FAILED: a living ticket was removed between two looks"; exit 1; }

    # a stopped waiter holds nobody up, and goes on when it is woken
    for i in 1 2; do nix build long-t$i & done
    started "build long-t1"; started "build long-t2"
    nix eval stopped 2>/build/stopped.err & w=$!
    until_ "grep -q waiting /build/stopped.err"
    kill -STOP $w
    go long-t1 long-t2
    timeout 60 nix eval past-stopped || { echo "FAILED: a stopped waiter blocks the line"; exit 1; }
    kill -CONT $w; wait $w || { echo "FAILED: the woken waiter did not run"; exit 1; }
    wait
    echo "ok: a stopped waiter holds nobody up"

    # both places taken: what loads nothing runs at once, the rest waits
    : > $CALLS
    for i in 1 2; do nix build long-u$i & done
    started "build long-u1"; started "build long-u2"
    timeout 60 nix eval --help || { echo "FAILED: --help waits"; exit 1; }
    timeout 60 nix eval --raw --impure --expr "x" || { echo "FAILED: a trivial expression waits"; exit 1; }
    timeout 60 nix eval --expr '{ a = 1 + 1; }' a || { echo "FAILED: a trivial expression waits"; exit 1; }
    for e in 'import x' 'builtins.genList (x: x) 9' '__genList (x: x) 9' '(builtins.getFlake "nixpkgs").x' '<nixpkgs>' 'builtins.fetchTarball "x"' 'scopedImport { } x'; do
      if timeout 1 nix eval --expr "$e" 2>/dev/null; then echo "FAILED: $e passes for trivial"; exit 1; fi
    done
    for a in '--expr x -Lf y.nix' '--expr x -vvvf y.nix' '--expr x -f y.nix'; do
      if timeout 1 nix eval $a 2>/dev/null; then echo "FAILED: $a passes for trivial"; exit 1; fi
    done
    # --help or --expr inside an argument is not the option
    if timeout 1 nix eval .#x --apply 'x: "run --expr y"' 2>/dev/null; then echo "FAILED: --expr in a text makes a run light"; exit 1; fi
    if timeout 1 nix build --expr 'run "hello --version --help now"' 2>/dev/null || timeout 1 nix eval x --apply 'x: "a --help b"' 2>/dev/null; then
      echo "FAILED: --help in a text makes a run light"; exit 1
    fi
    if timeout 1 nix build --expr x 2>/dev/null; then echo "FAILED: build --expr passes for trivial"; exit 1; fi
    echo "ok: help and trivial expressions don't wait"

    # dead tickets, before and behind a living waiter (their processes are
    # gone, or their pid is another process now): the next that comes removes
    # them, the living one stays, and both run
    soonw() { until_ "ls /build/slots/agents | grep -q '^w.*\.$1\$'"; }
    NIX_SLOT_OWNER=live1 nix eval hold-live1 & w1=$!
    soonw live1
    sleep 0 & gone=$!; wait $gone
    for id in 1.$gone.1 2.$gone.1.x 3.$$.1 9999999999999999999.$gone.1.x; do echo dead > /build/slots/agents/w.$id; done
    NIX_SLOT_OWNER=live2 nix eval hold-live2 & w2=$!
    soonw live2
    until_ '[ "$(ls /build/slots/agents | grep -c "^w")" = 2 ]' || { echo "FAILED: dead tickets stay in the line"; ls /build/slots/agents; exit 1; }
    [ "$(ls /build/slots/agents | grep -c '^w.*\.live[12]$')" = 2 ] || { echo "FAILED: a living ticket was removed"; exit 1; }
    # they come first in the line and delay nobody
    for id in 1.$gone.1 1.$$.1; do echo dead > /build/slots/agents/w.$id; done
    go long-u1
    wait $w1 $w2 || { echo "FAILED: dead tickets hold up the line"; exit 1; }
    go long-u2
    wait
    soon || { echo "FAILED: tickets left behind"; ls -A /build/slots/*; exit 1; }
    echo "ok: dead tickets delay nobody and go, living ones stay"

    # one owner queues ten at the same moment, then another one a single run:
    # that is second, and the ten keep their order
    : > $CALLS
    for i in 1 2; do nix build long-n$i & done
    started "build long-n1"; started "build long-n2"
    for i in 1 2 3 4 5 6 7 8 9 10; do NIX_SLOT_OWNER=many nix eval many-$i 2>/dev/null & done
    until_ '[ "$(ls /build/slots/agents | grep -c "^w.*\.many$")" = 10 ]'
    NIX_SLOT_OWNER=one nix eval single 2>/dev/null &
    soonw one
    ls /build/slots/agents | grep '^w' | sed 's/.*\.//' | head -n 3 | tr '\n' ' ' > /build/turns
    [ "$(cat /build/turns)" = "many one many " ] || { echo "FAILED: turns: $(cat /build/turns)"; exit 1; }
    go long-n1
    started "eval single"
    until_ '[ "$(grep -c "eval many-" $CALLS)" = 10 ]' || { echo "FAILED: a queued run never starts"; exit 1; }
    n=$(sed '/eval single/q' $CALLS | grep -c "eval many-")
    [ "$n" = 1 ] || { echo "FAILED: $n of ten ran before the other owner's single run"; exit 1; }
    go long-n2
    wait
    echo "ok: another owner's run goes between ten of one"

    # an owner's run that started early, dated 3 h ahead, does not push its
    # next one there; a planted name is no command; a long owner gets a place
    soon || { echo "FAILED: tickets left behind"; ls -A /build/slots/*; exit 1; }
    read -r me < /proc/$$/stat; me=($(sed 's/.*) //' <<< "$me")); me=$$.''${me[19]}
    now=$(date +%s)
    echo x > "/build/slots/agents/r.$((now + 10800))000000000.$me.busy"
    echo x > "/build/slots/agents/w.x[\$(touch pwned)].$me.busy"
    echo x > "/build/slots/agents/w.9999999999999999999.$me.busy"
    NIX_SLOT_OWNER=busy nix eval long-busy & w=$!
    started "eval long-busy"
    at=$(ls /build/slots/agents | grep '^r.*\.busy$' | cut -d. -f2 | sort -n | head -n 1)
    [ $((at / 1000000000 - now)) -le 1860 ] || { echo "FAILED: dated $((at / 1000000000 - now)) s ahead"; exit 1; }
    ! ls /build/slots/agents | grep -q '^[rw]\.-' || { echo "FAILED: a planted date overflows"; exit 1; }
    [ ! -e pwned ] || { echo "FAILED: a ticket's name was run"; exit 1; }
    go long-busy
    wait $w
    rm /build/slots/agents/[rw].*.busy
    long=$(printf 'o%.0s' {1..240})
    NIX_SLOT_OWNER=$long timeout 60 nix eval bigowner 2>/build/bigowner.err
    ! grep -q "running without one" /build/bigowner.err || { echo "FAILED: no place for a long owner name"; exit 1; }
    echo "ok: no debt from early starts, planted and long names do nothing"

    # every place of the agents and of the deploys is taken, and each line
    # has a waiter: a repair starts at once, alone, in a sequence, and as a
    # deploy, also inside an agent's place whose run goes on
    soon || { echo "FAILED: tickets left behind"; ls -A /build/slots/*; exit 1; }
    : > $CALLS
    for i in 1 2; do nix build long-ra$i & done
    started "build long-ra1"; started "build long-ra2"
    for i in 1 2 3; do NIX_SLOT_DEPLOY=1 nix build long-rd$i & done
    for i in 1 2 3; do started "build long-rd$i"; done
    nix eval rwait 2>/build/rwait.err & w1=$!
    NIX_SLOT_DEPLOY=1 nix eval rwait2 2>/build/rwait2.err & w2=$!
    until_ "grep -q waiting /build/rwait.err && grep -q waiting /build/rwait2.err"
    # before there is a directory for its tickets, too
    NIX_SLOT_REPAIR="the line is stuck" timeout 60 nix eval rep0 2>/build/rep.err || { echo "FAILED: a repair without its directory"; cat /build/rep.err; exit 1; }
    mkdir /build/slots/repairs
    NIX_SLOT_REPAIR="the line is stuck" timeout 60 nix eval rep1 2>>/build/rep.err || { echo "FAILED: a repair waits"; exit 1; }
    timeout 60 nix-slot --repair "the line is stuck" -- sh -c 'nix eval rep2 & nix eval rep3; wait' 2>>/build/rep.err || { echo "FAILED: a repair's sequence waits"; exit 1; }
    timeout 60 nix-slot --repair "the line is stuck" -- nix-slot --deploy -- sh -c 'NIX_SLOT_DEPLOY=1 nix eval rep4' 2>>/build/rep.err || { echo "FAILED: a deploy in a repair waits"; exit 1; }
    for i in 1 2 3 4; do grep -qx "eval rep$i" $CALLS || { echo "FAILED: rep$i did not run"; exit 1; }; done
    ! grep -q waiting /build/rep.err || { echo "FAILED: a repair waited:"; cat /build/rep.err; exit 1; }
    # it is listed with its reason, and the OOM killer takes it later
    NIX_SLOT_REPAIR="the line is stuck" nix build long-rep5 & r=$!
    started "build long-rep5"
    nix-slot --list > /build/list
    grep -q "^repairs runs .*long-rep5 (repair: the line is stuck)" /build/list || { echo "FAILED: --list:"; cat /build/list; exit 1; }
    [ "$(cat "/build/adj/build long-rep5")" = 800 ] || [ "$base" -gt 800 ] || { echo "FAILED: a repair's oom_score_adj $(cat "/build/adj/build long-rep5")"; exit 1; }
    until_ 'grep -q "nix-slot-repair -- pid .*the line is stuck: nix build long-rep5" /build/journal' || { echo "FAILED: a repair is not in the journal"; cat /build/journal; exit 1; }
    # clan with the secrets store's lock, which a repair's clan waits for,
    # starts at once as well, also inside a deploy whose build goes on
    # (no line for it yet, then with one); its runs wait only for each other
    NIX_SLOT_LOCK=1 timeout 60 nix eval lock0 2>/dev/null || { echo "FAILED: a lock's holder without its line"; exit 1; }
    mkdir /build/slots/locks
    NIX_SLOT_LOCK=1 timeout 60 nix-slot -- nix eval lock1 2>/dev/null || { echo "FAILED: a lock's holder waits for a place"; exit 1; }
    for i in 1 2 3 4 5; do NIX_SLOT_LOCK=1 nix build long-lk$i 2>/dev/null & done
    until_ '[ "$(ls /build/slots/locks | grep -c "^r")" = 3 ] && [ "$(ls /build/slots/locks | grep -c "^w")" = 2 ]' || { echo "FAILED: not 3 of a lock's 5 runs at once:"; ls /build/slots/locks; exit 1; }
    sleep 1
    [ "$(grep -c "build long-lk" $CALLS)" = 3 ] || { echo "FAILED: more than 3 of a lock's runs at once"; exit 1; }
    # the next holder does not wait for what the last one left behind
    NIX_SLOT_LOCK=2 timeout 60 nix eval lock2 2>/dev/null || { echo "FAILED: a lock's holder waits for an earlier one's runs"; exit 1; }
    go long-lk{1..5}
    # control characters don't reach the ticket
    NIX_SLOT_REPAIR="$(printf 'line\033[2J\r\nstuck')" nix build long-rep6 & r=$!
    started "build long-rep6"
    nix-slot --list > /build/list
    ! grep -q "$(printf '[\033\r]')" /build/list && grep -q "long-rep6 (repair: line" /build/list || { echo "FAILED: control characters in --list"; exit 1; }
    # no reason, no repair: said at once, nothing runs
    rc=0; NIX_SLOT_REPAIR= timeout 60 nix eval noreason 2>/dev/null || rc=$?
    [ "$rc" = 2 ] || { echo "FAILED: an empty NIX_SLOT_REPAIR: rc $rc"; exit 1; }
    for why in "" x "         "; do
      rc=0; timeout 60 nix-slot --repair "$why" -- nix eval noreason 2>/build/noreason.err || rc=$?
      [ "$rc" = 2 ] && grep -q "needs its reason" /build/noreason.err || { echo "FAILED: a repair without a reason: rc $rc"; exit 1; }
    done
    rc=0; NIX_SLOT_REPAIR=x timeout 60 nix eval noreason 2>/dev/null || rc=$?
    [ "$rc" = 2 ] && ! grep -q noreason $CALLS || { echo "FAILED: NIX_SLOT_REPAIR=x: rc $rc"; exit 1; }
    kill -0 $w1 && kill -0 $w2 || { echo "FAILED: a repair gave somebody a place"; exit 1; }
    go long-ra1 long-ra2 long-rd1 long-rd2 long-rd3 long-rep5 long-rep6
    wait
    soon || { echo "FAILED: tickets left behind"; ls -A /build/slots/*; exit 1; }
    [ -z "$(ls -A /build/slots/repairs)" ] || { echo "FAILED: a repair's ticket is left"; exit 1; }
    echo "ok: a repair waits for nobody"

    # memory: with 25 of 34 GiB in use an agent's run waits, says why, and
    # starts when there is room; a deploy's starts at once
    # (without any patience first: only memory can end these waits)
    base_path=$PATH
    export PATH=${memSlots 100000}/bin:$base_path
    hash -r
    gib() { printf 'anon %s\nfile 99999999999\nkernel %s\nshmem 0\n' $(($1 * 1073741824)) 1048576 > /build/mem.new; mv /build/mem.new /build/memory.stat; }
    : > $CALLS; : > $LOG
    gib 25
    NIX_SLOT_TELL=1 nix eval tight1 2>/build/tight.err & w=$!
    until_ 'grep -q "^still waiting .*25 of 34 GiB memory in use" /build/tight.err' || { echo "FAILED: a run starts without memory for it, or does not say why it waits"; cat /build/tight.err; exit 1; }
    timeout 60 nix-slot --deploy -- nix eval tight-deploy || { echo "FAILED: a deploy waits for memory"; exit 1; }
    if timeout 2 nix-slot -- nix eval tight-seq 2>/dev/null || grep -qx "eval tight-seq" $CALLS; then echo "FAILED: a run in a sequence starts without memory"; exit 1; fi
    gib 3
    started "eval tight1" || { echo "FAILED: a run waits although there is room"; exit 1; }
    wait $w
    # two that would fit one by one don't start together: the first has not
    # grown yet
    gib 11
    nix build long-y1 & started "build long-y1"
    if timeout 2 nix eval y2 2>/dev/null; then echo "FAILED: a fresh run's memory is not reserved"; exit 1; fi
    go long-y1
    wait
    # a repair looks at no memory either, and its fresh run counts for the
    # agents' next one
    gib 33
    NIX_SLOT_REPAIR="the line is stuck" timeout 60 nix eval tight-repair || { echo "FAILED: a repair waits for memory"; exit 1; }
    gib 11
    NIX_SLOT_REPAIR="the line is stuck" nix build long-yr & started "build long-yr"
    if timeout 2 nix eval yr2 2>/dev/null; then echo "FAILED: a repair's memory is not counted"; exit 1; fi
    go long-yr
    wait
    # no numbers, no check
    rm /build/memory.stat
    timeout 60 nix eval nostat || { echo "FAILED: waits without numbers"; exit 1; }

    # not for ever: alone, a run starts after its patience (3 s)
    export PATH=${memSlots 3}/bin:$base_path
    hash -r
    gib 30
    timeout 60 nix eval patient 2>/dev/null || { echo "FAILED: a run waits for memory for ever"; exit 1; }
    timeout 60 nix-slot -- nix eval patient-seq 2>/dev/null || { echo "FAILED: a sequence waits for memory for ever"; exit 1; }
    # but not beside another agent's run
    gib 3; nix build long-z1 & started "build long-z1"
    gib 30
    nix eval beside 2>/dev/null & w=$!
    sleep 6
    ! grep -qx "eval beside" $CALLS || { echo "FAILED: a run started beside another without memory"; exit 1; }
    go long-z1
    started "eval beside" || { echo "FAILED: a run waits for memory for ever"; exit 1; }
    wait
    # a sequence that runs no nix right now holds nobody up
    nix-slot -- sh -c 'echo idle >> $CALLS; until_ "[ -e /build/go/idle ]"' & w=$!
    started idle
    timeout 40 nix eval past-idle 2>/dev/null || { echo "FAILED: an idle sequence blocks the line"; exit 1; }
    go idle
    wait $w
    # two sequences out of patience go one after the other
    : > $LOG
    nix-slot -- nix build hold-v1 2>/dev/null & nix-slot -- nix build hold-v2 2>/dev/null &
    started "build hold-v1" && started "build hold-v2" || { echo "FAILED: a sequence never starts"; exit 1; }
    wait
    [ "$(sort -n $LOG | tail -1)" = 1 ] || { echo "FAILED: two sequences start together without memory"; exit 1; }
    echo "ok: agents' runs wait for memory, deploys don't, nobody for ever"

    # the host has 5 GiB: alone a run starts, a second one waits and says
    # why; 4 GiB of evictable ZFS cache make it start
    export PATH=${hostSlots 100000}/bin:$base_path
    hash -r
    host() { printf 'MemTotal: 64000000 kB\nMemAvailable: %s kB\nSwapFree: 60000000 kB\n' $(($1 * 1048576)) > /build/mi; mv /build/mi /build/meminfo
      printf 'c_max 4 99999999999999\nc_min 4 %s\nsize 4 %s\nmru_evictable_data 4 %s\nmfu_evictable_metadata 4 %s\n' 2147483648 $((''${3:-60} * 1073741824)) $(($2 * 536870912)) $(($2 * 536870912)) > /build/as; mv /build/as /build/arcstats; }
    : > $CALLS
    host 5 0
    nix build long-ha & started "build long-ha" || { echo "FAILED: a run alone waits for the host"; exit 1; }
    NIX_SLOT_TELL=1 nix eval hb 2>/build/hb.err & w=$!
    until_ 'grep -q "^still waiting .*the host has 5 GiB available" /build/hb.err' || { echo "FAILED: a run beside another starts on a full host, or does not say why it waits"; cat /build/hb.err; exit 1; }
    timeout 60 nix-slot --deploy -- nix eval hdeploy || { echo "FAILED: a deploy waits for the host"; exit 1; }
    # evictable, but the cache is at its minimum: it gives nothing back
    host 5 40 2
    sleep 2
    ! grep -qx "eval hb" $CALLS || { echo "FAILED: cache below c_min is counted"; exit 1; }
    # 5 + 14: 9 for it and 9 for the one that has just started
    host 5 14
    started "eval hb" || { echo "FAILED: the evictable cache is not counted"; exit 1; }
    wait $w
    # no numbers, no check
    rm /build/meminfo
    timeout 60 nix eval hc || { echo "FAILED: waits without the host's numbers"; exit 1; }
    # not for ever, though the other one goes on
    export PATH=${hostSlots 3}/bin:$base_path
    hash -r
    host 1 0
    timeout 60 nix eval hd 2>/dev/null || { echo "FAILED: a run waits for the host for ever"; exit 1; }
    # a sequence's runs wait that long together, not each: once 3 s, not 6 x
    nix-slot -- sh -c 'nix eval hseq1; ls -d ''${NIX_PLACE%/*}/p.*/patience >> /build/spent; for i in 2 3 4 5 6; do nix eval hseq$i; done' 2>/build/hseq.err
    [ -s /build/spent ] || { echo "FAILED: a sequence's patience is not kept"; exit 1; }
    [ "$(grep -c "eval hseq" $CALLS)" = 6 ] && [ "$(ls /build/slots/agents | grep -c '^p')" = 0 ] || { echo "FAILED: a sequence on a full host"; exit 1; }
    # beside a deploy's run it waits as well
    go long-ha
    wait
    export PATH=${hostSlots 100000}/bin:$base_path
    hash -r
    NIX_SLOT_DEPLOY=1 nix build long-hd2 & started "build long-hd2"
    if timeout 2 nix eval he 2>/dev/null; then echo "FAILED: a run beside a deploy starts on a full host"; exit 1; fi
    # a sequence that has waited out the host still waits for the container
    export PATH=${bothSlots}/bin:$base_path
    hash -r
    gib 33
    nix-slot -- sh -c ': > "''${NIX_PLACE%/*}/p.''${NIX_PLACE##*/r.}/patience"; echo spent >> $CALLS; nix eval hboth' 2>/dev/null & w=$!
    started spent
    sleep 2
    ! grep -qx "eval hboth" $CALLS || { echo "FAILED: the host's patience ends the wait for the container"; exit 1; }
    gib 3
    started "eval hboth" || { echo "FAILED: a sequence waits for the host again"; exit 1; }
    wait $w
    go long-hd2
    wait
    echo "ok: a run beside another waits for the host's memory, not for ever"
    touch $out
  ''
