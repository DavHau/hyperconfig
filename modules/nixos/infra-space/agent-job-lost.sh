# <job>-lost: was a start of this job (./agent-job-lost.nix) asked for, by its
# timer or by another unit, without its run ever starting? Exit 0 and the
# time it was asked for (epoch), else exit 1.
#
# A timer only queues the start. While the start waits for another unit
# (After=), a shutdown of the container cancels it without a trace: no
# journal line, no failed unit, and the timer's stamp says "done", so
# Persistent= does not catch up (2026-12-28: process-review; a reload or a
# switch keeps the queue). So the run itself leaves @logDir@/.started when
# it starts and when it ends; a stamp newer than that is a lost run. A unit
# that starts the job and notes it as done touches @logDir@/.requested
# first, which counts like the stamp.
#
# Not lost: still queued or running; the timer fires again within @soon@ s
# (that run is the catch-up); no repository yet (@checkout@: the unit's
# condition would skip the start, it is caught up later); no .started yet
# (the first look at a job: created here, so a rollout starts nothing).
# When /var/lib/systemd/timers was lost, systemd makes new stamps, and each
# job runs once. To give a lost run up by hand: touch @logDir@/.started
set -uo pipefail

asked=@stamp@
[ ! @logDir@/.requested -nt "$asked" ] || asked=@logDir@/.requested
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

[ -e @checkout@ ] && idle || exit 1
if [ ! -e "$started" ]; then
  # a new timer makes its first stamp by itself: that is no start, and a
  # .started from before it would make it look like one
  [ -e "$asked" ] || [ "$(systemctl show -p LoadState --value @name@.timer 2>/dev/null)" != loaded ] || exit 1
  (umask 077 && mkdir -p @logDir@) && touch "$started" # private, as the run's
  exit 1
fi
[ "$asked" -nt "$started" ] || exit 1
next=$(systemctl show -p NextElapseUSecRealtime --value @name@.timer 2>/dev/null)
if [ -n "$next" ] && due=$(date -d "$next" +%s 2>/dev/null) && [ "$due" -le $(($(date +%s) + @soon@)) ]; then
  exit 1
fi
# it may have fired just now
idle || exit 1
date -r "$asked" +%s
