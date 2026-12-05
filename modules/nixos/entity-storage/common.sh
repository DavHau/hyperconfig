# Shared by entity-storage-reconcile and entity-storage-migrate.
# ENTITY_STORAGE_CONFIG is the JSON ./default.nix writes: the parent
# datasets and, per managed user, home, group and quotas.

config=$ENTITY_STORAGE_CONFIG
home_parent=$(jq -r .homeParent "$config")
homes_dir=$(jq -r .homesDir "$config")
scratch_parent=$(jq -r .scratchParent "$config")

# Scratch-backed paths below the home (sub_paths): bind mounts of the
# directories bind_srcs at the top of ~/scratch, so one dataset per user
# carries them all. sub_names: the child datasets of the user's scratch
# dataset that held them before (old layout, until entity-storage-migrate
# --fold).
sub_paths=(.cache .local/share/containers .local/state/sbox)
bind_srcs=(.cache .containers .sbox-state)
sub_names=(cache containers sbox-state)
# Directories zfs would otherwise create root-owned above sub_paths.
intermediates=(.local .local/share .local/state)

# Set on the home dataset while entity-storage-migrate works on it; the
# reconciler leaves such a user alone.
migrating_prop=hyper:entity-storage-migrating
# Set on the scratch dataset while entity-storage-migrate --fold works on
# it; the reconciler leaves such a user alone too.
folding_prop=hyper:entity-storage-folding
# Held by a running --fold of the user (flock).
fold_lock() {
  echo "/run/entity-storage-fold-$1.lock"
}

is_managed() {
  jq -e --arg u "$1" '.users | has($u)' "$config" >/dev/null
}

user_field() {
  jq -r --arg u "$1" --arg f "$2" '.users[$u][$f]' "$config"
}

ds_exists() {
  zfs list -H -o name "$1" >/dev/null 2>&1
}

zget() {
  zfs get -H -p -o value "$1" "$2"
}

bytes() {
  numfmt --from=iec "$1"
}

# Absent, or an empty real directory that nothing is mounted on: the only
# places a dataset may be created or mounted without shadowing data.
absent_or_empty() {
  local p=$1
  if [ -L "$p" ]; then
    return 1
  elif [ ! -e "$p" ]; then
    return 0
  fi
  [ -d "$p" ] && ! mountpoint -q "$p" && [ -z "$(ls -A -- "$p")" ]
}

# Parents carry no data: canmount=off. The home parent's mountpoint is
# inherited by the per-user homes; scratch children set their own.
ensure_parent() {
  local ds=$1 mp=$2
  if ds_exists "$ds"; then
    if [ "$(zget canmount "$ds")" != off ] || [ "$(zget mountpoint "$ds")" != "$mp" ]; then
      echo "$ds exists but is not canmount=off mountpoint=$mp; fix it by hand" >&2
      return 1
    fi
  else
    zfs create -o canmount=off -o mountpoint="$mp" "$ds"
    echo "created $ds"
  fi
}

ensure_parents() {
  ensure_parent "$home_parent" "$homes_dir" && ensure_parent "$scratch_parent" none
}

# Below a home, root works through file descriptors only.
#
# The home and everything in it are the user's: any directory there can
# be renamed, exchanged (renameat2) or replaced by a symlink while root
# works on it, so a path string checked first and used afterwards may by
# then lead anywhere (a chown through ~/.local/state -> /etc gives the
# user /etc). Instead: the home itself is opened on fd 3 (its parent,
# the homes directory, is root's, so that path cannot be steered) and
# verified to be the root of the user's home dataset; every directory
# below is opened relative to its already opened parent
# (/proc/self/fd/P/NAME) and accepted only if it is a real directory on
# the expected dataset whose `..` is that parent; mkdir, chown, chmod,
# emptiness checks and mounts then go through /proc/self/fd/N, which
# the kernel resolves to the opened directory itself, whatever the user
# renames meanwhile. The worst a race can do is make root refuse, or act
# on another directory of the user's own dataset.

# dev_ino PATH: device and inode, following symlinks (for /proc/self/fd/N).
dev_ino() {
  stat -L -c %d:%i -- "$1"
}

# fd_mount FD: "FSTYPE SOURCE FSROOT" of the mount the directory on FD
# lies on (mnt_id from fdinfo, looked up in mountinfo; no path
# involved). The type matters: a user's FUSE mount (fusermount3) may
# carry any SOURCE, but its type is fuse.*.
fd_mount() {
  local id k v
  while read -r k v; do
    [ "$k" != mnt_id: ] || id=$v
  done <"/proc/self/fdinfo/$1"
  [ -n "${id:-}" ] || return 1
  awk -v id="$id" '$1 == id { for (i = 7; $i != "-"; i++); print $(i + 1), $(i + 2), $4 }' /proc/self/mountinfo
}

# open_dir FD PATH DEV PARENT_FD: open PATH (/proc/self/fd/PARENT_FD/NAME)
# as a directory on fd FD (bash opens with plain open(2): a symlink at
# the last component would be followed, so) and require that it is a
# directory on device DEV whose parent is the directory on PARENT_FD and
# that NAME (lstat) is that very directory, not a symlink to it.
open_dir() {
  local fd=$1 p=$2 dev=$3 pfd=$4 got
  [ ! -L "$p" ] || return 1
  eval "exec $fd<\"\$p/.\"" 2>/dev/null || return 1
  got=$(dev_ino "/proc/self/fd/$fd") || return 1
  [ "$(stat -c %d:%i -- "$p")" = "$got" ] || return 1
  [ "${got%%:*}" = "$dev" ] && [ "$(dev_ino "/proc/self/fd/$fd/..")" = "$(dev_ino "/proc/self/fd/$pfd")" ]
}

# open_mount FD PATH PARENT_FD DATASET [ROOT]: like open_dir, for the
# root of a mount at NAME in PARENT_FD of DATASET's directory ROOT (/,
# or a bind's source): the opened directory's mount is that, and its
# `..` (which leaves the mount) is PARENT_FD, so it is the mount's root
# and not a directory inside it.
open_mount() {
  local fd=$1 p=$2 pfd=$3 ds=$4 root=${5:-/} got
  [ ! -L "$p" ] || return 1
  eval "exec $fd<\"\$p/.\"" 2>/dev/null || return 1
  got=$(dev_ino "/proc/self/fd/$fd") || return 1
  [ "$(stat -c %d:%i -- "$p")" = "$got" ] || return 1
  [ "$(fd_mount "$fd")" = "zfs $ds $root" ] && [ "$(dev_ino "/proc/self/fd/$fd/..")" = "$(dev_ino "/proc/self/fd/$pfd")" ]
}

# open_home HOME DATASET: fd 3 = HOME, which must be the root of DATASET's
# mount; sets hdev. HOME's parent must be root's (the homes directory, or
# the migration's root-only temporary directory).
open_home() {
  local home=$1 ds=$2
  exec 3<"$home/." || return 1
  hdev=$(stat -L -c %d /proc/self/fd/3) || return 1
  [ "$(fd_mount 3)" = "zfs $ds /" ] &&
    [ "$(dev_ino /proc/self/fd/3/..)" = "$(dev_ino "$(dirname -- "$home")")" ]
}

# walk_dirs USER GROUP REL CREATE: open each directory of REL below the
# home (fd 3) in turn; the last one stays open on fd 6. Each must be a
# real directory on the home's dataset. CREATE=1: an absent one is
# created (0700), and one owned by root (new, or a mount point zfs left)
# is given to the user.
walk_dirs() {
  local user=$1 group=$2 rel=$3 create=$4 part p=$home t made
  local -a parts
  exec 6<&3
  [ -n "$rel" ] || return 0
  IFS=/ read -ra parts <<<"$rel"
  for part in "${parts[@]}"; do
    p=$p/$part
    t=/proc/self/fd/6/$part
    made=0
    if [ -L "$t" ]; then
      echo "$user: REFUSED: $p is a symlink"
      return 1
    fi
    if [ "$create" = 1 ] && [ ! -e "$t" ]; then
      # Never follows a symlink at the last component; a lost race is
      # judged by the open below.
      ! mkdir -m 0700 -- "$t" 2>/dev/null || made=1
    fi
    open_dir 7 "$t" "$hdev" 6 || {
      echo "$user: REFUSED: $p is not a directory on $user's home"
      return 1
    }
    # Root's: made just now, or an empty mount point zfs left. Never a
    # root-owned directory with content the user renamed here.
    if [ "$create" = 1 ] && [ "$(stat -L -c %u /proc/self/fd/7)" = 0 ]; then
      if [ "$made" = 1 ] || [ -z "$(ls -A /proc/self/fd/7/)" ]; then
        chown "$user:$group" /proc/self/fd/7 || return 1
      else
        echo "$user: REFUSED: $p is root's and not empty; not giving it to $user"
        return 1
      fi
    fi
    exec 6<&7 7<&-
  done
}

# ~/.local and below, owned by the user: zfs creates missing mountpoint
# directories as root, which would lock the user out of ~/.local. Needs
# open_home first.
ensure_intermediates() {
  local user=$1 group=$2 d
  for d in "${intermediates[@]}"; do
    walk_dirs "$user" "$group" "$d" 1 || return 1
  done
  exec 6<&-
}
