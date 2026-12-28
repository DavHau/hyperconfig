# fast-nix-gc-pressure BELOW TARGET KEEP_RECENT MIN_GAIN MIN_INTERVAL MAX_INTERVAL FLOOR FLOOR_KEEP_RECENT
# (./default.nix, every 30 s). Below BELOW bytes free on the store's
# filesystem, runs one fast-nix-gc --ensure-free TARGET, unless:
# - another fast-nix-gc runs. Both this and the daily fast-nix-gc.service
#   take /run/fast-nix-gc/lock (directory 0700 root: no other user can
#   open it and hold it), this one non-blocking, so the two never
#   queue on gc.lock (a queued run also sizes --ensure-free before its
#   wait and then over-collects).
# - the last run ENDED less than BACKOFF s ago. BACKOFF starts at
#   MIN_INTERVAL, doubles (up to MAX_INTERVAL) after each run that freed
#   less than MIN_GAIN without getting back above BELOW, and resets after
#   any other run. Where the store is a minority of the filesystem (som's
#   pool), the space is held by other data: a full GC per hour freeing
#   nothing would hold gc.lock half the time and delete unrooted outputs
#   for no gain.
# - Within the backoff, a run still comes early (never before
#   MIN_INTERVAL) once MIN_GAIN less is free than after the last run, or
#   the paths that left the keep-recent window since then add up to
#   MIN_GAIN (narSize from nix's db; an upper bound of the new garbage).
#   Until 2026-12-28 that was MIN_GAIN * (BACKOFF / MIN_INTERVAL), 240 GB
#   on som after 8 h of backoff: the GC slept with ~50 GB of garbage there
#   while free space fell from 172 to 92 GB.
# - The daily run's end counts as a run (its lock wait included).
# - Below FLOOR (nearly full) no backoff, at most 5 min between runs, and
#   FLOOR_KEEP_RECENT (som: 0h): a burst of downloads fills the disk
#   within KEEP_RECENT, which protects exactly what fills it (som
#   2026-12-27: ~75 GB of unrooted Android SDK/NDK zips fetched in the
#   40 min before the disk was full, all of it kept by 3h).
# On a host with containers the GC first waits for their GC roots
# (./guest-roots.sh); exit 75 from there: no GC took place, next try in 30 s.
# Skips log at info (<6>), which the unit drops (LogLevelMax=notice);
# everything else, errors included, at the unit's SyslogLevel=notice.
below=$1
target=$2
keep_recent=$3
min_gain=$4
min_int=$5
max_int=$6
floor=$7
floor_keep_recent=$8
run=/run/fast-nix-gc
lock=$run/lock
dir=/var/lib/fast-nix-gc-pressure
state=$dir/state
db=/nix/var/nix/db/db.sqlite

say() { echo "$*"; }
skip() {
  echo "<6>$*"
  exit 0
}
avail_bytes() { df -B1 --output=avail /nix/store | tail -n1 | tr -d ' '; }
# --keep-recent in seconds. fast-nix-gc itself takes h/d/w/m, m = MONTHS
# (15m keeps everything), no s: use <n>h or <n>d.
secs() {
  local n=${1%[hd]}
  if ! [[ $n =~ ^[0-9]+$ ]]; then
    echo 0
    return
  fi
  case $1 in
  *d) echo $((n * 86400)) ;;
  *h) echo $((n * 3600)) ;;
  *) echo "$n" ;;
  esac
}

avail=$(avail_bytes)
if ((avail >= below)); then
  exit 0
fi

# tmpfiles makes it at boot (./default.nix); this covers a removal
install -d -m 0700 "$run"
exec 9>>"$lock"
if ! flock -n 9; then
  skip "free $avail < $below, but another fast-nix-gc runs; skip"
fi

now=$(date +%s)
# state: <start of the last run> <its end> <backoff> <bytes free after it>
last_start=0
last_end=0
last_free=0
backoff=$min_int
if [[ -r $state ]]; then
  read -r last_start last_end backoff last_free <"$state" || true
fi
# decimal, at most 12 digits (no octal "08", no overflow below)
num='^(0|[1-9][0-9]{0,11})$'
if ! [[ ${last_start:-} =~ $num ]]; then last_start=0; fi
if ! [[ ${last_end:-} =~ $num ]]; then last_end=$last_start; fi
if ! [[ ${backoff:-} =~ $num ]] || ((backoff < min_int)); then backoff=$min_int; fi
if ((backoff > max_int)); then backoff=$max_int; fi
# bytes: up to 18 digits; missing in a state file from before 2026-12-28
if ! [[ ${last_free:-} =~ ^(0|[1-9][0-9]{0,17})$ ]]; then last_free=0; fi
# A daily run that ended since counts as the last run (same backoff).
daily_end=$(stat -c %Y "$run/daily-end" 2>/dev/null || true)
if [[ $daily_end =~ ^[0-9]+$ ]] && ((daily_end > last_end && daily_end <= now)); then
  last_start=$daily_end
  last_end=$daily_end
  # what was free after it is not known
  last_free=0
fi

# Nearly full: no backoff, at most a 5 min gap (the stored backoff and
# its ramp stay as they are for when free space is back above FLOOR).
step=$min_int
stored=$backoff
if ((avail < floor)); then
  if ((min_int > 300)); then min_int=300; fi
  keep_recent=$floor_keep_recent
  backoff=$min_int
fi
# Wall clock: the state survives reboots. A clock that went backwards
# counts as elapsed (a disk filling up matters more than one extra run).
since=$((now - last_end))
if ((last_end > 0 && since >= 0 && since < backoff)); then
  if ((since < min_int)); then
    skip "free $avail < $below; last run ended ${since} s ago (< ${min_int} s); skip"
  fi
  if ((last_free - avail >= min_gain)); then
    say "free $avail < $below: $((last_free - avail)) less than after the last run (>= ${min_gain}): running before the ${backoff} s backoff ends"
  else
    # The paths the last run kept as recent (registered after its start
    # minus KEEP_RECENT; fewer after a run below FLOOR: an upper bound) and
    # that are past that window now. A full scan of ValidPaths (~1 s on
    # som): at most every MIN_INTERVAL (5 min at most).
    checked=$(stat -c %Y "$run/early-check" 2>/dev/null || echo 0)
    every=$((min_int < 300 ? min_int : 300))
    if ((now - checked >= 0 && now - checked < every)); then
      skip "free $avail < $below; backoff ${backoff} s (last run ended ${since} s ago); skip"
    fi
    touch "$run/early-check"
    kr=$(secs "$keep_recent")
    new=$(sqlite3 -readonly -cmd '.timeout 5000' "$db" \
      "select coalesce(sum(narSize), 0) from ValidPaths where registrationTime >= $((last_start - kr)) and registrationTime < $((now - kr))" \
      2>/dev/null) || new=0
    if ! [[ $new =~ ^[0-9]+$ ]]; then new=0; fi
    need=$min_gain
    if ((new < need)); then
      skip "free $avail < $below; backoff ${backoff} s (last run ended ${since} s ago), newly collectable at most ${new} < ${need}; skip"
    fi
    say "free $avail < $below: ${new} bytes left the keep-recent window since the last run (>= ${need}): running before the ${backoff} s backoff ends"
  fi
fi

say "free $avail < $below: collecting until $target is free (keeping the last $keep_recent)"
out=$dir/last-run.log
set +e
# WITH_GUEST_ROOTS (./default.nix): empty without containers
${WITH_GUEST_ROOTS:+"$WITH_GUEST_ROOTS"} fast-nix-gc --ensure-free "$target" --keep-recent "$keep_recent" --no-vacuum 2>&1 | tee "$out"
rc=${PIPESTATUS[0]}
set -e
if ((rc == 75)); then
  # ./guest-roots.sh: no GC took place. No state, so again in 30 s; a
  # failing guest-gcroots.service shows itself.
  say "no GC yet: the containers' GC roots are not up to date, or the disk got nearly full meanwhile"
  exit 0
fi
# "<n> store paths deleted, 1.23 GiB freed" (fast-nix-gc's format_size)
freed=$(awk '/ store paths deleted, .* freed$/ {
  u = $(NF - 1); m = 1
  if (u == "GiB") m = 1073741824; else if (u == "MiB") m = 1048576; else if (u == "KiB") m = 1024
  printf "%d", $(NF - 2) * m }' "$out")
if ! [[ $freed =~ ^[0-9]+$ ]]; then freed=0; fi
after=$(avail_bytes)
if ((rc == 0 && (freed >= min_gain || after >= below))); then
  backoff=$step
else
  backoff=$((stored * 2))
  if ((backoff > max_int)); then backoff=$max_int; fi
fi
if ((after < below)); then
  say "still only $after free (< $below) after freeing $freed: the rest is alive or outside the store; next run in >= ${backoff} s unless new paths become collectable or $min_gain less is free (5 min below $floor)"
fi
# Also after a failed run: a failing GC must not retry every 30 s.
rm -f "$run/early-check"
printf '%s %s %s %s\n' "$now" "$(date +%s)" "$backoff" "$after" >"$state.tmp"
mv "$state.tmp" "$state"
say "freed $freed, free after: $after (exit $rc), backoff ${backoff} s"
exit "$rc"
