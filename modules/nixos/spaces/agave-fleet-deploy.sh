# agave-fleet-deploy MACHINE...: Agave's `clan machines update`
# (./agave-fleet-deploy.nix, header). Runs as the tenant, in its fleet
# (Agave's working copy of hyperconfig, remote `remote` = GitHub).
#
# 1. Only what is on GitHub's main is deployed. Commits of the working copy
#    that are not on main yet are pushed first (a fast-forward, never a
#    force; the force-push check of `git` runs). A working copy that
#    diverged from main (someone else pushed meanwhile) is refused: let
#    Agave's sync merge first, then deploy again.
# 2. Each machine through `auto-deploy apply` (the same tool as Hermes'):
#    switch; a server whose boot parts change: reboot when its root unlocks
#    on its own and this main did not fail to boot there before, else
#    REBOOT-NEEDED-MANUAL; laptops (amy, joy) switch, or
#    get main as their next start when the live switch is refused (`boot`:
#    nothing activated or rebooted, Dave restarts them);
#    som last, detached (its activation restarts this container).
#    A machine another deployer holds right now waits (up to 1 h); one that
#    already runs this main or got a newer one is skipped (auto-deploy's
#    exit 10, before any lock, build or write) and counts as done: a stale
#    confirm card or a deploy of commits Hermes' nightly run already
#    shipped is a clean no-op.
# Exit: 0 every machine done (or skipped as newer, or a laptop that has main
# as its next start), else the first
# failure's code. Machine names: any of the fleet's, in any order.
fleet=${AGAVE_FLEET_DIR:-$HOME/fleet}
cd "$fleet" || { echo "agave-fleet-deploy: no fleet at $fleet" >&2; exit 2; }
mkdir -p "$HOME/.cache/agave-fleet-deploy"

machines=()
while [ $# -gt 0 ]; do
  case $1 in
    --*) echo "agave-fleet-deploy: ignoring clan option $1 (the deploy decides build and target hosts itself)" >&2
         case $1 in --*=*) ;; --debug | --no-sandbox | --upload-inputs) ;; *) shift ;; esac ;;
    *) machines+=("$1") ;;
  esac
  shift
done
[ ${#machines[@]} -gt 0 ] || { echo "usage: clan machines update MACHINE..." >&2; exit 2; }
# som runs this container: its switch ends the run. Upstream's recipes
# call clan once per machine, in the order given, so som in a list would
# cut off the machines after it: som only in a run of its own.
if [ ${#machines[@]} -gt 1 ]; then
  for m in "${machines[@]}"; do
    [ "$m" != som ] || { echo "agave-fleet-deploy: deploy som in a run of its own, after the others (its switch restarts Agave); nothing deployed" >&2; exit 2; }
  done
fi
# ... and the recipes' own list (`agave-recipes deploy --machine som
# --machine vit` calls this once per machine): som only when it is the
# last machine there, so nothing comes after it
if [ "${machines[0]}" = som ]; then
  p=$PPID
  for _ in 1 2 3 4 5 6; do
    [ -r "/proc/$p/cmdline" ] || break
    mapfile -d '' argv <"/proc/$p/cmdline"
    if [[ " ${argv[*]} " == *" deploy "* ]] && [[ "${argv[*]}" == *agave-recipes* ]]; then
      lastm=''
      for ((k = 0; k + 1 < ${#argv[@]}; k++)); do
        [ "${argv[$k]}" != --machine ] || lastm=${argv[$((k + 1))]}
      done
      if [ -n "$lastm" ] && [ "$lastm" != som ]; then
        echo "agave-fleet-deploy: som comes before $lastm in this deploy; som's switch restarts Agave and would cut the rest off. Deploy the others, then som alone (--machine som). Nothing deployed." >&2
        exit 2
      fi
      break
    fi
    p=$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null) || break
    [ "${p:-1}" -gt 1 ] || break
  done
fi

# Upstream's `agave-recipes deploy` reboots a machine on its own (plain
# `systemctl reboot`, laptops too, no Tang check) when clan's output says
# "blocked by switch inhibitors". Reboots are this deploy's decision
# (auto-deploy's rules), so that phrase never reaches it.
exec > >(sed -u 's/blocked by switch inhibitors/held by switch-inhibitors/g') 2>&1

# 1. main = what gets deployed
git fetch -q remote "+refs/heads/main:refs/remotes/remote/main" || { echo "agave-fleet-deploy: fetching GitHub's main failed" >&2; exit 1; }
main=$(git rev-parse refs/remotes/remote/main)
head=$(git rev-parse HEAD)
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "agave-fleet-deploy: the working copy has uncommitted changes; commit them first (only what is pushed to main is deployed)" >&2
  exit 1
fi
if [ "$head" != "$main" ]; then
  if git merge-base --is-ancestor "$head" "$main"; then
    echo "agave-fleet-deploy: GitHub's main is ahead of this working copy; deploying main ($main). Agave's sync brings those commits here." >&2
  elif git merge-base --is-ancestor "$main" "$head"; then
    echo "agave-fleet-deploy: pushing $(git rev-list --count "$main..$head") commit(s) to GitHub's main first"
    git push remote "HEAD:refs/heads/main" || { echo "agave-fleet-deploy: the push was refused; nothing deployed" >&2; exit 1; }
    git fetch -q remote "+refs/heads/main:refs/remotes/remote/main"
    main=$(git rev-parse refs/remotes/remote/main)
    [ "$main" = "$head" ] || { echo "agave-fleet-deploy: GitHub's main is $main after the push, not $head; nothing deployed" >&2; exit 1; }
  else
    echo "agave-fleet-deploy: this working copy and GitHub's main have diverged (someone pushed meanwhile). Let Agave's sync merge (or merge remote/main), then deploy again. Nothing deployed." >&2
    exit 1
  fi
fi
export AUTO_DEPLOY_REV=$main
echo "agave-fleet-deploy: deploying main $main"

# 2. som last
ordered=()
for m in "${machines[@]}"; do [ "$m" = som ] || ordered+=("$m"); done
for m in "${machines[@]}"; do [ "$m" != som ] || ordered+=(som); done

first=0
for m in "${ordered[@]}"; do
  detach=()
  [ "$m" = som ] && detach=(--detach)
  echo "=== $m"
  rc=0 action=switch
  # another deployer on the machine: wait (cheaply: the lease alone, each
  # second) up to an hour, then deploy
  end=$(($(date +%s) + 3600)) said=''
  while :; do
    auto-deploy apply "$m" "$action" "${detach[@]}"
    rc=$?
    if [ "$rc" = 3 ] && [ "$action" = switch ] && [ "$m" != amy ] && [ "$m" != joy ]; then
      echo "agave-fleet-deploy: $m needs a reboot for this change (kernel, initrd, modules or a live switch that would cut it off): rebooting it the safe way"
      action=reboot
      continue
    fi
    if [ "$rc" = 3 ] && [ "$action" = switch ]; then
      echo "agave-fleet-deploy: $m is a laptop and can't take this change while it runs: setting main as its next start"
      action=boot
      continue
    fi
    [ "$rc" = 75 ] || break
    [ -n "$said" ] || { echo "agave-fleet-deploy: $m is being deployed by another deployer; waiting (up to 1 h)"; said=1; }
    while [ "$(date +%s)" -lt "$end" ] &&
      timeout 20 ssh -n -o BatchMode=yes "$m" fleet-deploy-guard status 2>/dev/null | grep -q '^lease-active=hermes'; do
      sleep 1
    done
    # busy without a lease (a switch goes on, or a newer main was claimed
    # there): again after a pause, with main as it is then
    for _ in $(seq 30); do [ "$(date +%s)" -ge "$end" ] || sleep 1; done
    [ "$(date +%s)" -lt "$end" ] || break
    ! git fetch -q remote "+refs/heads/main:refs/remotes/remote/main" || AUTO_DEPLOY_REV=$(git rev-parse refs/remotes/remote/main)
    # which may need no reboot
    action=switch
  done
  if [ "$action" = boot ]; then
    case $rc in
      0 | 10) echo "agave-fleet-deploy: $m RESTART-PENDING: a laptop is never rebooted by a deploy; main (or a newer one) is set as its next start and it runs the old system until Dave restarts it. Tell Dave."; rc=0 ;;
      *) echo "agave-fleet-deploy: $m held: a laptop that needs a restart for this change, but main could not be confirmed as its next start (auto-deploy exit $rc, see above), so a restart may not bring it. Tell Dave." ;;
    esac
    [ "$first" != 0 ] || first=$rc
    continue
  fi
  case $rc in
    0) echo "agave-fleet-deploy: $m done" ;;
    10) echo "agave-fleet-deploy: $m already runs this main or a newer one (deployed by Agave or Hermes' nightly deploy; a laptop may have it as its next start, see above): nothing to do, nothing changed"; rc=0 ;;
    7) echo "agave-fleet-deploy: $m REBOOT-NEEDED-MANUAL: its disk would wait for a passphrase, its Tang peer is busy, or this main failed to boot there before (which: see above); nothing changed. Tell Dave." ;;
    *) echo "agave-fleet-deploy: $m failed (auto-deploy exit $rc: 4 not back, 5 other generation, 6 new failed units, 9 corrupt store paths, 11 its guard rolled a deploy back, 75 still busy)" ;;
  esac
  [ "$first" != 0 ] || first=$rc
done
exit "$first"
