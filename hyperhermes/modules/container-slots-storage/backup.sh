# slot-backup has-data|prepare|finish <slot> <root dataset> | check [<slot> <root dataset>]...
#
# The snapshot side of ./backup.nix, as host root. At most one snapshot per
# slot, <dataset>@slot-backup-<slot>; its full name is on disk before it is
# made, so whatever ends a run, `finish` or the next `check` removes it.
#
# has-data  before every run: exit 1 (systemd: skip it) while the slot has no
#           root yet
# prepare   in the job's mount namespace: snapshot, mounted read-only there
#           (the mount ends with the job); prints the slot's root in it
# finish    after every run: notes a success, removes the snapshot
# check     removes snapshots no running job uses, writes the metrics

containers=${SLOT_BACKUP_CONTAINERS:-/var/lib/nixos-containers}
state=/var/lib/slot-backup
run=/run/slot-backup

# 255: for ExecCondition= every other status means "skip"
die() {
  echo "slot-backup: $*" >&2
  exit 255
}

exists() { zfs list -H -o name "$1" >/dev/null 2>&1; }

# Sets ds (the dataset that holds the slot's root) and sub (the root's path
# in it, empty for a dataset of its own). Returns 1 when there surely is no
# root; a pool that doesn't answer is an error.
locate() {
  local root=$containers/$slot source fstype target
  [ ! -L "$root" ] || die "$root is a symlink"
  if [ -d "$root" ] && [ -n "$(ls -A "$root")" ]; then
    # not < <(...): bash doesn't wait for that one, and systemd then finds a
    # left-over process when it starts the job
    read -r source fstype target <<<"$(findmnt -rn -o SOURCE,FSTYPE,TARGET -T "$root" | tail -n 1)"
    [ "$fstype" = zfs ] || die "$root is on $fstype: no atomic snapshot, no backup"
    case $source in *"["*) die "$root is on a bind mount ($source)" ;; esac
    ds=$source sub=${root#"${target%/}"}
    [ "$root" != "$target" ] || sub=
  elif exists "$rootDs"; then
    # not mounted now
    ds=$rootDs sub=
  elif exists "${rootDs%%/*}"; then
    return 1
  else
    die "pool ${rootDs%%/*} is not there"
  fi
}

# Surely gone: its dataset, or at least the pool, answers.
gone() {
  local d=${1%@*}
  # the snapshot last: the pool may have come in between
  { exists "$d" || exists "${d%%/*}"; } && ! exists "$1"
}

# borg reads holes too, and they cost the slot no quota: a huge sparse file
# would keep the others waiting for days. Compared in awk: the sum may exceed
# the shell's integers.
check_size() {
  local answer
  answer=$(find "$1" -xdev -type f -printf '%n %i %s\n' | awk -v max="$SLOT_BACKUP_MAX_TIB" '
    $1 == 1 || !seen[$2]++ { t += $3 / 2 ^ 40 }
    END { if (t <= max) print "ok"; else printf "%.1f TiB", t }')
  [ "$answer" = ok ] ||
    die "$slot: its files add up to $answer, holes included; the limit is $SLOT_BACKUP_MAX_TIB TiB (storage.backup.maxTiB)"
}

drop() {
  local file=$state/$slot/snapshot snap
  [ -e "$file" ] || return 0
  snap=$(cat "$file")
  case $snap in
    "" | "@"* | *"@"*"@"*) die "$file: not a snapshot of ours: $snap" ;;
    *"@slot-backup-$slot") ;;
    *) die "$file: not a snapshot of ours: $snap" ;;
  esac
  # busy until the job's mount namespace is gone
  for _ in $(seq 30); do
    if gone "$snap" || zfs destroy "$snap" 2>/dev/null; then
      rm -f "$file"
      return 0
    fi
    sleep 1
  done
  echo "slot-backup: $snap can't be destroyed" >&2
  return 1
}

prepare() {
  local ds sub mnt=$run/mnt/$slot
  exec 9>"$run/$slot.lock"
  flock 9
  locate || die "$slot has no root"
  drop
  printf '%s\n' "$ds@slot-backup-$slot" >"$state/$slot/snapshot.new"
  mv "$state/$slot/snapshot.new" "$state/$slot/snapshot"
  date +%s >"$state/$slot/at"
  zfs snapshot "$ds@slot-backup-$slot"
  mkdir -p "$mnt"
  mount -t zfs -o ro,nosuid,nodev,noexec "$ds@slot-backup-$slot" "$mnt"
  if [ ! -d "$mnt$sub" ] || [ -L "$mnt$sub" ]; then
    die "$slot: no root in its snapshot"
  fi
  check_size "$mnt$sub"
  echo "$mnt$sub"
}

finish() {
  exec 9>"$run/$slot.lock"
  flock 9
  if [ "${SERVICE_RESULT-}" = success ] && [ "${EXIT_CODE-}" = exited ] && [ "${EXIT_STATUS-}" = 0 ] &&
    [ -s "$state/$slot/at" ]; then
    # the age of the data, not of the upload's end
    mv "$state/$slot/at" "$state/$slot/ok"
    date +%s >"$state/$slot/finished"
  fi
  rm -f "$state/$slot/at"
  drop
}

check() {
  local failed=0 d rc out=$state/metrics/slot-backup.prom
  # every slot with state, also one no longer configured
  for d in "$state"/*/snapshot; do
    [ -e "$d" ] || continue
    slot=$(basename "$(dirname "$d")")
    (
      exec 9>"$run/$slot.lock"
      flock 9
      case $(systemctl show -P ActiveState "borgbackup-job-slot-$slot.service") in
        active | activating | deactivating | reloading) exit 0 ;;
      esac
      rm -f "$state/$slot/at"
      drop
    ) || failed=1
  done
  {
    echo "# TYPE slot_backup_last_success_timestamp_seconds gauge"
    echo "# TYPE slot_backup_last_finish_timestamp_seconds gauge"
    echo "# TYPE slot_backup_data_since_timestamp_seconds gauge"
    # when the run that is under way took its snapshot; 0: none is, or it
    # still waits for its first turn
    echo "# TYPE slot_backup_working_since_timestamp_seconds gauge"
    while [ $# -ge 2 ]; do
      slot=$1 rootDs=$2
      shift 2
      rc=0
      (locate) || rc=$?
      # 255: has a root that can't be backed up; its series must age
      if [ "$rc" != 1 ]; then
        [ -s "$state/$slot/since" ] || date +%s >"$state/$slot/since"
        echo "slot_backup_last_success_timestamp_seconds{slot=\"$slot\"} $(cat "$state/$slot/ok" 2>/dev/null || echo 0)"
        echo "slot_backup_last_finish_timestamp_seconds{slot=\"$slot\"} $(cat "$state/$slot/finished" 2>/dev/null || echo 0)"
        echo "slot_backup_data_since_timestamp_seconds{slot=\"$slot\"} $(cat "$state/$slot/since")"
        echo "slot_backup_working_since_timestamp_seconds{slot=\"$slot\"} $(cat "$state/$slot/at" 2>/dev/null || echo 0)"
      else
        # reset: what comes next is another slot's life
        rm -f "$state/$slot/since" "$state/$slot/ok" "$state/$slot/finished"
      fi
    done
  } >"$out.new"
  chmod 0644 "$out.new"
  mv "$out.new" "$out"
  return "$failed"
}

cmd=${1-}
shift || true
case $cmd in
  has-data | prepare | finish)
    slot=${1:?slot} rootDs=${2:?root dataset}
    if [ "$cmd" = has-data ]; then
      # of a run a power cut ended: this one still has to wait for its turn
      rm -f "$state/$slot/at"
      locate || exit 1
    else
      "$cmd"
    fi
    ;;
  check) check "$@" ;;
  *) die "usage: slot-backup has-data|prepare|finish <slot> <root dataset> | check [<slot> <root dataset>]..." ;;
esac
