# agave-fleet-follow-main: after a force-push of GitHub's main (detected by
# ./agave-fleet-gate.sh, which leaves ~/.cache/agave-fleet-gate/force-pushed
# = "<old main> <new main>"), move Agave's working copy onto the new main
# and keep Agave's own commits (./agave-fleet-deploy.nix, header).
#
# Runs as the tenant, under Agave's own remote lock (~/.fleet-remote.lock,
# internal/priv/remote.go), so no sync runs meanwhile. Own commits = those
# in HEAD that neither the old nor the new main holds and that are not the
# sync's merges; they are cherry-picked onto the new main in a throwaway
# worktree, and only a clean result replaces the working copy. The state
# before is kept at refs/agave/before-force-push. Uncommitted changes or a
# conflict: nothing is changed, the marker stays (every GitHub connection
# keeps failing with the note), and the note says what the agent does.
set -u
fleet=${AGAVE_FLEET_DIR:-$HOME/fleet}
gate=$HOME/.cache/agave-fleet-gate
merge_subject="remote: merge the commits made in the repository"
[ -e "$gate/force-pushed" ] || exit 0
read -r old new <"$gate/force-pushed" || exit 0
note() { echo "$*" >"$gate/note"; echo "agave-fleet-follow-main: $*"; }
cd "$fleet" || exit 0

exec 9>"$HOME/.fleet-remote.lock"
flock -w 600 9 || { echo "Agave's sync holds its lock for 10 min; trying again later"; exit 75; }

git cat-file -e "$new^{commit}" || { note "the new main $new is not here; run: git fetch remote"; exit 1; }
if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
  note "uncommitted changes in the working copy; commit or stash them, then: systemctl start agave-fleet-follow-main (or ask the agent to rebase its commits onto remote/main and remove ~/.cache/agave-fleet-gate/force-pushed)"
  exit 1
fi
for f in MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD; do
  [ ! -e "$(git rev-parse --git-path "$f")" ] || { note "a $f is in progress in the working copy; finish or abort it"; exit 1; }
done
head=$(git rev-parse HEAD)
git update-ref -m "agave-fleet: before following the force-pushed main" refs/agave/before-force-push "$head"

own=()
# not own: what the old or new main holds, and whatever the last fetch
# brought (the tracking ref, which may be past the gate's last look)
excl=("^$new" "^$old")
t=$(git rev-parse -q --verify refs/remotes/remote/main) && excl+=("^$t")
while read -r c; do
  [ -n "$c" ] || continue
  if [ "$(git log -1 --format=%s "$c")" = "$merge_subject" ]; then continue; fi
  own+=("$c")
done < <(git rev-list --reverse --no-merges "$head" "${excl[@]}" --not --remotes=remote)

target=$new
if [ ${#own[@]} -gt 0 ]; then
  wt=$(mktemp -d "$HOME/.follow-main.XXXXXX")
  rmdir "$wt"
  trap 'git worktree remove --force "$wt" >/dev/null 2>&1; git worktree prune' EXIT
  git worktree add -q --detach "$wt" "$new" || { note "could not make a worktree"; exit 1; }
  if ! git -C "$wt" cherry-pick --allow-empty --keep-redundant-commits "${own[@]}" >/dev/null 2>&1; then
    git -C "$wt" cherry-pick --abort >/dev/null 2>&1
    note "Agave's own commits ${own[*]} do not apply onto the new main $new (a conflict). The agent rebases them by hand: git rebase --onto remote/main $old, then removes ~/.cache/agave-fleet-gate/force-pushed. The old state: refs/agave/before-force-push."
    exit 1
  fi
  target=$(git -C "$wt" rev-parse HEAD)
fi
git reset -q --hard "$target"
git update-ref refs/remotes/remote/main "$new"
echo "$new" >"$gate/last.tmp" && mv "$gate/last.tmp" "$gate/last"
rm -f "$gate/force-pushed" "$gate/note"
echo "agave-fleet-follow-main: the working copy follows the new main $new with ${#own[@]} own commit(s) on top (was $head, kept at refs/agave/before-force-push)"
