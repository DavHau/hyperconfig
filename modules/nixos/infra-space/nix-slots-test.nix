# ./nix-slots.nix with a stub nix and 3 slots, no VM: 5 parallel `nix
# eval` (each holds ~1 s) never run more than 3 at once and all finish;
# one says it waits; `nix copy` passes while every slot is busy; a nested
# nix under a held slot passes; global options before the subcommand
# don't hide it.
{ pkgs }:
let
  # Records how many stub runs are live at its start, holds 1 s for
  # heavy-looking calls.
  stub = pkgs.writeShellScriptBin "nix" ''
    touch "$RUN/$$"
    ls "$RUN" | wc -l >> "$LOG"
    echo "$*" >> "$CALLS"
    case "$*" in *long*) sleep 4 ;; *hold*) sleep 1 ;; esac
    rm "$RUN/$$"
  '';
  nixSlots = import ./nix-slots.nix {
    inherit pkgs;
    nix = stub;
    slotDir = "/build/slots";
  };
in
pkgs.runCommand "nix-slots-test" { nativeBuildInputs = [ nixSlots ]; } ''
  set -euo pipefail
  mkdir -p /build/slots /build/run
  export RUN=/build/run LOG=/build/live CALLS=/build/calls
  # no slot files yet: runs anyway
  nix eval x 2>/build/noslot.err
  grep -q "running without one" /build/noslot.err
  : > $LOG
  for i in 1 2 3; do touch /build/slots/slot-$i; done
  chmod 0444 /build/slots/*

  pids=()
  for i in 1 2 3 4 5; do
    nix eval hold-$i 2>/build/err-$i & pids+=($!)
  done
  for p in "''${pids[@]}"; do wait "$p"; done
  max=$(sort -n $LOG | tail -1)
  echo "max concurrent: $max over $(wc -l < $LOG) runs"
  [ "$max" -le 3 ] || { echo "FAILED: $max at once"; exit 1; }
  [ "$(wc -l < $LOG)" = 5 ] || { echo "FAILED: not all 5 ran"; exit 1; }
  grep -lq "waiting for an eval slot" /build/err-* || { echo "FAILED: nobody waited"; exit 1; }
  echo "ok: 5 evals, at most 3 at once"

  # every slot busy: light commands and nested calls don't wait
  : > $LOG
  for i in 1 2 3; do nix --option a b build long-b$i & done
  timeout 30 bash -c 'until [ "$(ls /build/run | wc -l)" = 3 ]; do sleep 0.1; done'
  timeout 0.8 nix copy --to x y
  timeout 0.8 nix flake update
  NIX_SLOT_HELD=/build/slots/slot-1 timeout 0.8 nix eval nested
  # a 4th heavy one (behind `--option a b`, `flake check`) does wait
  if timeout 0.5 nix --option a b flake check 2>/dev/null; then
    echo "FAILED: flake check ran with every slot busy"; exit 1
  fi
  # options with values before the subcommand don't hide it
  if timeout 0.5 nix --system x -I a=b eval y 2>/dev/null; then
    echo "FAILED: eval behind --system/-I ran with every slot busy"; exit 1
  fi
  wait
  echo "ok: copy, flake update and nested pass; flake check waits"
  touch $out
''
