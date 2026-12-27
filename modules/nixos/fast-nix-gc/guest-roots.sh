# with-guest-gcroots COMMAND... (./default.nix sets `floor`)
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
max_wait=120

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
      exec "$@"
    fi
    sleep 1
  done
  wait "$job"
}

# Twice: the first start may join a run that read the links before now, and
# its result says nothing about the second.
update "$@" || true
if ! update "$@"; then
  if [[ -z $full ]]; then
    echo "guest-gcroots.service failed: no GC without the containers' GC roots" >&2
    exit 75
  fi
  echo "guest-gcroots.service failed, but the disk is nearly full: collecting with the roots there are" >&2
fi
exec "$@"
