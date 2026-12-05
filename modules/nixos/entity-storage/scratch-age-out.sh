# entity-storage-scratch-age-out [--dry-run] [--days N] [user...]: delete
# each top-level entry of a managed user's ~/scratch (their scratch
# dataset) once nothing inside it changed for N days (default
# $SCRATCH_MAX_AGE_DAYS). ~/scratch is temporary by design (Dave,
# 2026-12-05); long-lived data belongs in the home (backed up, quota'd).
#
# Whole entries or nothing: an entry's age is the NEWEST change time of
# anything in its tree (./age-out-lib.sh, shared with afk's worktree
# age-out), so a live project is never half-deleted (tmpfiles' per-file
# aging would break working trees). A plain file or symlink at the top
# level counts by its own ctime.
#
# Never follows symlinks (find -P, rm doesn't), works from ~/scratch
# opened as the cwd (no path through the user's home after that check),
# never crosses into another filesystem: ~/scratch must be the user's
# scratch dataset itself, an entry on another device is skipped, and an entry with
# anything mounted below it is skipped whole. Never deleted: the bind
# sources .cache, .containers and .sbox-state at the top (mounted at
# ~/.cache and co.; their contents are the tools' to manage). Each
# deletion is logged with its size and newest change time.

days=${SCRATCH_MAX_AGE_DAYS:-15}
age_out_parse_args "$@"

if [ ${#args[@]} -gt 0 ]; then
  users=("${args[@]}")
else
  mapfile -t users < <(jq -r '.users | keys[]' "$config")
fi

age_out_load_mounts

failed=0
for user in "${users[@]}"; do
  if ! is_managed "$user"; then
    echo "$user: not in hyper.entityStorage.users"
    failed=1
    continue
  fi
  home=$(user_field "$user" home)
  dir=$home/scratch
  ds=$scratch_parent/$user
  # Everything below works relative to ~/scratch opened on fd 4 and made
  # the cwd (common.sh, "Below a home"): the home is the user's, so the
  # path $dir may be swapped for a symlink (to /etc) at any moment.
  if ! { exec 3<"$home/." && open_mount 4 "/proc/self/fd/3/scratch" 3 "$ds" && cd -P /proc/self/fd/4; }; then
    echo "$user: SKIPPED: $dir is not $ds"
    exec 3<&- 4<&-
    continue
  fi
  dev=$(stat -c %d .)
  kept=0 deleted=0 freed=0
  while IFS= read -r -d '' rel; do
    entry=./${rel#./}
    # The bind sources of ~/.cache and co. (./reconcile.sh) stay.
    for b in "${bind_srcs[@]}"; do
      [ "$entry" != "./$b" ] || continue 2
    done
    # Gone meanwhile (its owner deleted it): nothing to do.
    edev=$(stat -c %d "$entry" 2>/dev/null) || continue
    if [ "$edev" != "$dev" ] || has_mount_below "$dir/${entry#./}"; then
      echo "$user: KEPT (another filesystem below): $(printf '%q' "$dir/${entry#./}")"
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
    when=$(date -d "@$newest" +%F)
    name=$(printf '%q' "$dir/${entry#./}")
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
  done < <(find . -mindepth 1 -maxdepth 1 -print0)
  cd /
  exec 3<&- 4<&-
  verb=deleted
  [ "$dry_run" = 0 ] || verb="would delete"
  echo "$user: $verb $deleted entries ($(numfmt --to=iec "$freed")), kept $kept"
done
exit "$failed"
