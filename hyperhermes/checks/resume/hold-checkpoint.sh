# Holds the lock of a dashboard's process checkpoint, as a second writer
# or a stalled disk does, from now until 2 s after a running command's
# interrupted wait has reached its hand-over, which then needs this lock.
#   hold-checkpoint.sh <checkpoint> <agent.log> <file: "held", then
#                      "released <hand-overs done by then>">
set -eu
count() { grep -c "$1" "$2" 2>/dev/null || true; }
begun='handing over foreground command'
before=$(count "$begun" "$2")
exec 9>>"$1.lock"
flock 9
echo held > "$3"
for _ in $(seq 900); do
  if [ "$(count "$begun" "$2")" != "$before" ]; then
    sleep 2
    echo "released $(count 'foreground command handed over at shutdown' "$2")" > "$3"
    exit 0
  fi
  sleep 0.1
done
echo "never reached" > "$3"
exit 1
