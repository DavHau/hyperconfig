# space-home-migrate NAME presync|switch|rollback|finalize
#
# Moves a space's home (/var/lib/spaces/NAME/home, a plain directory on
# the snapshotted root) onto its own dataset in the nobackup tree
# ($SPACES_HOME_DATASET/NAME, ./host.nix homeDataset). Idempotent per
# step; every step checks where it stands first.
#
#   presync   create the dataset at a temporary mount point (root-only
#             parent) and rsync the live home into it; repeatable, the
#             guest may run meanwhile.
#   switch    the guest stopped: final rsync --delete, verify (entries
#             and bytes of everything but directories equal), move the
#             old home aside to home.premigrate, mount the dataset at
#             the home. Any failure before the mount puts the old home
#             back.
#   rollback  after a switch (before finalize): the dataset goes back to
#             the temporary mount point and the old home back in place.
#   After a killed switch or rollback the dataset's
#   hyper:space-home-migrating stays "switching" and the container does
#   not start: look at $state (home, home.premigrate, home.migrate), then
#   rerun the step, or `zfs set hyper:space-home-migrating=yes` once the
#   old home is back in place.
#   finalize  delete home.premigrate and the dataset's temporary mount
#             point; its blocks stay in the root's snapshots until those
#             expire.
#
# rsync -aHAXS --numeric-ids keeps owners (the guest's idmapped uids are
# the plain on-disk uids here), hard links, ACLs, xattrs and sparseness.
# Block clones (FICLONE) between the repos and omp's worktrees in the
# home become separate copies in the new dataset (zfs never clones
# across datasets); from then on they share blocks again within it.

set -euo pipefail

die() {
  echo "space-home-migrate: $*" >&2
  exit 1
}

[ $# = 2 ] || die "usage: space-home-migrate NAME presync|switch|rollback|finalize"
name=$1
step=$2
[ "$(id -u)" = 0 ] || die "run as root"
case $name in '' | *[!a-z0-9-]*) die "bad space name $name" ;; esac
state=/var/lib/spaces/$name
home=$state/home
old=$state/home.premigrate
tmp=$state/home.migrate
ds=$SPACES_HOME_DATASET/$name
unit=container@$name.service
prop=hyper:space-home-migrating
cd /

ds_exists() { zfs list -H -o name "$ds" >/dev/null 2>&1; }
zget() { zfs get -H -p -o value "$1" "$ds"; }
# --modify-window=-1: compare mtimes to the nanosecond; a same-size
# rewrite within the same second after the presync is copied too.
rs() { rsync -aHAXS --numeric-ids --one-file-system --modify-window=-1 "$@"; }

[ -d "$state" ] && [ ! -L "$state" ] || die "$state is not a directory"
[ ! -L "$home" ] || die "$home is a symlink"
# One run at a time; the lock lives in the root-only state dir.
exec 9>"$state/.home-migrate.lock"
flock -n 9 || die "another space-home-migrate runs for $name"

# switch and rollback move the home under the container's feet: no start
# of it (a deploy, a restart policy, a person) meanwhile. The dataset's
# $prop=switching makes the start's homeMount (./host.nix) refuse; it
# stays set after a crash, so the start stays refused until someone looks
# (a runtime mask would not do: NixOS's units sit in /etc, before /run).
# Any exit before the home moved (a refusal, a failed rsync) lifts it
# again; from the move on, the steps below set it themselves. A kill
# leaves it set: the safe side.
block_starts() {
  zfs set "$prop=switching" "$ds"
  trap '[ "$moved" = 1 ] || unblock' EXIT
}
# Back to what the state says: on the home already (a refused rollback):
# no property; still copying: yes.
unblock() {
  if [ "$(zget mountpoint)" = "$home" ]; then
    zfs inherit "$prop" "$ds"
  else
    zfs set "$prop=yes" "$ds"
  fi
}
moved=0
# Stopped, not merely not active: a start in ExecStartPre is "activating".
require_stopped() {
  case $(systemctl show -P ActiveState "$unit") in
    inactive | failed) ;;
    *) die "$unit is not stopped; stop it first" ;;
  esac
}

# The home's self-bind (./host.nix homeMount) pins the directory: off
# before it can move. Only with the guest stopped.
# Everything mounted at the home goes (the self-binds, and for a
# rollback the dataset itself).
unbind_home() {
  local n=0
  while mountpoint -q "$home"; do
    umount "$home"
    n=$((n + 1))
    [ "$n" -lt 5 ] || die "cannot unmount $home"
  done
}

tally() {
  find "$1" -xdev -printf '%y %s\n' | awk '{ n++; if ($1 != "d") s += $2 } END { print n + 0, s + 0 }'
}

case $step in
  presync)
    if ds_exists && [ "$(zget mountpoint)" = "$home" ]; then
      echo "$name: already on $ds"
      exit 0
    fi
    if ! ds_exists; then
      parent=${ds%/*}
      zfs list -H -o name "$parent" >/dev/null 2>&1 ||
        zfs create -o canmount=off -o mountpoint=none "$parent"
      install -d -m 0700 "$tmp"
      zfs create -o mountpoint="$tmp" -o setuid=off -o devices=off -o "$prop=yes" "$ds"
      echo "$name: created $ds at $tmp"
    fi
    [ "$(zget mountpoint)" = "$tmp" ] || die "$ds is not at $tmp"
    [ "$(zget mounted)" = yes ] || zfs mount "$ds"
    echo "$name: presync $home -> $tmp ($(date +%T))"
    rs --delete -- "$home/" "$tmp/"
    echo "$name: presync done ($(date +%T))"
    ;;
  switch)
    if ds_exists && [ "$(zget mountpoint)" = "$home" ]; then
      zfs inherit "$prop" "$ds"
      echo "$name: already on $ds"
      exit 0
    fi
    ds_exists && [ "$(zget mountpoint)" = "$tmp" ] && [ "$(zget mounted)" = yes ] ||
      die "run presync first"
    block_starts
    require_stopped
    [ ! -e "$old" ] || die "$old exists"
    unbind_home
    [ -z "$(findmnt -rn -o TARGET | awk -v p="$home/" 'index($0, p) == 1')" ] || die "something is mounted below $home"
    echo "$name: final sync ($(date +%T))"
    rs --delete -- "$home/" "$tmp/"
    read -r on os < <(tally "$home")
    read -r nn ns < <(tally "$tmp")
    echo "$name: old $on entries $os bytes; new $nn entries $ns bytes"
    [ "$on" = "$nn" ] && [ "$os" = "$ns" ] || die "copy differs; nothing switched"
    [ "$(stat -c %u:%g:%a "$home")" = "$(stat -c %u:%g:%a "$tmp")" ] || die "root owner/mode differ"
    moved=1
    mv -T -- "$home" "$old"
    if ! { zfs set mountpoint="$home" "$ds" && [ "$(findmnt -n -o SOURCE --mountpoint "$home")" = "$ds" ]; }; then
      echo "$name: mount failed, putting the old home back" >&2
      zfs set mountpoint="$tmp" "$ds" || true
      rmdir -- "$home" 2>/dev/null || true
      mv -T -- "$old" "$home"
      zfs set "$prop=yes" "$ds"
      die "switch failed; $home is as before"
    fi
    zfs inherit "$prop" "$ds"
    rmdir -- "$tmp" 2>/dev/null || true
    echo "$name: $home is now $ds; old tree at $old until finalize"
    ;;
  rollback)
    ds_exists || die "no $ds"
    [ -d "$old" ] || die "no $old to roll back to"
    block_starts
    require_stopped
    unbind_home
    install -d -m 0700 "$tmp"
    zfs set mountpoint="$tmp" "$ds"
    [ "$(zget mounted)" = yes ] || zfs mount "$ds"
    rmdir -- "$home" 2>/dev/null || true
    [ ! -e "$home" ] || die "$home still exists after unmounting $ds"
    moved=1
    mv -T -- "$old" "$home"
    zfs set "$prop=yes" "$ds"
    echo "$name: rolled back; $ds is at $tmp (zfs destroy it once unneeded)"
    ;;
  finalize)
    ds_exists && [ "$(zget mountpoint)" = "$home" ] || die "$home is not on $ds yet"
    zfs inherit "$prop" "$ds"
    if [ -d "$old" ]; then
      [ -z "$(findmnt -rn -o TARGET | awk -v p="$old" '$0 == p || index($0, p "/") == 1')" ] || die "something is mounted below $old"
      rm -rf --one-file-system -- "$old"
      echo "$name: removed $old (its blocks stay in the root's snapshots until they expire)"
    fi
    rmdir -- "$tmp" 2>/dev/null || true
    ;;
  *) die "unknown step $step" ;;
esac
