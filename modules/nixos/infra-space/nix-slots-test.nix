# ./nix-slots.nix with a stub nix and 3 slots, no VM: 5 parallel `nix
# eval` (each holds ~1 s) never run more than 2 at once (the third slot is
# the deploys') and all finish, first come, first served; a deploy's run
# (NIX_SLOT_DEPLOY=1) starts at once behind a line of waiting agents, a
# second one waits (the total stays 3) and says so in NIX_SLOT_STATUS;
# a killed waiter leaves the line;
# one says it waits; `nix copy` passes while every slot is busy; a nested
# nix under a held slot passes; global options before the subcommand
# don't hide it; a heavy nix that leaves a background child behind frees
# its slot at once (the child never holds the lock); nix's exit code
# passes through; a SIGTERM to the wrapper ends nix and frees the slot;
# heavy runs raise their oom_score_adj to 700; nix-store (a link to the
# multi-call nix) runs the real nix under its own name.
{ pkgs }:
let
  # Records how many stub runs are live at its start, holds 1 s for
  # heavy-looking calls.
  stub = (pkgs.writeShellScriptBin "nix" ''
    # nix's multi-call links (nix-store -> nix): which name ran it
    [ "''${0##*/}" = nix ] || { echo "argv0 ''${0##*/}"; exit 0; }
    touch "$RUN/$$"
    ls "$RUN" | wc -l >> "$LOG"
    echo "$*" >> "$CALLS"
    echo $$ > "$PIDS/$*"
    cat /proc/self/oom_score_adj > "$ADJ/$*"
    case "$*" in
      *long*) sleep 4 ;;
      *hold*) sleep 1 ;;
      # like nix starting an ssh ControlMaster that outlives it
      *spawn*) sleep 30 >/dev/null 2>&1 & ;;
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
  };
in
pkgs.runCommand "nix-slots-test"
  {
    nativeBuildInputs = [
      nixSlots
      pkgs.util-linux
    ];
  }
  ''
    set -euo pipefail
    mkdir -p /build/slots /build/run /build/pids /build/adj
    # nix-store runs the real nix as nix-store, not through the wrapper
    [ "$(nix-store -r x)" = "argv0 nix-store" ] || { echo "FAILED: nix-store ran as $(nix-store -r x)"; exit 1; }
    export RUN=/build/run LOG=/build/live CALLS=/build/calls PIDS=/build/pids ADJ=/build/adj
    # no slot files yet: runs anyway
    nix eval x 2>/build/noslot.err
    grep -q "running without one" /build/noslot.err
    : > $LOG
    touch /build/slots/slot-{1,2,3}
    mkdir /build/slots/queue /build/slots/queue-deploy
    chmod 0444 /build/slots/slot-*

    pids=()
    for i in 1 2 3 4 5; do
      nix eval hold-$i 2>/build/err-$i & pids+=($!)
    done
    for p in "''${pids[@]}"; do wait "$p"; done
    max=$(sort -n $LOG | tail -1)
    echo "max concurrent: $max over $(wc -l < $LOG) runs"
    [ "$max" -le 2 ] || { echo "FAILED: $max at once"; exit 1; }
    [ "$(wc -l < $LOG)" = 5 ] || { echo "FAILED: not all 5 ran"; exit 1; }
    grep -lq "waiting for an eval slot" /build/err-* || { echo "FAILED: nobody waited"; exit 1; }
    echo "ok: 5 evals, at most 2 at once"

    # agents hold their slots and more wait in line; a deploy starts at once
    : > $LOG; : > $CALLS
    export NIX_SLOT_STATUS=
    started() { timeout 20 bash -c 'until grep -qx "$1" "$CALLS"; do sleep 0.05; done' _ "$1"; }
    for i in 1 2; do nix build long-a$i & done
    started "build long-a1"; started "build long-a2"
    for i in 1 2 3 4; do
      nix eval hold-w$i 2>/build/line-$i &
      waiter[$i]=$!
      timeout 20 bash -c "until grep -q waiting /build/line-$i; do sleep 0.05; done"
      sleep 0.1
    done
    t=$(date +%s%N)
    NIX_SLOT_DEPLOY=1 nix eval hold-deploy1 & d1=$!
    started "eval hold-deploy1"
    ms=$(( ($(date +%s%N) - t) / 1000000 ))
    [ "$ms" -lt 1500 ] || { echo "FAILED: a deploy waited $ms ms behind agents' runs"; exit 1; }
    # a second deploy: no fourth run at once, it waits and says so
    NIX_SLOT_STATUS=/build/status NIX_SLOT_DEPLOY=1 nix eval deploy2 2>/build/deploy2.err & d2=$!
    timeout 20 bash -c 'until grep -q "^waiting for an eval slot" /build/status 2>/dev/null; do sleep 0.05; done'
    # a waiter that is killed must not block the ones behind it
    kill -TERM "''${waiter[2]}"
    wait "$d1" "$d2"
    grep -q "^got an eval slot" /build/status || { echo "FAILED: the end of the wait is not in the status file"; exit 1; }
    wait "''${waiter[1]}" "''${waiter[3]}" "''${waiter[4]}"
    wait
    [ "$(sort -n $LOG | tail -1)" -le 3 ] || { echo "FAILED: more than 3 runs at once"; exit 1; }
    got=$(grep -o 'hold-w[0-9]' $CALLS | tr '\n' ' ')
    [ "$got" = "hold-w1 hold-w3 hold-w4 " ] || { echo "FAILED: served in the order $got"; exit 1; }
    [ -z "$(ls -A /build/slots/queue /build/slots/queue-deploy | grep -v :)" ] || { echo "FAILED: tickets left behind"; ls -A /build/slots/queue*; exit 1; }
    echo "ok: a deploy passes the line at once, the line keeps its order"

    # every slot busy: light commands and nested calls don't wait
    : > $LOG
    for i in 1 2; do nix --option a b build long-b$i & done
    NIX_SLOT_DEPLOY=1 nix --option a b build long-b3 &
    timeout 30 bash -c 'until [ "$(ls /build/run | wc -l)" = 3 ]; do sleep 0.1; done'
    timeout 0.8 nix copy --to x y
    timeout 0.8 nix flake update
    NIX_SLOT_HELD=/build/slots/slot-1 timeout 0.8 nix eval nested
    # another heavy one (behind `--option a b`, `flake check`) does wait
    if timeout 0.5 nix --option a b flake check 2>/dev/null; then
      echo "FAILED: flake check ran with every slot busy"; exit 1
    fi
    # options with values before the subcommand don't hide it
    if timeout 0.5 nix --system x -I a=b eval y 2>/dev/null; then
      echo "FAILED: eval behind --system/-I ran with every slot busy"; exit 1
    fi
    wait
    echo "ok: copy, flake update and nested pass; flake check waits"

    # leftovers of nix keep no slot: 3 runs each leave a child behind,
    # then a 4th run still gets a slot at once
    for i in 1 2 3; do timeout 5 nix eval spawn-$i; done
    timeout 2 nix eval after-spawn || { echo "FAILED: a leftover child holds a slot"; exit 1; }
    for i in 1 2 3; do flock -n /build/slots/slot-$i true || { echo "FAILED: slot-$i still held"; exit 1; }; done
    echo "ok: leftover children hold no slot"

    # exit code passes through, light ones too
    rc=0; nix eval rc7 || rc=$?
    [ "$rc" = 7 ] || { echo "FAILED: heavy rc $rc, not 7"; exit 1; }
    rc=0; nix copy rc7 || rc=$?
    [ "$rc" = 7 ] || { echo "FAILED: light rc $rc, not 7"; exit 1; }
    echo "ok: exit codes pass through"

    # heavy runs are first in line for the OOM killer, light ones untouched
    # (at least 700: the wrapper never lowers a higher one, e.g. a builder's)
    base=$(cat /proc/self/oom_score_adj)
    [ "$(cat "/build/adj/eval after-spawn")" -ge 700 ] || { echo "FAILED: eval oom_score_adj $(cat "/build/adj/eval after-spawn")"; exit 1; }
    [ "$base" -ge 700 ] || [ "$(cat "/build/adj/copy rc7")" = "$base" ] || { echo "FAILED: copy raised to $(cat "/build/adj/copy rc7")"; exit 1; }
    echo "ok: heavy runs at oom_score_adj 700"

    # SIGTERM to the wrapper (bash, waiting): nix ends, the slot is free
    nix eval long-term & w=$!
    timeout 10 bash -c 'until [ -s "/build/pids/eval long-term" ]; do sleep 0.1; done'
    n=$(cat "/build/pids/eval long-term")
    kill -TERM "$w"
    timeout 2 bash -c "while kill -0 $n 2>/dev/null; do sleep 0.1; done" \
      || { echo "FAILED: nix survived a SIGTERM to its wrapper"; exit 1; }
    for i in 1 2 3; do
      timeout 2 bash -c "until flock -n /build/slots/slot-$i true; do sleep 0.1; done" \
        || { echo "FAILED: slot-$i held after SIGTERM"; exit 1; }
    done
    wait "$w" || :
    echo "ok: SIGTERM ends nix and frees the slot"
    touch $out
  ''
