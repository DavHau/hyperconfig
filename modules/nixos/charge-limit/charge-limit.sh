# charge-limit <verb> (header of ./default.nix). Runs as root from the units
# there; LIMIT is the everyday limit in percent.
#   apply           set the limit that holds now, read it back
#   request-full    ask for one full charge (the next apply allows 100 %)
#   request-normal  take that back
#   normal          request-normal and apply
#
# State in $STATE (/run, so a reboot is back to the everyday limit):
#   full-since  a one-time full charge was asked for at this time (epoch)
#   limit       what the EC last read back, empty if it did not answer
state=${STATE:-/run/charge-limit}
supplies=${SUPPLIES:-/sys/class/power_supply}
limit=${LIMIT:?}
# A one-time full charge ends after this long.
full_max=${FULL_MAX:-86400}

ec() { timeout -k 2 5 framework_tool --charge-limit "$@"; }

# "Minimum 0%, Maximum 80%" -> 80; empty if the EC did not answer.
read_limit() {
  { ec 2>&1 || true; } | sed -n 's/.*Maximum \([0-9]\{1,3\}\)%.*/\1/p' >"$state/limit.new"
  mv "$state/limit.new" "$state/limit"
  cat "$state/limit"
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

apply() {
  local want=$limit have try
  if full_active; then want=100; fi
  have=$(read_limit)
  if [ "$have" = "$want" ]; then
    echo "charge limit is $want %"
    return 0
  fi
  echo "charge limit is ${have:-unreadable}, setting $want %"
  # A few tries: right after a resume the EC can be busy.
  for try in 1 2 3; do
    ec "$want" || echo "try $try: framework_tool failed" >&2
    have=$(read_limit)
    if [ "$have" = "$want" ]; then
      echo "charge limit set, the EC reads back $have %"
      return 0
    fi
    sleep 1
  done
  echo "the EC did not take the charge limit: wanted $want %, reads back ${have:-nothing}" >&2
  return 1
}

mkdir -p "$state"
exec 9>"$state/lock"
flock -w 60 9

case "${1:-}" in
  apply) apply ;;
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
