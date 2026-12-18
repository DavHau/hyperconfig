# fast-nix-gc-pressure BELOW TARGET KEEP_RECENT (./default.nix): one
# fast-nix-gc --ensure-free TARGET when the store's free space is below
# BELOW. Skips while the daily fast-nix-gc runs, and while the last run
# left the store within 3 % of its result less than an hour ago (nothing
# new to free: the rest is alive), like nix's own availAfterGC rule.
below=$1
target=$2
keep_recent=$3
state=/var/lib/fast-nix-gc-pressure/last

avail_bytes() { df -B1 --output=avail /nix/store | tail -n1 | tr -d ' '; }

avail=$(avail_bytes)
if ((avail >= below)); then
  exit 0
fi
if systemctl is-active --quiet fast-nix-gc.service; then
  echo "daily fast-nix-gc is running; skip"
  exit 0
fi
now=$(date +%s)
if [[ -r $state ]]; then
  read -r last_t last_after <"$state" || true
  if [[ ${last_t:-} =~ ^[0-9]+$ && ${last_after:-} =~ ^[0-9]+$ ]] &&
    ((now - last_t < 3600 && avail * 100 >= last_after * 97)); then
    echo "free $avail, last run $((now - last_t)) s ago left $last_after: nothing new to free; skip"
    exit 0
  fi
fi
echo "free $avail < $below: collecting until $target is free"
rc=0
fast-nix-gc --ensure-free "$target" --keep-recent "$keep_recent" --no-vacuum || rc=$?
after=$(avail_bytes)
echo "$now $after" >"$state"
echo "free after: $after (exit $rc)"
exit "$rc"
