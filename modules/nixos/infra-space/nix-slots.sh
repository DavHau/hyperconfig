# nix with a som-wide limit on heavy runs (../nix-slots.nix): `nix eval`,
# `nix build`, `nix flake check|show` first take one of the slot files in
# @slotDir@ (flock, released when nix exits, however it exits), so at most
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
  slots=("$dir"/slot-*)
  if [ ! -e "${slots[0]}" ]; then
    echo "nix: no eval slots in $dir, running without one" >&2
  else
    said=0
    while :; do
      for s in "${slots[@]}"; do
        # read-only: the files are root's (sticky /run), flock needs none
        exec {fd}<"$s" || continue
        if flock -n "$fd"; then
          export NIX_SLOT_HELD=$s
          exec "$real" "$@"
        fi
        exec {fd}<&-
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
