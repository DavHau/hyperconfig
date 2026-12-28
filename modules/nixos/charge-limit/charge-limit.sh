# charge-limit <verb> (header of ./default.nix). Runs as root from the units
# there; LIMIT is the everyday limit in percent, BACKEND framework or sysfs.
#   apply           set the limit that holds now, read it back
#   request-full    ask for one full charge (the next apply allows 100 %)
#   request-normal  take that back
#   normal          request-normal and apply
#
# State in $STATE (/run, so a reboot is back to the everyday limit):
#   full-since  a one-time full charge was asked for at this time (epoch)
#   limit       what was last read back, empty without an answer
#   low-<BAT>   sysfs: lowest charge seen since the limit was last set anew
#   fault       why the last run failed
state=${STATE:-/run/charge-limit}
supplies=${SUPPLIES:-/sys/class/power_supply}
limit=${LIMIT:?}
# A one-time full charge ends after this long.
full_max=${FULL_MAX:-86400}

case "${BACKEND:?}" in
  framework)
    who="the EC"
    set_limit() { timeout -k 2 5 framework_tool --charge-limit "$1"; }
    # "Minimum 0%, Maximum 80%" -> 80
    get_limit() {
      timeout -k 2 5 framework_tool --charge-limit 2>&1 |
        sed -n 's/.*Maximum \([0-9]\{1,3\}\)%.*/\1/p'
    }
    ;;
  sysfs)
    who="the driver"
    # Every battery must have a threshold.
    set_limit() {
      local s f
      for s in "$supplies"/BAT*; do
        f=$s/charge_control_end_threshold
        [ -e "$f" ] || return 1
        timeout -k 2 5 tee "$f" <<<"$1" >/dev/null || return 1
      done
    }
    # One line if all batteries agree.
    get_limit() {
      timeout -k 2 5 cat "$supplies"/BAT*/charge_control_end_threshold 2>/dev/null | sort -u
    }
    ;;
esac

read_limit() {
  { get_limit || true; } >"$state/limit.new"
  mv "$state/limit.new" "$state/limit"
  cat "$state/limit"
}

# sysfs: the read-back may be just the driver's memory of the last write
# (asus-wmi), so look at what the battery does. Above the limit it must not
# charge (it gets half a minute to stop), nor have risen there: an ignored
# limit would look fine again once the battery is full. One that was full
# before the limit came is no fault, so the count starts afresh whenever
# the limit had to be set (apply) and after a reboot.
check_battery() {
  local s cap low above
  [ "$BACKEND" = sysfs ] || return 0
  [ "$want" = "$limit" ] || return 0
  for _ in $(seq 30); do
    above=
    for s in "$supplies"/BAT*; do
      cap=$(cat "$s/capacity" 2>/dev/null || true)
      [[ $cap =~ ^[0-9]+$ ]] || continue
      low=$(cat "$state/low-${s##*/}" 2>/dev/null || true)
      [[ $low =~ ^[0-9]+$ ]] || low=101
      if [ "$cap" -lt "$low" ]; then
        low=$cap
        echo "$low" >"$state/low-${s##*/}"
      fi
      [ "$cap" -gt $((want + 2)) ] || continue
      if [ "$(cat "$s/status" 2>/dev/null)" = Charging ]; then above="still charges"; fi
      if [ "$cap" -gt $((low + 3)) ]; then above="has charged from $low to $cap %,"; fi
    done
    [ -n "$above" ] || return 0
    sleep 1
  done
  fail "the limit does not hold: the battery $above above the limit of $want %"
}

fail() {
  echo "$1" >&2
  echo "$1" >"$state/fault"
  return 1
}

on_ac() {
  local s
  for s in "$supplies"/*; do
    [ "$(cat "$s/type" 2>/dev/null)" = Mains ] || continue
    [ "$(cat "$s/online" 2>/dev/null)" = 1 ] && return 0
  done
  return 1
}

nearly_full() {
  local s
  for s in "$supplies"/BAT*; do
    [ "$(cat "$s/capacity" 2>/dev/null || echo 0)" -ge 95 ] && return 0
  done
  return 1
}

end_full() {
  echo "one-time full charge over ($1): back to $limit %"
  rm -f "$state/full-since"
}

# Is a one-time full charge still running? Ends it when it is over.
full_active() {
  local since now
  [ -e "$state/full-since" ] || return 1
  since=$(cat "$state/full-since")
  now=$(date +%s)
  if [ $((now - since)) -ge "$full_max" ] || [ "$now" -lt "$since" ]; then
    end_full "time is up"
    return 1
  fi
  # Unplugged earlier (moving to another desk): it goes on. Judged by the
  # charge alone, as nothing runs here while the laptop sleeps.
  if ! on_ac && nearly_full; then
    end_full "full and unplugged"
    return 1
  fi
}

# Leaves the limit that holds now in $want.
apply() {
  local have before try refused
  want=$limit
  if full_active; then want=100; fi
  before=$(read_limit)
  if [ "$before" != "$want" ]; then
    echo "charge limit is ${before:-unreadable}, setting $want %"
    rm -f "$state"/low-*
  elif [ "$BACKEND" = framework ]; then
    echo "charge limit is $want %"
    return 0
  fi # sysfs: written every time, as the firmware may have forgotten it
  # A few tries: right after a resume the EC can be busy.
  for try in 1 2 3; do
    refused=
    if ! set_limit "$want"; then
      echo "try $try: writing the limit failed" >&2
      # The EC's own answer decides; the driver only repeats the old value.
      [ "$BACKEND" = framework ] || refused=1
    fi
    have=$(read_limit)
    if [ "$have" = "$want" ] && [ -z "$refused" ]; then
      if [ "$before" = "$want" ]; then
        echo "charge limit is $want %"
      else
        echo "charge limit set, $who reads back $have %"
      fi
      return 0
    fi
    sleep 1
  done
  fail "$who did not take the charge limit: wanted $want %, reads back ${have:-nothing}"
}

mkdir -p "$state"
exec 9>"$state/lock"
flock -w 60 9

case "${1:-}" in
  apply)
    apply
    check_battery
    rm -f "$state/fault"
    ;;
  request-full) date +%s >"$state/full-since" ;;
  request-normal) rm -f "$state/full-since" ;;
  normal)
    rm -f "$state/full-since"
    apply
    ;;
  *)
    echo "usage: charge-limit apply|request-full|request-normal|normal" >&2
    exit 2
    ;;
esac
