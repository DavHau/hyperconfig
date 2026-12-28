# per-user-tmp-move-in: what the /var/tmp under the dataset's mount
# (./storage.sh) still holds goes onto the dataset: each user's instance
# into the instance, a user's leftovers in the shared part too (as
# ./sweep.sh does), the rest where it was. Runs beside the booted system:
# nobody can reach the old directory any more, and an entry shows up in the
# new one when it is complete.
#
# An entry is deleted only after its copy is in place (interrupted between
# the two, the next run brings it again as <name>.old-1). One that can't be
# copied (over the user's limit, or over this run's budget) stays, the unit
# fails, and the next boot or switch tries again. "$@" = the polyinstantiated users.
#
# Copies are made where only root gets in (.inst has mode 000) and then
# renamed: root never writes below a directory its user can change.

if [ "$(findmnt -n -o SOURCE --mountpoint /var/tmp | tail -n 1)" != "$DATASET" ]; then
  echo "$DATASET is not on /var/tmp yet; nothing to do"
  exit 0
fi

# Not recursive: shows what the mount on /var/tmp hides. In the unit's own
# mount namespace (PrivateMounts).
under=$RUNTIME_DIRECTORY
mount --bind /var "$under"
old=$under/tmp
[ "$(stat -c %d "$old")" != "$(stat -c %d /var/tmp)" ] || {
  echo "$old is not the old directory" >&2
  exit 1
}

declare -A polyinst=()
for u in "$@"; do polyinst[$u]=1; done
# A copy costs its size, as snapshots keep the old blocks. One run takes a
# quarter of what the pool has free at most.
avail=$(zfs get -Hp -o value available "$DATASET")
budget=$((avail / 4))
# Names are bytes here.
export LC_ALL=C
boot_id=$(tr -d - </proc/sys/kernel/random/boot_id)
failed=0

# An interrupted run's half copy: its source is still there.
stage=/var/tmp/.inst/.incoming
rm -rf --one-file-system -- "$stage"
mkdir -m 0700 -- "$stage"

present() { [ -e "$1" ] || [ -L "$1" ]; }

# move SOURCE DIR: under its own name, or a free one if that is taken.
move() {
  local src=$1 name=${1##*/} dest n=0 size
  if [ -z "$name" ] || ! present "$src" ||
    ! size=$(du -sx --block-size=1 -- "$src"); then
    echo "NOT moved, can't read it: $(printf '%q' "$src")" >&2
    failed=1
    return 0
  fi
  # The name behind the number may hold anything.
  size=${size%%[!0-9]*}
  if [ "$size" -gt "$budget" ]; then
    echo "NOT moved, $(numfmt --to=iec "$size") is too much for the pool in this run: $(printf '%q' "$src")" >&2
    failed=1
    return 0
  fi
  if ! cp -a -- "$src" "$stage/entry"; then
    echo "NOT moved, still on the old file system: $(printf '%q' "$src")" >&2
    rm -rf --one-file-system -- "$stage/entry"
    failed=1
    return 0
  fi
  budget=$((budget - size))
  dest=$2/$name
  while present "$stage/entry"; do
    # -n: a name taken since the check is not overwritten
    present "$dest" || mv -n -T -- "$stage/entry" "$dest" || true
    present "$stage/entry" || break
    n=$((n + 1))
    if [ "$n" -gt 100 ]; then
      echo "NOT moved, no free name: $(printf '%q' "$src")" >&2
      rm -rf --one-file-system -- "$stage/entry"
      failed=1
      return 0
    fi
    dest=$2/${name:0:240}.old-$n
  done
  rm -rf --one-file-system -- "$src"
  echo "moved $(printf '%q' "$dest")"
}

# Names are users' choice: two NUL-ended fields, nothing else splits safely.
while IFS= read -r -d '' owner && IFS= read -r -d '' name; do
  case $name in
    .inst) continue ;;
    systemd-private-"$boot_id"-*) continue ;;
    # A previous boot's: dead, systemd's own tmpfiles rule deletes them too.
    systemd-private-*)
      rm -rf --one-file-system -- "${old:?}/${name:?}"
      echo "removed stale $(printf '%q' "$name")"
      continue
      ;;
  esac
  if [ -n "${polyinst[$owner]:-}" ]; then
    move "$old/$name" "/var/tmp/.inst/$owner"
  else
    move "$old/$name" /var/tmp
  fi
done < <(find "$old" -mindepth 1 -maxdepth 1 -printf '%u\0%f\0')

if [ -d "$old/.inst" ]; then
  while IFS= read -r -d '' inst; do
    # An account that is gone has no instance yet; its files age out here.
    dest=/var/tmp/.inst/${inst##*/}
    [ -d "$dest" ] || install -d -m 1777 "$dest"
    while IFS= read -r -d '' entry; do
      move "$entry" "$dest"
    done < <(find "$inst" -mindepth 1 -maxdepth 1 -print0)
  done < <(find "$old/.inst" -mindepth 1 -maxdepth 1 -type d ! -name .incoming -print0)
fi

rm -rf --one-file-system -- "$stage"

# Whatever the loops above missed (a find that failed) is no success.
left=$(find "$old" -mindepth 1 -maxdepth 1 ! -name .inst ! -name "systemd-private-$boot_id-*" -printf x)
[ ! -d "$old/.inst" ] || left+=$(find "$old/.inst" -mindepth 2 -maxdepth 2 ! -path "$old/.inst/.incoming/*" -printf x)
if [ -n "$left" ]; then
  echo "${#left} entries are still on the old file system; \`systemctl start per-user-tmp-move-in\` goes on" >&2
  failed=1
fi
exit "$failed"
