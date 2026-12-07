# scratch-dirs-age-out [--dry-run] [--days N] [dir...]: delete each
# top-level entry of the scratch directories (hyper.entityStorage.
# scratchDirs, globs, or the named dirs) once nothing in its tree was
# changed or read for N days (default $SCRATCH_MAX_AGE_DAYS). The same
# rule as ~/scratch on the ZFS hosts (./scratch-age-out.sh), for plain
# directories on any filesystem (vit's ext4): scratch is what can be
# re-created (job dirs, caches, downloaded models), never backed up.
#
# Age: newest ctime anywhere in the tree (./age-out-lib.sh) AND newest
# atime of its regular files: a model or venv that is only read (loaded
# by a job, imported by a server) counts as in use. Directory atimes are
# ignored (this job's own walk updates them). With relatime the atime
# moves at most once a day, enough for a limit in days; on a noatime
# mount only changes count.
#
# Kept, whatever their age: an entry a process uses (cwd, root, exe, an
# open file or a mapped library inside it; read fresh before each
# delete), one with another filesystem below it, a symlink at the top.
# The first hour after boot nothing is deleted: a lingering user service
# that runs out of an idle entry (a server in ~/jobs/<x>) may not have
# started yet (the timer's catch-up run right after a boot is a no-op;
# the next day's run deletes).
#
# Each delete runs as the owner of the scratch directory (runuser), never
# follows symlinks (find -P; rm does not) and never leaves the filesystem
# (-xdev, --one-file-system). A scratch directory that is a symlink, or
# whose parent is one, is skipped. Each deletion is logged with its size
# and last use.

days=${SCRATCH_MAX_AGE_DAYS:-15}
age_out_parse_args "$@"
age_out_load_mounts

if [ ${#args[@]} -gt 0 ]; then
  patterns=("${args[@]}")
else
  mapfile -t patterns < <(jq -r '.[]' "$SCRATCH_DIRS_CONFIG")
fi

# Boot grace: see the header.
grace=${SCRATCH_BOOT_GRACE_SEC:-3600}
up=$(cut -d. -f1 /proc/uptime)
if [ "$dry_run" = 0 ] && [ "$up" -lt "$grace" ]; then
  echo "up for ${up}s only: deleting nothing in the first ${grace}s after boot"
  exit 0
fi

# tree_read ENTRY: some regular file in ENTRY's tree was read since the
# cutoff.
tree_read() {
  [ -n "$(find "$1" -xdev -ignore_readdir_race -type f -newerat "@$cutoff" -print -quit 2>/dev/null || true)" ]
}

# last_read ENTRY: epoch of the newest file atime in ENTRY's tree.
last_read() {
  find "$1" -xdev -ignore_readdir_race -type f -printf '%A@\n' 2>/dev/null |
    awk '{ t = int($1) } t > m { m = t } END { print m + 0 }' || true
}

# used CANONICAL_PATH: some process has its cwd, root or executable in
# it, an open file or a mapped file (a venv's libraries).
used() {
  local t
  while IFS= read -r t; do
    case $t in "$1" | "$1"/*) return 0 ;; esac
  done < <(
    find /proc -mindepth 2 -maxdepth 2 \( -name cwd -o -name root -o -name exe \) -printf '%l\n' 2>/dev/null || true
    find /proc -mindepth 3 -maxdepth 3 -path '/proc/[0-9]*/fd/*' -printf '%l\n' 2>/dev/null || true
    awk '$6 ~ /^\// { print $6 }' /proc/[0-9]*/maps 2>/dev/null || true
  )
  return 1
}

failed=0
for pattern in "${patterns[@]}"; do
  for dir in $pattern; do
    # An unmatched glob stays literal: no such directory, nothing to do.
    [ -d "$dir" ] || continue
    # A glob expands names users chose (/home/u/omd2-*): any symlink on
    # the way, and the deletes would run as whoever owns its target.
    real=$(realpath -e -- "$dir" 2>/dev/null) || continue
    if [ -L "$dir" ] || [ "$real" != "$dir" ]; then
      echo "SKIPPED $(printf '%q' "$dir"): a symlink on the path"
      continue
    fi
    owner=$(stat -c %U -- "$dir") || continue
    # Below a home only its user's own dirs: the user can swap any
    # component after these checks, so the deletes must run as them.
    case $dir in
      /home/*/*)
        u=${dir#/home/}
        u=${u%%/*}
        if [ "$owner" != "$u" ]; then
          echo "SKIPPED $(printf '%q' "$dir"): owned by $owner, not $u"
          continue
        fi
        ;;
    esac
    # Deletes run as the owner: a component swapped for a symlink after
    # the check above then leads only where the owner may delete anyway.
    # As root only in a dir only root can rearrange (it and every parent
    # root's, not group- or world-writable: /var/lib/<service>).
    if [ "$owner" = root ]; then
      p=$dir safe=1
      while :; do
        [ "$(stat -c '%U' -- "$p")" = root ] && [ $((0$(stat -c '%a' -- "$p") & 022)) = 0 ] || safe=0
        [ "$p" != / ] || break
        p=$(dirname -- "$p")
      done
      if [ "$safe" = 0 ]; then
        echo "SKIPPED $(printf '%q' "$dir"): root's, below a dir others can write"
        continue
      fi
    fi
    dev=$(stat -c %d -- "$dir") || continue
    kept=0 deleted=0 freed=0
    while IFS= read -r -d '' entry; do
      edev=$(stat -c %d -- "$entry" 2>/dev/null) || continue
      if [ "$edev" != "$dev" ] || has_mount_below "$entry"; then
        echo "KEPT (another filesystem below): $(printf '%q' "$entry")"
        kept=$((kept + 1))
        continue
      fi
      if [ -L "$entry" ] || tree_fresh "$entry" || tree_read "$entry"; then
        kept=$((kept + 1))
        continue
      fi
      tree_age "$entry"
      if [ -z "${newest:-}" ] || [ "$newest" -ge "$cutoff" ]; then
        kept=$((kept + 1))
        continue
      fi
      read_at=$(last_read "$entry")
      [ "${read_at:-0}" -le "$newest" ] || newest=$read_at
      [ "$newest" -lt "$cutoff" ] || {
        kept=$((kept + 1))
        continue
      }
      name=$(printf '%q' "$entry")
      when=$(date -d "@$newest" +%F)
      # Files of another uid (root's, a container's subuids) the owner
      # can't delete: left alone, not a daily failure.
      if [ -n "$(find "$entry" -xdev -ignore_readdir_race ! -user "$owner" -print -quit 2>/dev/null || true)" ]; then
        echo "KEPT (files of another owner inside): $name last-use=$when"
        kept=$((kept + 1))
        continue
      fi
      if used "$real/${entry##*/}"; then
        echo "KEPT (a process uses it): $name last-use=$when"
        kept=$((kept + 1))
        continue
      fi
      if [ "$dry_run" = 1 ]; then
        echo "WOULD DELETE $name size=$(numfmt --to=iec "${size:-0}") last-use=$when owner=$owner"
      elif runuser -u "$owner" -- rm -rf --one-file-system -- "$entry" 2>/dev/null ||
        # Read-only dirs inside (module caches, store copies): writable
        # for the owner, then again. chmod -R skips symlinks.
        { runuser -u "$owner" -- chmod -R u+rwx -- "$entry" 2>/dev/null &&
          runuser -u "$owner" -- rm -rf --one-file-system -- "$entry"; }; then
        echo "deleted $name size=$(numfmt --to=iec "${size:-0}") last-use=$when"
      else
        echo "ERROR deleting $name (last-use=$when)"
        failed=1
        continue
      fi
      deleted=$((deleted + 1))
      freed=$((freed + ${size:-0}))
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
    [ $((deleted + kept)) -gt 0 ] || continue
    verb=deleted
    [ "$dry_run" = 0 ] || verb="would delete"
    echo "$(printf '%q' "$dir"): $verb $deleted entries ($(numfmt --to=iec "$freed")), kept $kept"
  done
done
exit "$failed"
