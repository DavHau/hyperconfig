# with-guest-gcroots COMMAND... (./default.nix sets `floor` and `max_count`)
# Bring the containers' GC roots up to date (../guest-gcroots), then run
# COMMAND, a GC. Without them it would delete what new links hold, so:
# - at least `floor` bytes free: wait for as long as the update gets on (it
#   fails by itself once stuck). If it fails, exit 75 without a GC: the
#   free-space GC tries again 30 s later, the daily one after 10 min; that
#   it keeps failing shows as guest-gcroots-failing@guest-gcroots.service.
# - less than that: a full disk stops everything, a lost build output only
#   costs a rebuild. Wait 2 min in all, then collect with the roots there
#   are; the update makes the newest first.
# - the disk fills up while this waits: exit 75 at once, too. COMMAND's
#   --keep-recent was chosen for more space, and the free-space GC starts
#   over with the one for a full disk.
# Then, unless nearly full, wait for the containers' limits as well, `max_count`
# seconds at most (som takes a few): links made anew before each GC would never be counted
# when it looks. If that fails or takes longer, the GC runs all the same, with
# the links not counted yet kept. Then the links are read once more.
max_wait=120

# The containers' own gcroots directories are theirs to write, at any time and
# without a limit: the GC goes by the copies ../guest-gcroots made of their
# links, and doesn't see the directories. Not before there are copies.
collect() {
  local own=/nix/var/nix/gcroots/per-container
  if [[ -e /var/lib/guest-gcroots/own-copied && -d $own ]]; then
    # shellcheck disable=SC2016
    exec unshare --mount --propagation private -- \
      bash -c 'mount -t tmpfs -o ro,size=4k,mode=0755 none "$0" && exec "$@"' "$own" "$@"
  fi
  exec "$@"
}

nearly_full() {
  local avail
  avail=$(df -B1 --output=avail /nix/store | tail -n1 | tr -d ' ') || return 1
  [[ $avail =~ ^[0-9]+$ ]] && ((avail < floor))
}
full=
if nearly_full; then full=1; fi

update() {
  systemctl start guest-gcroots.service &
  local job=$!
  while kill -0 "$job" 2>/dev/null; do
    if [[ -z $full ]] && nearly_full; then
      kill "$job" 2>/dev/null || true
      echo "the disk got nearly full while waiting for the containers' GC roots: starting over" >&2
      exit 75
    fi
    if [[ -n $full ]] && ((SECONDS >= max_wait)); then
      kill "$job" 2>/dev/null || true
      echo "nearly full and the containers' GC roots take over $max_wait s: collecting with those there are" >&2
      collect "$@"
    fi
    sleep 1
  done
  wait "$job"
}

# Twice: the first start may join a run that read the links before now, and
# its result says nothing about the second.
read_links() {
  update "$@" || true
  if ! update "$@"; then
    if [[ -z $full ]]; then
      echo "guest-gcroots.service failed: no GC without the containers' GC roots" >&2
      exit 75
    fi
    echo "guest-gcroots.service failed, but the disk is nearly full: collecting with the roots there are" >&2
  fi
}
read_links "$@"

limits() {
  local job n end=$((SECONDS + max_count))
  # twice, for the same reason
  for n in 1 2; do
    systemctl start guest-gcroots-account.service &
    job=$!
    while kill -0 "$job" 2>/dev/null; do
      if nearly_full; then
        kill "$job" 2>/dev/null || true
        echo "the disk got nearly full while the containers' GC roots were counted: starting over" >&2
        exit 75
      fi
      if ((SECONDS >= end)); then
        kill "$job" 2>/dev/null || true
        echo "counting the containers' GC roots takes over $max_count s: collecting without the new limits" >&2
        return
      fi
      sleep 1
    done
    if ! wait "$job" && ((n == 2)); then
      echo "guest-gcroots-account.service failed: collecting without all of the new limits" >&2
    fi
  done
}
# The links once more after it: nothing else reads one made meanwhile in a
# container's own gcroots. (Not counted yet, so kept.)
# GUEST_ROOTS_COUNT=0: not for a caller that only deletes certain paths.
if [[ -z $full && ${GUEST_ROOTS_COUNT:-1} != 0 ]]; then
  limits
  read_links "$@"
fi
collect "$@"
