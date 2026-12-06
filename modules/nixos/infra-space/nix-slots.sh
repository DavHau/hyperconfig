# nix with a som-wide limit on heavy runs (../nix-slots.nix): `nix eval`,
# `nix build`, `nix flake check|show` first take one of the slot files in
# @slotDir@ (a flock(1) process holds it until nix exits, however it
# exits; nix's own children never hold it), so at most
# that many run at once; every other command (copy, path-info, store,
# flake update/lock/prefetch, ...) runs at once, and so do the legacy
# nix-build/nix-instantiate (nix's own links to the real nix).
#
# Nested calls never wait: a heavy run exports NIX_SLOT_HELD, and any nix
# started below it passes through (builders never see it: nix clears
# their environment). clan's own nix calls are sequential, each takes a
# slot. Missing slot files (not set up): runs without a slot, warns.
real=@nix@/bin/nix
dir=@slotDir@

heavy=0
if [ -z "${NIX_SLOT_HELD:-}" ]; then
  # The subcommand: the first argument that names one (an option's value
  # rarely does, and nix's option list is long), then flake's own.
  sub=
  next=
  for arg in "$@"; do
    if [ -z "$sub" ]; then
      case "$arg" in
        build | bundle | config | copy | daemon | derivation | develop | edit | env | eval | flake | fmt | formatter | hash | help | help-stores | key | log | nar | path-info | print-dev-env | profile | registry | repl | run | search | shell | store | upgrade-nix | why-depends) sub=$arg ;;
      esac
      [ -z "$sub" ] || [ "$sub" = flake ] || break
    else
      case "$arg" in
        archive | check | clone | info | init | lock | metadata | new | prefetch | show | update) next=$arg; break ;;
      esac
    fi
  done
  case "$sub $next" in
    "eval "* | "build "* | "flake check" | "flake show") heavy=1 ;;
  esac
fi

if [ "$heavy" = 1 ]; then
  # First in line for the OOM killer (machines/som/memory-priorities.nix,
  # T3): raising needs no privilege, and the agents' gateways in this
  # container stay at their own value. Never lowers a higher one.
  if read -r adj </proc/self/oom_score_adj 2>/dev/null && [ "$adj" -lt 700 ]; then
    echo 700 >/proc/self/oom_score_adj 2>/dev/null || :
  fi
  slots=("$dir"/slot-*)
  if [ ! -e "${slots[0]}" ]; then
    echo "nix: no eval slots in $dir, running without one" >&2
  else
    said=0
    while :; do
      for s in "${slots[@]}"; do
        [ -r "$s" ] || continue
        # flock(1) holds the slot and waits for nix; nix and whatever it
        # leaves behind (ssh ControlMaster, daemonized helpers) never get
        # the lock's fd (-o), so the slot is free the moment nix exits.
        # Both run with a parent-death SIGTERM: a SIGTERM to this wrapper
        # ends flock, which ends nix, as with the plain exec'd nix before.
        # 75 = slot busy (nix itself never exits 75: 0, 1, 100-104 or
        # 128+signal).
        NIX_SLOT_HELD=$s setpriv --pdeathsig TERM \
          flock -n -o -E 75 "$s" setpriv --pdeathsig TERM "$real" "$@"
        rc=$?
        [ "$rc" = 75 ] || exit "$rc"
      done
      if [ "$said" = 0 ]; then
        echo "waiting for an eval slot (${#slots[@]} in $dir, all busy)" >&2
        said=1
      fi
      sleep 0.5
    done
  fi
fi
exec "$real" "$@"
