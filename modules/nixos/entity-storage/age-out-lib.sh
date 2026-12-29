# Shared by the whole-tree age-outs: entity-storage-scratch-age-out
# (./scratch-age-out.sh) and afk-worktree-age-out
# (../afk-worktree-age-out/age-out.sh). Both delete a top-level entry of a
# directory only when nothing in its tree changed for N days.
#
# An entry's age is the NEWEST change time (ctime) of anything in its
# tree, the entry itself included: ctime is never older than mtime and
# can't be set back, so a tree unpacked today with old mtimes (tar,
# rsync -t, cp -p) counts as new. find -P (the default) and -xdev keep the
# walk off symlink targets and other filesystems.

# age_out_parse_args "$@": --dry-run, --days N (default: what the caller
# put in `days` before), the rest into args; sets cutoff.
dry_run=0
days=15
args=()
age_out_parse_args() {
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) dry_run=1 ;;
      --days)
        days=${2:-}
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
}

# Every mount target on the host, as of the call (a mount added later still
# stops find -xdev, rm --one-file-system and ./tree-rm.py): an entry with one
# below it is left alone whole. findmnt -r escapes blanks and the like
# as \xNN; printf %b turns them back into the real path.
mounts=()
age_out_load_mounts() {
  local m
  mounts=()
  while IFS= read -r m; do
    mounts+=("$(printf '%b' "$m")")
  done < <(findmnt -rn -o TARGET)
}

has_mount_below() {
  local p=$1 m
  for m in "${mounts[@]}"; do
    case $m in "$p"/*) return 0 ;; esac
  done
  return 1
}

# tree_fresh ENTRY: something in ENTRY's tree changed since the cutoff.
# Stops at the first such file, so a live tree costs a short walk; an
# idle one is walked twice (here, then tree_age for its size), which only
# happens once per idle tree: it is deleted.
tree_fresh() {
  [ -n "$(find "$1" -xdev -ignore_readdir_race -newerct "@$cutoff" -print -quit 2>/dev/null || true)" ]
}

# tree_age ENTRY: sets newest (epoch of the newest ctime) and size
# (allocated bytes) of ENTRY's tree in one walk; newest is empty when the
# entry vanished. Files vanishing mid-walk (live builds) make find exit
# non-zero: not an error here.
tree_age() {
  newest='' size=''
  read -r newest size < <(find "$1" -xdev -ignore_readdir_race -printf '%C@ %b\n' 2>/dev/null |
    awk '{ t = int($1); s += $2 * 512 } t > m { m = t } END { if (NR) print m, s }' || true) || true
}
