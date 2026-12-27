# <job>-follow <session-id> <log>: an agent job's client (./agent-job.nix;
# the nightly bump's first) lost its turn (./nixpkgs-bump.nix says how:
# the gateway dropped the client's websocket on a keepalive timeout
# under load, or restarted). The turn
# lives in the gateway, not in the client, so this follows the session
# itself, by its rows in the agent's state.db (read-only):
#
#   1. wait until the session has no turn queued or running;
#   2. if one of its replies is the run's report (its last non-empty line
#      a `@verdictTag@: <word>` line), append that reply to the log: done;
#   3. otherwise the turn was cut off (a gateway restart interrupts it and
#      never re-runs it; a lost one is fenced `unknown`): acknowledge an
#      unknown turn, then resume the session with a short message that
#      says so, at most @maxResumes@ times, and go back to 1.
#
# What counts as one of those resumes: a round that got a turn and came back
# without a report. Not counted: a round after a planned restart of the
# gateway (a deploy; at most @maxPlanned@, and at most @maxQuick@ of them within ten
# minutes of the last one: a job that restarts its own gateway), and a resume that never became a
# turn (refused at once, or answered by some other, empty session): that is
# tried again within the same round after @backoff@ seconds
# (2026-12-28: three deploys and two refusals 3 s apart ended the bump).
#
# Exit 0 when the log now ends with an ok verdict (<job>-verdict
# decides), 1 otherwise. Never sends the original
# prompt again: the session holds it, and the agent picks up its own
# workspace and logs (the skill's liveness stamp keeps the next night out
# while it is quiet, and the unit stays active while this waits).
set -uo pipefail

[ $# = 2 ] || { echo "usage: @name@-follow <session-id> <log>" >&2; exit 2; }
sid=$1
log=$2
case "$sid" in
  *[!A-Za-z0-9_-]*) echo "@name@-follow: bad session id" >&2; exit 2 ;;
esac

db="file:@hermesHome@/state.db?mode=ro"
hermes=/run/current-system/sw/bin/hermes
unit="@gatewayUnit@"
max_resumes="@maxResumes@"
max_planned="@maxPlanned@"
max_quick="@maxQuick@"
backoff="@backoff@"
poll="@pollSec@"

say() { echo "@name@-follow: $*" | tee -a "$log" >&2; }

q() { sqlite3 -readonly -bail -noheader -cmd '.timeout 30000' "$db" "$1"; }

# The run's session and the rows a compaction continued it in (never its
# subagents' sessions, nor a fresh session that replaced it: that one has
# none of the run's history, whatever it answers).
lineage="with recursive l(id) as (select '$sid' union
  select s.id from sessions s join l on s.parent_session_id = l.id
  join sessions p on p.id = l.id
  where coalesce(s.source, '') <> 'subagent'
    and coalesce(p.end_reason, '') not in ('suspended', 'session_reset')) select id from l"

# Unreadable (a wrong path, a lock held for minutes): counts as busy,
# at most @maxDbErrors@ polls in a row, then the follower gives up.
db_errors=0
busy() {
  local n
  if ! n=$(q "select count(*) from session_admissions
         where target_session_id in ($lineage) and status in ('queued', 'started')"); then
    db_errors=$((db_errors + 1))
    say "cannot read the session's state ($db_errors/@maxDbErrors@)"
    [ "$db_errors" -lt @maxDbErrors@ ] || return 2
    return 0
  fi
  db_errors=0
  [ "$n" != 0 ]
}

unknown() {
  local n
  n=$(q "select count(*) from session_admissions
         where target_session_id in ($lineage) and status = 'unknown'") || return 1
  [ "$n" != 0 ]
}

# The newest message row of the run's sessions (0: none). The gateway's own
# restart continue is an internal turn with no admission row, so busy()
# cannot see it; its message rows can.
last_msg() { q "select coalesce(max(id), 0) from messages where session_id in ($lineage)"; }

# A turn busy() cannot see runs while message rows keep landing: wait
# until there was none for 90 s and nothing is queued or running.
wait_quiet() {
  local last cur quiet=0
  last=$(last_msg) || return 1
  while [ "$quiet" -lt 90 ]; do
    sleep 1
    cur=$(last_msg) || return 1
    if [ "$cur" = "$last" ] && ! busy; then
      quiet=$((quiet + 1))
    else
      quiet=0
      last=$cur
    fi
  done
}

# The newest reply that is the run's report, if any.
report() {
  local ids id text
  ids=$(q "select id from messages where session_id in ($lineage) and active = 1
           and role = 'assistant' and coalesce(content, '') <> '' order by id desc limit 200") || return 1
  for id in $ids; do
    text=$(q "select content from messages where id = $id") || return 1
    if printf '%s\n' "$text" | grep -v -e '^[[:space:]]*$' | tail -n 1 |
      grep -qxE '@verdictTag@: [a-z-]+( .*)?'; then
      printf '%s\n' "$text"
      return 0
    fi
  done
  return 1
}

# Sleeps one second at a time (no long sleeps), $1 seconds in all.
pause() { local i; for ((i = 0; i < $1; i++)); do sleep 1; done; }

wait_idle() {
  local rc
  say "waiting for session $sid to finish its turn in the gateway"
  while :; do
    busy
    rc=$?
    [ "$rc" = 0 ] || break
    pause "$poll"
  done
  [ "$rc" = 1 ]
}

wait_gateway() {
  local i
  for ((i = 0; i < 600; i++)); do
    systemctl is-active -q "$unit" && return 0
    sleep 1
  done
  return 1
}

continue_msg=$(mktemp)
trap 'rm -f "$continue_msg"' EXIT
cat >"$continue_msg" <<'EOF'
The nightly runner lost this turn: the gateway disconnected or restarted
while you worked, so your last turn was cut off (background processes it
started may have been killed). Continue the @name@ job from where you
were: check your workspace, logs and builds as they are now, redo what
did not finish, and follow the @skill@ skill to the report. End with
the skill's @verdictTag@ line.@resumeNote@
EOF

# The gateway instance the run's last turn went to (agent-job.nix); empty:
# unknown, so a restart is assumed.
gateway_invocation=${FOLLOW_GATEWAY_INVOCATION:-}
gateway_restarted() {
  local cur
  cur=$(systemctl show -p InvocationID --value "$unit" 2>/dev/null) || return 0
  [ -z "$gateway_invocation" ] || [ "$cur" != "$gateway_invocation" ]
}
# Restarted by a job (a deploy, systemctl restart), not by Restart= after a
# crash: systemd counts only the latter in NRestarts.
planned_restart() {
  [ -n "$gateway_invocation" ] && gateway_restarted &&
    [ "$(systemctl show -p NRestarts --value "$unit" 2>/dev/null)" = 0 ]
}

# One resume of the session. 0: it got a turn (or one is under way); 1: it
# never became one. Ends the script when the log has the run's verdict.
resume_once() {
  local before after rc last t0=$SECONDS
  if unknown; then
    say "acknowledging the lost turn (hermes sessions discard)"
    "$hermes" sessions discard "$sid" --yes >>"$log" 2>&1 || say "discard failed"
  fi
  gateway_invocation=$(systemctl show -p InvocationID --value "$unit" 2>/dev/null || true)
  before=$(last_msg) || before=
  "$hermes" chat -Q --resume "$sid" --query-file "$continue_msg" >>"$log" 2>&1
  rc=$?
  [ "$rc" = 0 ] || say "resumed client exited $rc"
  # Its own verdict ends it (failed too: already in the log); a lost
  # client again: the next round waits for the turn and looks.
  last=$(@verdict@ "$log") && exit 0
  case "$last" in "@verdictTag@: "*) exit 1 ;; esac
  busy && return 0
  after=$(last_msg) || return 0
  [ -n "$before" ] && [ "$after" = "$before" ] || return 0
  if [ "$rc" = 0 ]; then
    say "that answer is not from the run's session (nothing was added to $sid): an empty session answered"
    return 1
  fi
  [ $((SECONDS - t0)) -ge 60 ]
}

resumes=0
planned=0
quick=0
last_planned=0
while :; do
  wait_idle || { say "cannot read state.db; giving up"; break; }
  if text=$(report); then
    say "the session's report:"
    printf '%s\n\nsession_id: %s\n' "$text" "$sid" >>"$log"
    break
  fi
  wait_gateway || { say "$unit is not running; giving up"; break; }
  now=$(date +%s)
  if planned_restart && [ "$planned" -lt "$max_planned" ] &&
    { [ $((now - last_planned)) -ge 600 ] || [ "$quick" -lt "$max_quick" ]; }; then
    [ $((now - last_planned)) -ge 600 ] || quick=$((quick + 1))
    last_planned=$now
    planned=$((planned + 1))
    count="after planned restart $planned, not counted; $resumes/$max_resumes used"
  elif [ "$resumes" -ge "$max_resumes" ]; then
    say "no report after $resumes resumes; giving up"
    break
  else
    resumes=$((resumes + 1))
    count="$resumes/$max_resumes"
  fi
  # A restarted gateway continues a turn its restart cut short by itself
  # (agent.restart_auto_continue): give it 120 s to start that turn
  # before sending ours, so the session is not continued twice (only
  # after a restart: otherwise nobody else continues it). Its
  # continue writes no admission row: new message rows show it.
  base=$(last_msg) || base=
  picked_up=
  grace=120
  gateway_restarted || grace=0  # no restart: nobody else continues it
  for ((i = 0; i < grace; i++)); do
    if busy; then picked_up=1; break; fi
    cur=$(last_msg) || cur=$base
    if [ -n "$base" ] && [ "$cur" != "$base" ]; then picked_up=1; break; fi
    sleep 1
  done
  if [ -n "$picked_up" ]; then
    say "the gateway continues the turn itself ($count)"
    # the next round compares with this instance: only a further restart is free
    gateway_invocation=$(systemctl show -p InvocationID --value "$unit" 2>/dev/null || true)
    wait_quiet || { say "cannot read state.db; giving up"; break; }
    continue
  fi
  say "no report yet: resuming session $sid ($count)"
  resume_once && continue
  for delay in $backoff; do
    say "the session took no turn; trying again in $delay s (same attempt)"
    pause "$delay"
    wait_gateway || break
    resume_once && break
  done
done
@verdict@ "$log" >/dev/null
