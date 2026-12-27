# nix with a som-wide limit on heavy runs (../nix-slots.nix): `nix eval`,
# `nix build`, `nix flake check|show` first take one of the slot files in
# @slotDir@ (this script holds its flock until nix exits, however it
# exits; nix's own children never hold it), so at most
# that many run at once; every other command (copy, path-info, store,
# flake update/lock/prefetch, ...) runs at once, and so do the legacy
# nix-build/nix-instantiate (nix's own links to the real nix).
#
# Nested calls never wait: a heavy run exports NIX_SLOT_HELD, and any nix
# started below it passes through (builders never see it: nix clears
# their environment). clan's own nix calls are sequential, each takes a
# slot. Missing slot files (not set up): runs without a slot, warns.
#
# Order: waiting runs are served first come, first served (numbered tickets
# in @slotDir@/queue).
# Deploys (NIX_SLOT_DEPLOY=1, set by auto-deploy and deploy-parallel.sh,
# inherited by the clan they call) never wait behind the agents' builds:
# the last slot is theirs alone, and they may take a free common one too.
# The total stays the same, so the memory all heavy runs can use does not
# grow; the agents have one slot less. NIX_SLOT_STATUS=<file> gets a line
# when a run starts to wait and when it goes on.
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
    # The last slot is the deploys' (header); they look there first.
    queue=$dir/queue
    n=${#slots[@]}
    if [ -n "${NIX_SLOT_DEPLOY:-}" ]; then
      queue=$dir/queue-deploy
      slots=("${slots[n - 1]}" "${slots[@]:0:n-1}")
    elif [ "$n" -gt 1 ]; then
      slots=("${slots[@]:0:n-1}")
    fi
    said=0
    waiting() {
      [ "$said" = 0 ] || return 0
      said=1
      echo "waiting for an eval slot (${#slots[@]} in $dir for this run, all busy)" >&2
      [ -z "${NIX_SLOT_STATUS:-}" ] || echo "waiting for an eval slot $(date +%T)" >>"$NIX_SLOT_STATUS"
    }
    # In line: a ticket is a file named by its time and held with a flock.
    # Only the holder of the oldest held ticket looks for a free slot. A
    # killed waiter's ticket is no longer held, so nobody waits for it.
    ticket=
    q=
    if [ -w "$queue" ] && new=$(mktemp "$queue/.new.XXXXXX" 2>/dev/null); then
      exec {q}<"$new"
      flock "$q"
      chmod 0444 "$new"
      # named only once it is held: an unheld ticket counts as left behind
      ticket=$queue/$(date +%s%N).$$
      mv "$new" "$ticket"
    fi
    my_turn() {
      [ -n "$ticket" ] || return 0
      local t o
      for t in "$queue"/[0-9]*; do
        [ "$t" != "$ticket" ] || return 0
        { exec {o}<"$t"; } 2>/dev/null || continue
        if flock -n -s "$o"; then
          exec {o}<&-
          rm -f "$t" 2>/dev/null
        else
          exec {o}<&-
          return 1
        fi
      done
      return 0
    }
    while :; do
      if my_turn; then look=("${slots[@]}"); else look=(); fi
      for s in "${look[@]}"; do
        [ -r "$s" ] || continue
        exec {held}<"$s"
        if flock -n "$held"; then
          [ -z "$q" ] || { rm -f "$ticket"; exec {q}<&-; }
          [ "$said" = 0 ] || [ -z "${NIX_SLOT_STATUS:-}" ] || echo "got an eval slot $(date +%T)" >>"$NIX_SLOT_STATUS"
          # This shell holds the slot and waits for nix; nix and whatever
          # it leaves behind (ssh ControlMaster, daemonized helpers) never
          # get the lock's descriptor, so the slot is free the moment nix
          # exits. nix runs with a parent-death SIGTERM: a SIGTERM to this
          # wrapper ends nix, as with the plain exec'd nix before.
          NIX_SLOT_HELD=$s setpriv --pdeathsig TERM "$real" "$@" {held}<&-
          exit $?
        fi
        exec {held}<&-
      done
      waiting
      if [ -n "$q" ]; then sleep 0.2 {q}<&-; else sleep 0.2; fi
    done
  fi
fi
exec "$real" "$@"
