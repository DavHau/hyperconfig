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
#   exit 2: give up, the run fails (resumed @maxResumes@ times already, or
#           state.db unreadable; the reason on stderr, the marker removed)
set -uo pipefail

marker=@logDir@/.running
[ -f "$marker" ] || exit 1
start=$(sed -n 's/^start=//p' "$marker")
log=$(sed -n 's/^log=//p' "$marker")
n=$(sed -n 's/^resumes=//p' "$marker")
case $start in '' | *[!0-9]*) start=0 ;; esac
case $n in '' | *[!0-9]*) n=0 ;; esac
case $log in @logDir@/*.log) ;; *) log='' ;; esac
case $log in */../* | *[!A-Za-z0-9_./:-]*) log='' ;; esac

say() { echo "@name@-interrupted: $*" >&2; }

if [ -z "$log" ] || [ "$start" -lt $(($(date +%s) - @window@)) ]; then
  say "the marker of an interrupted run is broken or older than @window@ s: not resumed"
  rm -f "$marker"
  exit 1
fi
if [ "$n" -ge @maxResumes@ ]; then
  say "the run in $log was cut off $n times already: not resumed again"
  rm -f "$marker"
  exit 2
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
sed -i "s/^resumes=.*/resumes=$((n + 1))/" "$marker"
grep -q '^resumes=' "$marker" || echo "resumes=$((n + 1))" >>"$marker"
echo "$sid $log $start"
