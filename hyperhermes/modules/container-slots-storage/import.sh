# slot-storage-import <slot>           copy (repeatable)
# slot-storage-import <slot> --final   stop, last copy, allow starts, start
# slot-storage-import <slot> --back    stop, copy back to the host, hold
# slot-storage-import <slot> --status
#
# Moves existing host directories (e.g. a user's home) into a slot's root
# dataset, per `slots.<slot>.storage.imports` (see ./default.nix): the
# guest path <- a host directory on a ZFS dataset, ids kept (the slot's
# root is idmapped: guest ids on disk, so the same uid/gid inside).
#
#   (no flag)  creates or mounts the root dataset, copies every import
#              (rsync --delete) from a fresh snapshot of its source dataset;
#              runs while the source is in use (pre-copy), with the slot
#              stopped. Repeat to shrink the final delta.
#   --final    stops the slot, kills the source owner's host processes
#              (refuses if any survive), copies once more, then allows the
#              slot to start (a slot with imports starts only after
#              --final) and starts it.
#   --back     stops the slot and holds it again, refuses while the owner
#              has host processes, snapshots the source dataset and copies
#              the slot's tree back to the source as the owner's plain
#              files: no setuid/setgid, xattrs, ACLs, devices or specials
#              (a slot root's setuid file is setuid-root on disk).
#
# Never follows a link the slot planted (checked top-down with the slot
# stopped), never reads a tree its owner can change (the snapshot).

# SLOT_STORAGE_CONF: another generation's file (a pre-copy from the
# generation before the one that declares the slot)
conf=${SLOT_STORAGE_CONF:-/etc/container-slots/storage.json}
done_dir=/var/lib/container-slots/imports

die() {
  echo "slot-storage-import: $*" >&2
  exit 1
}
say() { echo "slot-storage-import: $*"; }
usage() { die "usage: slot-storage-import <slot> [--final|--back|--status]"; }

slot=""
mode=copy
for a in "$@"; do
  case "$a" in
    --final) mode=final ;;
    --back) mode=back ;;
    --status) mode=status ;;
    -*) usage ;;
    *)
      [ -z "$slot" ] || usage
      slot=$a
      ;;
  esac
done
[ -n "$slot" ] || usage
[ "$(id -u)" = 0 ] || die "run as root"
[ -r "$conf" ] || die "$conf missing: services.container-slots.storage is off"

get() { jq -r --arg s "$slot" ".slots[\$s]$1" "$conf"; }
[ "$(get '| type')" = object ] || die "slot $slot does not use storage"
[ "$(get '.imports | length')" -gt 0 ] || die "slot $slot has no storage.imports"

root=$(get .root)
rootDs=$(get .rootDataset)
unit=container@$slot.service
marker=$done_dir/$slot.done

mounted_on() { findmnt -rn -o SOURCE --mountpoint "$1" 2>/dev/null | tail -n 1 || true; }

# <path in the slot>: no component below $root may be a link
no_links() {
  local p=$root c parts
  IFS=/ read -ra parts <<<"${1#/}"
  for c in "${parts[@]}"; do
    p=$p/$c
    [ ! -L "$p" ] || die "$p is a symlink in the slot; refusing to follow it as host root"
  done
}

slot_stopped() {
  if systemctl is-active --quiet "$unit"; then
    die "$unit is running; stop it first (or use --final / --back)"
  fi
}

root_mounted() {
  [ "$(mounted_on "$root")" = "$rootDs" ] || die "$root is not $rootDs"
}

# the root dataset, created or mounted (`container-slot-storage root`) unless
# it already is
ensure_root() {
  if [ "$(mounted_on "$root")" != "$rootDs" ]; then
    container-slot-storage root "$slot" || die "$root is not $rootDs"
  fi
  root_mounted
}

# <dataset> <mountpoint>: the source dataset itself is mounted there
source_mounted() {
  [ "$(findmnt -rn -o SOURCE,FSTYPE --mountpoint "$2" | tail -n 1)" = "$1 zfs" ] ||
    die "$2 is not mounted from $1 (locked?)"
}

# No process of <uid> may run on this host while root writes into its
# tree (it could swap a directory for a link mid-rsync).
no_host_procs() {
  pkill -KILL -u "$1" || true
  if ! timeout 10 bash -c "while pgrep -u $1 >/dev/null; do sleep 1; done"; then
    die "processes of uid $1 still run on this host: $(pgrep -u "$1" | tr '\n' ' ')"
  fi
}

snaps=()
drop_snaps() {
  local s
  for s in "${snaps[@]}"; do
    zfs destroy "$s" || say "WARNING: could not destroy $s; destroy it by hand"
  done
  snaps=()
}
trap drop_snaps EXIT

# fields: path source sourceDataset mountpoint uid gid (the mountpoint
# from zfs; the source must lie below it)
imports() {
  local path src ds uid gid mp
  while IFS=$'\t' read -r path src ds uid gid; do
    mp=$(zfs get -H -o value mountpoint "$ds") || die "no dataset $ds"
    case "$src/" in
      "$mp"/*) ;;
      *) die "$src is not below $ds's mountpoint $mp" ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$path" "$src" "$ds" "$mp" "$uid" "$gid"
  done < <(get '.imports[] | [.path, .source, .sourceDataset, .uid, .gid] | @tsv')
}

copy_in() {
  local path src ds mp uid gid snap rel
  while IFS=$'\t' read -r path src ds mp uid gid; do
    source_mounted "$ds" "$mp"
    no_links "$path"
    install -d -m 0700 -o "$uid" -g "$gid" "$root$path"
    snap="$ds@slot-import-$slot-$(date +%s)"
    zfs snapshot "$snap"
    snaps+=("$snap")
    rel=${src#"$mp"}
    rel=${rel#/}
    local from="$mp/.zfs/snapshot/${snap#*@}" c parts
    # the snapshot cannot change, but its owner may have left links in it
    IFS=/ read -ra parts <<<"$rel"
    for c in "${parts[@]}"; do
      from=$from/$c
      [ ! -L "$from" ] || die "$from is a symlink; refusing to copy through it"
    done
    [ -d "$from" ] || die "no $from in the snapshot"
    say "copying $src (snapshot $snap) to $slot:$path"
    rsync -aHAXS --numeric-ids --delete --info=stats1 "$from/" "$root$path/"
    drop_snaps
  done < <(printf '%s\n' "${imps[@]}")
}

# Every import, resolved once up front (a failure in imports() must stop
# the tool, not leave a loop with nothing to copy).
mapfile -t imps < <(imports)
[ "${#imps[@]}" = "$(get '.imports | length')" ] || die "could not resolve the imports (see above)"

status() {
  zfs list -o name,used,refer,refquota,mountpoint "$rootDs" 2>/dev/null || echo "no $rootDs yet"
  printf '%s\n' "${imps[@]}" | while IFS=$'\t' read -r path src _ _ _ _; do
    echo "import $src -> $slot:$path"
  done
  echo "$unit: $(systemctl is-active "$unit" 2>/dev/null || true)"
  if [ -e "$marker" ]; then echo "final copy done: $(cat "$marker")"; else echo "final copy: not done (the slot cannot start)"; fi
}

case "$mode" in
  status)
    status
    exit 0
    ;;
  copy)
    ensure_root
    slot_stopped
    copy_in
    say "done; repeat right before --final to keep the last delta small"
    ;;
  final)
    ensure_root
    systemctl stop "$unit" || true
    slot_stopped
    while IFS=$'\t' read -r _ _ _ _ uid _; do no_host_procs "$uid"; done < <(printf '%s\n' "${imps[@]}")
    copy_in
    install -d -m 0700 "$done_dir"
    date -u +%FT%TZ >"$marker"
    say "starting $unit"
    systemctl start "$unit"
    timeout 120 bash -c "until systemd-run -M $slot --quiet --wait --collect /run/current-system/sw/bin/systemctl is-active --quiet sshd.service sshd.socket 2>/dev/null; do sleep 1; done" ||
      say "WARNING: the slot's sshd did not come up within 120 s"
    ;;
  back)
    root_mounted
    systemctl stop "$unit" || true
    rm -f "$marker"
    slot_stopped
    while IFS=$'\t' read -r path src ds mp uid gid; do
      source_mounted "$ds" "$mp"
      no_host_procs "$uid"
      no_links "$path"
      [ -n "$(ls -A "$root$path")" ] || die "$root$path is empty; not wiping $src with it"
      # the host copy as it was, in case this one is wrong
      zfs snapshot "$ds@slot-import-back-$slot-$(date +%s)"
      say "copying $slot:$path back to $src"
      rsync -rlptHS --numeric-ids --delete --info=stats1 --no-devices --no-specials \
        --chown="$uid:$gid" --chmod=ug-s "$root$path/" "$src/"
      chown "$uid:$gid" "$src"
      if find "$src" -xdev -perm /6000 -print -quit | grep -q .; then
        die "setuid/setgid files left in $src"
      fi
    done < <(printf '%s\n' "${imps[@]}")
    say "back on the host; $unit stays stopped until the next --final"
    ;;
esac
