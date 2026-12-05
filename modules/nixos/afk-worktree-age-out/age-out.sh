# afk-worktree-age-out [--dry-run] [--days N] [user...]: delete each
# afk/omp worktree (a top-level entry of ~/.omp/wt or
# ~/.omp/profiles/<p>/wt, afk's profile is `afk`) of every user with a
# home on this machine (or the named users) once nothing inside it changed
# for N days (default $AFK_WORKTREE_MAX_AGE_DAYS). Dave (2026-12-05): afk
# worktrees older than 14 days may always go; nothing else removed them
# (hundreds of ~5G trees per user).
#
# What omp puts there (omp's cli/worktree-cli.ts, `omp worktree clear`):
#   - task-isolation dirs t<digest>/ with an owner marker
#     .omp-isolation-owner.json ({pid, startToken}) and the checkout in
#     m/ (legacy merged/) whose .git is a private, detached repo: no
#     other repo's metadata names it, deleting the dir is all omp does.
#   - PR-checkout worktrees: a .git FILE (gitdir: <repo>/.git/worktrees/
#     <name>); also nested one level in legacy <project>/<branch> dirs.
#     After the delete, `git worktree prune` in each such repo drops the
#     stale .git/worktrees/<name> entry, as omp's clear does.
# Kept, whatever their age: an entry some process has as its cwd or root,
# an isolation dir whose owner process still runs (pid alive with the
# recorded start token), one with omp's
# retained-mount or ovnfs record (only omp can tear those down: `omp
# worktree clear`), and any entry with another filesystem mounted below.
#
# Age = newest ctime in the whole tree (../entity-storage/age-out-lib.sh,
# shared with the ~/scratch age-out): whole entries or nothing. Runs as
# root to see every home, but each delete and prune runs as the user who
# owns the wt dir (runuser; so does every read of a file in it), never
# follows symlinks (find -P, rm -r does not, a wt dir or entry that is a
# symlink is skipped) and never leaves
# the filesystem (-xdev, --one-file-system). Each deletion is logged with
# size and newest change time.

days=${AFK_WORKTREE_MAX_AGE_DAYS:-14}
age_out_parse_args "$@"
age_out_load_mounts

# Users: the named ones, else every account whose home exists.
homes=()
owners=()
while IFS=: read -r name _ _ _ _ home _; do
  if [ ${#args[@]} -gt 0 ]; then
    want=0
    for a in "${args[@]}"; do [ "$a" = "$name" ] && want=1; done
    [ "$want" = 1 ] || continue
  fi
  [ -n "$home" ] && [ "$home" != / ] && [ -d "$home/.omp" ] && [ ! -L "$home/.omp" ] || continue
  homes+=("$home")
  owners+=("$name")
done < <(getent passwd)

# used CANONICAL_PATH: some process has its cwd or root in it (a session
# parked there; a pid namespace hiding an owner's pid). Read fresh right
# before each delete: the first run takes hours.
used() {
  local t
  while IFS= read -r t; do
    case $t in "$1" | "$1"/*) return 0 ;; esac
  done < <(find /proc -mindepth 2 -maxdepth 2 \( -name cwd -o -name root \) -printf '%l\n' 2>/dev/null || true)
  return 1
}

# as_user OWNER CMD...: CMD as OWNER, 10 s at most, without a PAM session
# (setpriv: no journal noise per call). For every read of a path the user
# controls: a FIFO or a link to /dev/zero must neither stall nor bloat
# this root job, nor reveal root's files.
as_user() {
  local u=$1
  shift
  timeout 10 setpriv --reuid="$u" --regid="$(id -g "$u")" --init-groups -- "$@"
}

# user_read OWNER FILE: the file's first 64K, read as its owner.
user_read() {
  as_user "$1" head -c 65536 -- "$2" 2>/dev/null || true
}

# owner_alive OWNER DIR: the isolation's owner process still runs, or its
# marker is something odd (a link, a FIFO): kept then, fail safe.
owner_alive() {
  local f=$2/.omp-isolation-owner.json pid token cur stat json
  if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then
    return 0
  fi
  [ -f "$f" ] || return 1
  json=$(user_read "$1" "$f")
  pid=$(jq -r '.pid // empty' <<<"$json" 2>/dev/null) || return 1
  token=$(jq -r '.startToken // empty' <<<"$json" 2>/dev/null) || true
  case $pid in '' | *[!0-9]*) return 1 ;; esac
  stat=$(cat "/proc/$pid/stat" 2>/dev/null) || return 1
  [ -n "$token" ] || return 0
  # starttime: field 22, the 20th after the last ')'.
  cur=$(printf '%s' "${stat##*) }" | awk '{ print $20 }')
  [ "$cur" = "$token" ]
}

# git_dirs OWNER ENTRY: the common git dirs of the PR-checkout worktrees
# at ENTRY or one level below (legacy nesting), one per line. A relative
# gitdir (worktree.useRelativePaths) is relative to the .git file's dir.
git_dirs() {
  local f gd
  while IFS= read -r -d '' f; do
    gd=$(user_read "$1" "$f" | sed -n '/^gitdir:[[:space:]]*/{s///;p;q}') || true
    case $gd in */worktrees/*) ;; *) continue ;; esac
    case $gd in /*) ;; *) gd=$(dirname -- "$f")/$gd ;; esac
    gd=${gd%/worktrees/*}
    # Resolved now (a relative path through the entry dies with it), as
    # the owner: the path is theirs.
    # shellcheck disable=SC2016
    as_user "$1" "$BASH" -c '[ -f "$1/HEAD" ] && realpath -e -- "$1"' _ "$gd" 2>/dev/null || true
  done < <(find "$2" -mindepth 1 -maxdepth 2 -xdev -name .git -type f -print0 2>/dev/null)
}

failed=0
for i in "${!homes[@]}"; do
  home=${homes[$i]}
  # /proc shows canonical paths; the passwd home may go through a link.
  real_home=$(realpath -e -- "$home" 2>/dev/null) || continue
  kept=0 deleted=0 freed=0
  for wt in "$home"/.omp/wt "$home"/.omp/profiles/*/wt; do
    [ -d "$wt" ] && [ ! -L "$wt" ] && [ ! -L "$(dirname "$wt")" ] || continue
    owner=$(stat -c %U -- "$wt" 2>/dev/null) || continue
    if [ "$owner" != "${owners[$i]}" ]; then
      echo "${owners[$i]}: SKIPPED $(printf '%q' "$wt"): owned by $owner"
      continue
    fi
    dev=$(stat -c %d -- "$wt" 2>/dev/null) || continue
    while IFS= read -r -d '' entry; do
      edev=$(stat -c %d "$entry" 2>/dev/null) || continue
      if [ "$edev" != "$dev" ] || has_mount_below "$entry"; then
        echo "$owner: KEPT (another filesystem below): $(printf '%q' "$entry")"
        kept=$((kept + 1))
        continue
      fi
      if [ -L "$entry" ] || [ ! -d "$entry" ]; then
        kept=$((kept + 1))
        continue
      fi
      if tree_fresh "$entry"; then
        kept=$((kept + 1))
        continue
      fi
      tree_age "$entry"
      if [ -z "${newest:-}" ] || [ "$newest" -ge "$cutoff" ]; then
        kept=$((kept + 1))
        continue
      fi
      name=$(printf '%q' "$entry")
      when=$(date -d "@$newest" +%F)
      if used "$real_home${entry#"$home"}"; then
        echo "$owner: KEPT (a process works in it): $name newest=$when"
        kept=$((kept + 1))
        continue
      fi
      if owner_alive "$owner" "$entry"; then
        echo "$owner: KEPT (owner process still runs, or odd owner marker): $name newest=$when"
        kept=$((kept + 1))
        continue
      fi
      if [ -e "$entry/.omp-retained-backend.json" ] || [ -L "$entry/.omp-retained-backend.json" ] ||
        [ -e "$entry/.omp-ovnfs-checkout.json" ] || [ -L "$entry/.omp-ovnfs-checkout.json" ]; then
        echo "$owner: KEPT (needs omp's teardown, run \`omp worktree clear\` as $owner): $name newest=$when"
        kept=$((kept + 1))
        continue
      fi
      mapfile -t repos < <(git_dirs "$owner" "$entry")
      age=$(((now - newest) / 86400))
      if [ "$dry_run" = 1 ]; then
        echo "$owner: WOULD DELETE $name size=$(numfmt --to=iec "${size:-0}") newest=$when age=${age}d"
      elif runuser -u "$owner" -- rm -rf --one-file-system -- "$entry" 2>/dev/null ||
        # Read-only dirs inside (module caches, store copies): make them
        # writable for the owner, then again. chmod -R skips symlinks.
        { runuser -u "$owner" -- chmod -R u+rwx -- "$entry" &&
          runuser -u "$owner" -- rm -rf --one-file-system -- "$entry"; }; then
        echo "$owner: deleted $name size=$(numfmt --to=iec "${size:-0}") newest=$when age=${age}d"
        for r in "${repos[@]}"; do
          if runuser -u "$owner" -- env HOME="$home" git --git-dir="$r" worktree prune; then
            echo "$owner: pruned worktree metadata in $(printf '%q' "$r")"
          else
            # e.g. a shared repo the owner cannot write: not this job's
            # failure, the worktree itself is gone.
            echo "$owner: WARNING: could not prune worktrees of $(printf '%q' "$r")"
          fi
        done
      else
        echo "$owner: ERROR deleting $name (newest=$when)"
        failed=1
        continue
      fi
      deleted=$((deleted + 1))
      freed=$((freed + ${size:-0}))
    done < <(find "$wt" -mindepth 1 -maxdepth 1 -print0)
  done
  [ $((deleted + kept)) -gt 0 ] || continue
  verb=deleted
  [ "$dry_run" = 0 ] || verb="would delete"
  echo "${owners[$i]}: $verb $deleted worktrees ($(numfmt --to=iec "$freed")), kept $kept"
done
exit "$failed"
