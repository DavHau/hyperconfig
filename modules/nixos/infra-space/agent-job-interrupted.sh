# <job>-interrupted: was this agent job's last run (./agent-job.nix) cut
# off by a container restart or reboot, and which session continues it?
#
# The run writes @logDir@/.running (start=<epoch>, log=<its log>,
# resumes=<n>) before its prompt goes to the gateway and removes it when
# it ends, or when its unit is stopped outside a shutdown (ExecStopPost).
# A container restart (a som switch, deploy) or reboot leaves it behind:
# the unit, its client and the gateway's turn died together, nothing
# re-runs it (the timer already fired; the gateway's restart continue
# leaves unattended turns alone). At the container's start <job>-resume
# starts the job again, and its run asks this:
#
#   exit 0, prints "<session-id> <log> <start>": resume that session (the
#           follower, ./agent-job-follow.sh), appending to that log; the
#           marker's resume count is raised
#   exit 1: nothing to resume (no marker; a stale or broken one, removed;
#           one whose prompt the gateway never took, removed: a fresh run)
#   exit 2: give up, the run fails (resumed @maxResumes@ times in a row
#           without ten minutes of work in between, @maxTotal@ times in all, or
#           state.db unreadable; the reason on stderr, the marker removed)
set -uo pipefail

marker=@logDir@/.running
[ -f "$marker" ] || exit 1
start=$(sed -n 's/^start=//p' "$marker")
log=$(sed -n 's/^log=//p' "$marker")
n=$(sed -n 's/^resumes=//p' "$marker")
total=$(sed -n 's/^total=//p' "$marker")
last=$(sed -n 's/^last=//p' "$marker")
case $start in '' | *[!0-9]*) start=0 ;; esac
case $n in '' | *[!0-9]*) n=0 ;; esac
case $total in '' | *[!0-9]*) total=$n ;; esac
case $last in '' | *[!0-9]*) last=0 ;; esac
case $log in @logDir@/*.log) ;; *) log='' ;; esac
case $log in */../* | *[!A-Za-z0-9_./:-]*) log='' ;; esac

say() { echo "@name@-interrupted: $*" >&2; }

if [ -z "$log" ] || [ "$start" -lt $(($(date +%s) - @window@)) ]; then
  say "the marker of an interrupted run is broken or older than @window@ s: not resumed"
  rm -f "$marker"
  exit 1
fi
# hermes -Q prints the session id at its end; a run cut off mid-turn has
# none in its log: its session is the job's first top-level session since
# the run started (its cwd is the job's own directory, --in)
sid=$(grep -o '^session_id: [A-Za-z0-9_-]*$' "$log" 2>/dev/null | tail -n 1 | cut -d' ' -f2)
if [ -z "$sid" ]; then
  if ! sid=$(sqlite3 -readonly -bail -noheader -cmd '.timeout 30000' "file:@stateDb@?mode=ro" \
    "select id from sessions where cwd = '@logDir@' and coalesce(source, '') <> 'subagent'
       and coalesce(parent_session_id, '') = '' and started_at >= $start - 5
     order by started_at limit 1" 2>&1); then
    say "cannot read @stateDb@: $sid"
    rm -f "$marker"
    exit 2
  fi
fi
case $sid in *[!A-Za-z0-9_-]*) say "bad session id"; rm -f "$marker"; exit 2 ;; esac
if [ -z "$sid" ]; then
  say "the cut-off run's prompt never reached the gateway: a fresh run"
  rm -f "$marker"
  exit 1
fi
# A restart is not the run's failure (deploys restart this container): when
# the session still wrote messages ten minutes after its last resume, that
# resume worked and the count starts again.
if [ "$last" -gt 0 ]; then
  wrote=$(sqlite3 -readonly -bail -noheader -cmd '.timeout 30000' "file:@stateDb@?mode=ro" \
    "with recursive l(id) as (select '$sid' union select s.id from sessions s join l on s.parent_session_id = l.id
       join sessions p on p.id = l.id
       where coalesce(s.source, '') <> 'subagent'
         and coalesce(p.end_reason, '') not in ('suspended', 'session_reset'))
     select cast(coalesce(max(timestamp), 0) as integer) from messages where session_id in (select id from l)" 2>/dev/null) || wrote=0
  case $wrote in '' | *[!0-9]*) wrote=0 ;; esac
  [ $((wrote - last)) -lt 600 ] || n=0
fi
if [ "$n" -ge @maxResumes@ ] || [ "$total" -ge @maxTotal@ ]; then
  say "the run in $log was cut off $total times already: not resumed again"
  rm -f "$marker"
  exit 2
fi
printf 'start=%s\nlog=%s\nresumes=%s\ntotal=%s\nlast=%s\n' "$start" "$log" "$((n + 1))" "$((total + 1))" "$(date +%s)" \
  >"$marker.tmp" && mv "$marker.tmp" "$marker"
echo "$sid $log $start"
