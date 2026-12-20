# agave-fleet-behind [MACHINE...]: which machines a deploy of GitHub's
# main would change. Agave's agent runs it before offering a deploy on its
# own (skills/fleet-deploy, "After a merge"): Hermes' nightly deploy ships
# main to every machine, so most merged commits are on the machines (or
# change nothing there) before Agave would ask.
#
# Per machine, read-only: main's system (evaluated from a throwaway
# worktree of remote/main, after a fetch) against the machine's running
# and booted systems, over its tunnel. One line per machine:
#   <m> up-to-date        runs main's system (and booted it)
#   <m> reboot-pending    runs main's system, booted older boot parts (a
#                         server: a deploy reboots it; a laptop: Dave
#                         restarts it, so it is not listed as behind)
#   <m> behind            runs another system: a deploy would change it
#   <m> unknown           offline, or main did not evaluate for it
# then `behind: <m>...` (all but up-to-date). Exit 0 when that list is
# empty, 1 otherwise, 2 on usage/git errors. A secret rotated without a
# commit changes no system: the deploy itself notices that (it compares
# the secrets too). Commits that change no machine's system (docs,
# skills) leave every machine up-to-date.
set -u
fleet=${AGAVE_FLEET_DIR:-$HOME/fleet}
nix=${AGAVE_FLEET_NIX:-nix}
fleet_machines=" @machines@ "
# shellcheck disable=SC2086 # one word per machine
[ $# -gt 0 ] || set -- $fleet_machines
cd "$fleet" || { echo "agave-fleet-behind: no fleet at $fleet" >&2; exit 2; }
git fetch -q remote "+refs/heads/main:refs/remotes/remote/main" 2>/dev/null ||
  echo "agave-fleet-behind: fetching GitHub's main failed; using the last known remote/main" >&2
main=$(git rev-parse -q --verify "refs/remotes/remote/main^{commit}") ||
  { echo "agave-fleet-behind: no remote/main" >&2; exit 2; }
wt=$(mktemp -d "${TMPDIR:-/tmp}/agave-fleet-behind.XXXXXX")
trap 'git worktree remove --force "$wt" >/dev/null 2>&1; git worktree prune' EXIT
git worktree add -q --detach "$wt" "$main" || { echo "agave-fleet-behind: worktree failed" >&2; exit 2; }
echo "main ${main:0:12}"
behind=()
# shellcheck disable=SC2016 # expands on the machine
facts='c=$(readlink -f /run/current-system) b=$(readlink -f /run/booted-system)
echo "$c $b"
# booted an older system: a reboot owed only if its boot parts differ
# (the fleet rule, ../restart-needed); a check that cannot run counts as owed
if [ "$c" != "$b" ]; then
  r=/run/current-system/sw/bin/restart-needed
  if [ ! -x "$r" ]; then :; elif "$r" --why "$b" "$c" >/dev/null 2>&1; then :; elif [ "$?" = 1 ]; then echo same-boot-parts; fi
fi'
for m in "$@"; do
  case $fleet_machines in *" $m "*) ;; *) echo "$m unknown (not a fleet machine)"; behind+=("$m"); continue ;; esac
  out=$("$nix" eval --raw "$wt#nixosConfigurations.$m.config.system.build.toplevel.outPath" 2>/dev/null) ||
    { echo "$m unknown (main did not evaluate for it)"; behind+=("$m"); continue; }
  cb=$(timeout 25 ssh -o BatchMode=yes -o ConnectTimeout=10 "$m" bash -s <<<"$facts" 2>/dev/null) ||
    { echo "$m unknown (offline)"; behind+=("$m"); continue; }
  sys=$(head -n 1 <<<"$cb")
  case $sys in
    "$out $out") echo "$m up-to-date" ;;
    "$out "*)
      if grep -qx same-boot-parts <<<"$cb"; then
        echo "$m up-to-date (booted an older system with the same kernel, initrd, modules and params)"
      else
        case $m in
          amy | joy) # auto-deploy's `laptops` (never rebooted by a deploy)
            echo "$m reboot-pending (a laptop: Dave restarts it; a deploy can't help)" ;;
          *) echo "$m reboot-pending (runs main, booted older boot parts)"; behind+=("$m") ;;
        esac
      fi
      ;;
    *) echo "$m behind (runs ${sys%% *})"; behind+=("$m") ;;
  esac
done
echo "behind: ${behind[*]:-none}"
[ ${#behind[@]} = 0 ]
