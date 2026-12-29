# <job>-lost: did this agent job's timer (./agent-job.nix) fire without its
# run ever starting? Exit 0 and the time it fired (epoch), else exit 1.
#
# A timer only queues the start. While the start waits for another unit
# (After=), a shutdown of the container cancels it without a trace: no
# journal line, no failed unit, and the timer's stamp says "done", so
# Persistent= does not catch up (2026-12-28: process-review; a reload or a
# switch keeps the queue). So the run itself leaves @logDir@/.started when
# it starts and when it ends; a stamp newer than that is a lost run.
#
# Not lost: still queued or running; the timer fires again within 20 min
# (that run is the catch-up); no repository yet (@checkout@: the unit's
# condition would skip the start, it is caught up later); no .started yet
# (the first look at a job: created here, so a rollout starts nothing).
# When /var/lib/systemd/timers was lost, systemd makes new stamps, and each
# job runs once. To give a lost run up by hand: touch @logDir@/.started
set -uo pipefail

stamp=@stamp@
started=@logDir@/.started

idle() {
  case "$(systemctl show -p ActiveState --value @name@.service 2>/dev/null)" in
    inactive | failed) ;;
    *) return 1 ;;
  esac
  case "$(systemctl show -p Job --value @name@.service 2>/dev/null)" in
    "" | 0) ;;
    *) return 1 ;;
  esac
}

[ -e "$stamp" ] && [ -e @checkout@ ] && idle || exit 1
if [ ! -e "$started" ]; then
  (umask 077 && mkdir -p @logDir@) && touch "$started" # private, as the run's
  exit 1
fi
[ "$stamp" -nt "$started" ] || exit 1
next=$(systemctl show -p NextElapseUSecRealtime --value @name@.timer 2>/dev/null)
if [ -n "$next" ] && due=$(date -d "$next" +%s 2>/dev/null) && [ "$due" -le $(($(date +%s) + 1200)) ]; then
  exit 1
fi
# it may have fired just now
idle || exit 1
date -r "$stamp" +%s
