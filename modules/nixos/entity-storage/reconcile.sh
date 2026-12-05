# entity-storage-reconcile [user...]: bring the managed users' datasets
# (all, or the named ones) to the configured layout. Idempotent. Never
# shadows data: a dataset is only created or mounted over an absent or
# empty directory; anything else is refused for that user (exit 1 at the
# end) and left to entity-storage-migrate.
#
# Below the home everything goes through file descriptors (common.sh,
# "Below a home"): the user can swap any directory there for a symlink
# at any time, at runtime and, left in place, before the next boot. So
# the datasets mounted below a home (scratch and its children) are
# canmount=noauto: zfs mount -a at boot (and zfs create/set) would mount
# them by path, through such a symlink, e.g. over /etc/containers. This
# unit mounts them instead, with mount(2) onto the opened directory
# (/proc/self/fd/N). The home itself mounts by path: its parent /home is
# root's, the user cannot steer it.

exec 9>/run/entity-storage.lock
flock 9

ensure_parents

# zfs mount onto the directory open on FD; -i: no mount.zfs helper (it
# would canonicalize the path), -c: no canonicalizing here either, and
# classic mount(2) so the kernel resolves the /proc/self/fd link to the
# opened directory (util-linux' default move_mount onto such a link
# fails with EINVAL). zfsutil: as zfs mount itself passes it.
mount_fd() {
  LIBMOUNT_FORCE_MOUNT2=always mount -i -c -t zfs -o zfsutil -- "$1" "/proc/self/fd/$2"
}

# Runs under `|| return`, where set -e is off: failures are checked
# explicitly.
# ensure_home USER GROUP HOME DATASET QUOTA: the home dataset at HOME
# (/home/<user>; created over an absent or empty directory, mode kept),
# its root owned by the user; leaves it open on fd 3 (hdev set).
ensure_home() {
  local user=$1 group=$2 path=$3 ds=$4 quota=$5
  local mp want cur mode=0700 new=0
  if ds_exists "$ds"; then
    mp=$(zget mountpoint "$ds")
    if [ "$mp" != "$path" ]; then
      echo "$user: REFUSED: $ds has mountpoint $mp, expected $path; fix it by hand"
      return 1
    fi
    if [ "$(zget mounted "$ds")" != yes ]; then
      if ! absent_or_empty "$path"; then
        echo "$user: REFUSED: $path is not empty; not mounting $ds over it"
        return 1
      fi
      zfs mount "$ds" || return 1
      echo "$user: mounted $ds at $path"
      changed=1
    fi
  else
    if ! absent_or_empty "$path"; then
      echo "$user: REFUSED: $path is not empty and has no dataset; run entity-storage-migrate $user"
      return 1
    fi
    [ ! -d "$path" ] || mode=$(stat -c %a "$path")
    # The home inherits /home/<user> from its parent.
    zfs create -o "refquota=$quota" "$ds" || return 1
    echo "$user: created $ds at $path"
    changed=1
    new=1
  fi
  want=$(bytes "$quota")
  cur=$(zget refquota "$ds")
  if [ "$cur" != "$want" ]; then
    zfs set "refquota=$quota" "$ds" || return 1
    echo "$user: set refquota=$quota on $ds"
    changed=1
  fi
  open_home "$path" "$ds" || {
    echo "$user: ERROR: $path is not $ds after reconciling"
    return 1
  }
  chown "$user:$group" /proc/self/fd/3 || return 1
  [ "$new" = 0 ] || chmod "$mode" /proc/self/fd/3 || return 1
}

# ensure_sub USER GROUP REL DATASET QUOTA_PROP QUOTA: DATASET
# (canmount=noauto) mounted at REL below the home (fd 3), its root the
# user's, 0700. Created over an absent or empty directory only.
ensure_sub() {
  local user=$1 group=$2 rel=$3 ds=$4 qprop=$5 quota=$6
  local path=$home/$rel name=${rel##*/} prel='' t mp opts=() want cur mounted=no entries
  case $rel in */*) prel=${rel%/*} ;; esac
  if ds_exists "$ds"; then
    mp=$(zget mountpoint "$ds")
    if [ "$mp" != "$path" ]; then
      echo "$user: REFUSED: $ds has mountpoint $mp, expected $path; fix it by hand"
      return 1
    fi
    # Setting noauto never unmounts.
    if [ "$(zget canmount "$ds")" != noauto ]; then
      zfs set canmount=noauto "$ds" || return 1
      echo "$user: set canmount=noauto on $ds"
      changed=1
    fi
    mounted=$(zget mounted "$ds")
  fi
  walk_dirs "$user" "$group" "$prel" 0 || return 1
  t=/proc/self/fd/6/$name
  if [ "$mounted" = yes ] && ! open_mount 8 "$t" 6 "$ds"; then
    # Mounted, but not at the home's $rel (zfs mount -a followed a
    # symlink before this unit set noauto, or someone mounted it): left
    # for a human, never unmounted by a path the user may steer.
    echo "$user: REFUSED: $ds is mounted at $(printf '%q' "$(findmnt -n -o TARGET -S "$ds" | head -n 1)"), not at $path; unmount it by hand"
    return 1
  fi
  if [ "$mounted" != yes ]; then
    if [ -L "$t" ] || { [ -e "$t" ] && [ ! -d "$t" ]; }; then
      echo "$user: REFUSED: $path is not a directory; not mounting $ds there"
      return 1
    fi
    [ -e "$t" ] || mkdir -m 0700 -- "$t" 2>/dev/null || true
    open_dir 7 "$t" "$hdev" 6 || {
      echo "$user: REFUSED: $path is not a directory on $user's home (or changed while reconciling)"
      return 1
    }
    entries=$(ls -A /proc/self/fd/7/) || return 1
    if [ -n "$entries" ]; then
      if ds_exists "$ds"; then
        echo "$user: REFUSED: $path is not empty; not mounting $ds over it"
      else
        echo "$user: REFUSED: $path is not empty and has no dataset; run entity-storage-migrate $user"
      fi
      return 1
    fi
    if ! ds_exists "$ds"; then
      # -u: created unmounted; mounted below through the fd.
      [ -z "$qprop" ] || opts+=(-o "$qprop=$quota")
      zfs create -u -o canmount=noauto -o "mountpoint=$path" "${opts[@]}" "$ds" || return 1
      echo "$user: created $ds at $path"
      changed=1
    else
      # Routine at every boot (noauto): logged, not a change.
      echo "$user: mounted $ds at $path"
    fi
    mount_fd "$ds" 7 || return 1
    exec 7<&-
    open_mount 8 "$t" 6 "$ds" || {
      echo "$user: ERROR: $path is not $ds after mounting (renamed meanwhile?)"
      return 1
    }
  fi
  if [ -n "$qprop" ]; then
    want=$(bytes "$quota")
    cur=$(zget "$qprop" "$ds")
    if [ "$cur" != "$want" ]; then
      zfs set "$qprop=$quota" "$ds" || return 1
      echo "$user: set $qprop=$quota on $ds"
      changed=1
    fi
  fi
  chown "$user:$group" /proc/self/fd/8 && chmod 0700 /proc/self/fd/8 || return 1
  exec 6<&- 8<&-
}

reconcile_user() {
  local user=$1 home group hds sds i ok=0 hdev
  home=$(user_field "$user" home)
  group=$(user_field "$user" group)
  hds=$home_parent/$user
  sds=$scratch_parent/$user
  changed=0

  if ds_exists "$hds" && [ "$(zget "$migrating_prop" "$hds")" != - ]; then
    echo "$user: SKIPPED: entity-storage-migrate is working on it (or was interrupted; see $migrating_prop on $hds)"
    return 1
  fi
  # Nothing below the home before the home itself is right.
  ensure_home "$user" "$group" "$home" "$hds" "$(user_field "$user" homeQuota)" || return 1
  ensure_intermediates "$user" "$group" || return 1
  ensure_sub "$user" "$group" scratch "$sds" quota "$(user_field "$user" scratchQuota)" || return 1
  for i in "${!sub_names[@]}"; do
    ensure_sub "$user" "$group" "${sub_paths[$i]}" "$sds/${sub_names[$i]}" "" "" || ok=1
  done
  [ "$changed" = 1 ] || [ "$ok" != 0 ] || echo "$user: unchanged"
  return "$ok"
}

if [ $# -gt 0 ]; then
  users=("$@")
else
  mapfile -t users < <(jq -r '.users | keys[]' "$config")
fi

failed=0
for user in "${users[@]}"; do
  if ! is_managed "$user"; then
    echo "$user: not in hyper.entityStorage.users"
    failed=1
    continue
  fi
  reconcile_user "$user" || failed=1
  exec 3<&- 6<&- 7<&- 8<&-
done
exit "$failed"
