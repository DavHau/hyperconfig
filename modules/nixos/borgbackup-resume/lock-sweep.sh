# borgbackup-lock-sweep USER REPO [USER REPO ...]: break the lock of each
# borg repo (lock.exclusive, lock.roster) when no process it names is
# alive and borg. A pid named by the lock counts as a holder when it is a
# live borg process of ANY user (a `borg check --repair` root runs by
# hand on the server included), or a live process of USER working inside
# REPO (`borg serve` runs as `cd REPO && borg serve`). Borg locks a
# repo only on the host that holds it (clients go through `borg serve`
# here), so every pid it names is local. A pid reused after a reboot by
# something that is not borg does not count; one reused by another borg
# keeps the lock (conservative). A REPO that is not there (an encrypted
# dataset still locked) is skipped; nothing is ever created. Part of
# ./default.nix (header: why).
set -u

# pids named by the lock: entries <host>.<pid>-<thread> in lock.exclusive
# (and in our own moved-aside copies), [host, pid, thread] in the roster
lock_pids() {
  local repo=$1 n
  for n in "$repo"/lock.exclusive/* "$repo"/lock.exclusive.stale-*/*; do
    [ -e "$n" ] || continue
    n=${n##*.}
    echo "${n%-*}"
  done
  [ ! -s "$repo/lock.roster" ] ||
    jq -r '(.exclusive // []) + (.shared // []) | .[] | .[1] | tostring' "$repo/lock.roster" 2>/dev/null
}

held() {
  local user=$1 repo=$2 p d
  for p in $(lock_pids "$repo" | sort -u); do
    case $p in "" | *[!0-9]*) continue ;; esac
    [ -d "/proc/$p" ] || continue
    # a live borg, whoever runs it
    tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q 'bin/[.]\?borg\(-wrapped\)\? ' && return 0
    [ "$(stat -c %U "/proc/$p" 2>/dev/null)" = "$user" ] || continue
    d=$(readlink "/proc/$p/cwd" 2>/dev/null) || continue
    case $d in "$repo" | "$repo"/*) return 0 ;; esac
  done
  return 1
}

has_lock() {
  [ -e "$1/lock.exclusive" ] || [ -e "$1/lock.roster" ] || compgen -G "$1/lock.exclusive.stale-*" >/dev/null
}

while [ $# -ge 2 ]; do
  user=$1 repo=$2
  shift 2
  [ -f "$repo/config" ] || continue
  has_lock "$repo" || continue
  held "$user" "$repo" && continue
  # moved aside (one atomic rename), then checked again: a client that
  # took the lock in between is seen through the moved copy and gets it
  # back (mv -T never replaces a non-empty directory; a third client
  # taking the lock inside that window would be needed to collide)
  a="$repo/lock.exclusive.stale-$$"
  [ ! -e "$repo/lock.exclusive" ] || mv -T "$repo/lock.exclusive" "$a" 2>/dev/null || true
  if held "$user" "$repo"; then
    [ ! -e "$a" ] || [ -e "$repo/lock.exclusive" ] || mv -T "$a" "$repo/lock.exclusive"
    echo "<5>borgbackup-lock-sweep: $repo: a client took the lock meanwhile; it stays"
    continue
  fi
  echo "<5>borgbackup-lock-sweep: $repo: no live borg holds its lock ($(lock_pids "$repo" | sort -u | tr '\n' ' ')): breaking it"
  rm -rf -- "$repo"/lock.exclusive.stale-* "$repo/lock.roster"
done
