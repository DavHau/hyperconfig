# entity-storage-scratch-age-out [--dry-run] [--days N] [user...]: delete
# each top-level entry of a managed user's ~/scratch (their scratch
# dataset) once nothing inside it changed for N days (default
# $SCRATCH_MAX_AGE_DAYS). ~/scratch is temporary by design (Dave,
# 2026-12-05); long-lived data belongs in the home (backed up, quota'd).
#
# Whole entries or nothing: an entry's age is the NEWEST change time of
# anything in its tree, so a live project is never half-deleted (tmpfiles'
# per-file aging would break working trees). Change time (ctime), not
# mtime: it is never older than mtime and can't be set back, so a tree
# unpacked today with old mtimes (tar, rsync -t, cp -p) counts as new.
# A plain file or symlink at the top level counts by its own ctime.
#
# Never follows symlinks (find -P, rm doesn't), never crosses into
# another filesystem: ~/scratch must be the user's scratch dataset
# itself, an entry on another device is skipped, and an entry with
# anything mounted below it is skipped whole. Each deletion is logged
# with its size and newest change time.

dry_run=0
days=${SCRATCH_MAX_AGE_DAYS:-30}
args=()
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) dry_run=1 ;;
    --days)
      days=$2
      shift
      ;;
    *) args+=("$1") ;;
  esac
  shift
done
case $days in
  '' | 0 | *[!0-9]*)
    echo "--days needs a whole number of at least 1" >&2
    exit 2
    ;;
esac

now=$(date +%s)
cutoff=$((now - days * 86400))

if [ ${#args[@]} -gt 0 ]; then
  users=("${args[@]}")
else
  mapfile -t users < <(jq -r '.users | keys[]' "$config")
fi

# Every mount target on the host, read once per run (a mount added later
# still stops find -xdev and rm --one-file-system): an entry with one
# below it is left alone whole. findmnt -r escapes blanks and the like
# as \xNN; printf %b turns them back into the real path.
mounts=()
while IFS= read -r m; do
  mounts+=("$(printf '%b' "$m")")
done < <(findmnt -rn -o TARGET)

has_mount_below() {
  local p=$1 m
  for m in "${mounts[@]}"; do
    case $m in "$p"/*) return 0 ;; esac
  done
  return 1
}

failed=0
for user in "${users[@]}"; do
  if ! is_managed "$user"; then
    echo "$user: not in hyper.entityStorage.users"
    failed=1
    continue
  fi
  dir=$(user_field "$user" home)/scratch
  ds=$scratch_parent/$user
  if [ -L "$dir" ] || [ "$(findmnt -n -o SOURCE --mountpoint "$dir" 2>/dev/null)" != "$ds" ]; then
    echo "$user: SKIPPED: $dir is not $ds"
    continue
  fi
  dev=$(stat -c %d "$dir")
  kept=0 deleted=0 freed=0
  while IFS= read -r -d '' entry; do
    # Gone meanwhile (its owner deleted it): nothing to do.
    edev=$(stat -c %d "$entry" 2>/dev/null) || continue
    if [ "$edev" != "$dev" ] || has_mount_below "$entry"; then
      echo "$user: KEPT (another filesystem below): $(printf '%q' "$entry")"
      kept=$((kept + 1))
      continue
    fi
    # Newest ctime in the tree, the entry itself included, and its
    # allocated size, in one walk; -xdev and -P (the default) keep find on
    # this filesystem and off symlink targets. Files vanishing mid-walk
    # (live builds) make find exit non-zero: not an error here.
    read -r newest size < <(find "$entry" -xdev -ignore_readdir_race -printf '%C@ %b\n' 2>/dev/null |
      awk '{ t = int($1); s += $2 * 512 } t > m { m = t } END { if (NR) print m, s }' || true) || true
    if [ -z "${newest:-}" ] || [ "$newest" -ge "$cutoff" ]; then
      kept=$((kept + 1))
      continue
    fi
    when=$(date -d "@$newest" +%F)
    name=$(printf '%q' "$entry")
    if [ "$dry_run" = 1 ]; then
      echo "$user: WOULD DELETE $name size=$(numfmt --to=iec "${size:-0}") newest=$when"
    elif rm -rf --one-file-system -- "$entry"; then
      echo "$user: deleted $name size=$(numfmt --to=iec "${size:-0}") newest=$when"
    else
      echo "$user: ERROR deleting $name (newest=$when)"
      failed=1
      continue
    fi
    deleted=$((deleted + 1))
    freed=$((freed + ${size:-0}))
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
  verb=deleted
  [ "$dry_run" = 0 ] || verb="would delete"
  echo "$user: $verb $deleted entries ($(numfmt --to=iec "$freed")), kept $kept"
done
exit "$failed"
