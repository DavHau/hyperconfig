# ./agent-job-interrupted.sh (an agent job's run cut off by a container
# restart or reboot is resumed at the container's start, ./agent-job.nix
# header, Restarts), with a real SQLite state.db: no marker = nothing; the
# marker of a run cut off mid-turn (no session_id in its log yet) finds its
# session by cwd and start time (not a subagent's, not an older run's) and
# raises the resume count; a session_id in the log wins; the prompt never
# reached the gateway = a fresh run; a stale, broken or foreign-path marker
# is dropped; the 4th cut-off without work in between gives up (exit 2),
# one after ten minutes of work does not; an unreadable state.db gives up
# loudly.
#
# ./agent-job-follow.sh with a stub hermes and gateway: planned gateway
# restarts use up none of its 3 resumes (a crashing gateway does), refusals
# in quick succession are one attempt, an answer from an empty session is
# recognised and never taken for the run's.
#
# ./agent-job-wait.sh with stub units and real locks: one deadline for all
# of them, whatever is still busy then is named, nothing waits past it.
{ pkgs }:
pkgs.runCommand "agent-job-resume-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.sqlite
      pkgs.util-linux
    ];
    script = ./agent-job-interrupted.sh;
    follow = ./agent-job-follow.sh;
    wait = ./agent-job-wait.sh;
  }
  ''
    set +e -uo pipefail
    fail() { echo "FAIL: $*"; exit 1; }
    L=$PWD/home/job
    mkdir -p $L
    db=$PWD/state.db
    sed -e "s|@logDir@|$L|g; s|@stateDb@|$db|g; s|@name@|job|g; s|@maxResumes@|3|g; s|@maxTotal@|6|g; s|@window@|86400|g" \
      $script > i.sh
    now=$(date +%s)
    sqlite3 $db "create table sessions (id text, source text, cwd text, parent_session_id text, started_at real, end_reason text);
      create table messages (id integer primary key, session_id text, timestamp real);
      insert into sessions values ('old-run', 'oneshot', '$L', null, $((now - 7200)), null);
      insert into sessions values ('the-run', 'oneshot', '$L', null, $((now - 50)), null);
      insert into sessions values ('its-child', 'subagent', '$L', 'the-run', $((now - 40)), null);
      insert into sessions values ('compacted', 'oneshot', '$L', 'the-run', $((now - 30)), null);
      insert into sessions values ('elsewhere', 'oneshot', '/home/other', null, $((now - 45)), null);"
    run() { said=$(bash i.sh 2>err); rc=$?; echo "rc=$rc out=$said err=$(cat err)"; }
    mark() { printf 'start=%s\nlog=%s\nresumes=%s\n' "$1" "$2" "''${3:-0}" > $L/.running; }

    # no marker: nothing to resume
    run; [ "$rc" = 1 ] && [ -z "$said" ] || fail "no marker"
    # cut off mid-turn: its log has no session_id yet; the session is the
    # run's own (cwd, top level, started after the marker)
    log=$L/2026-12-20T2130Z.log; echo "job: report in $log" > $log
    mark $((now - 60)) $log
    run; [ "$rc" = 0 ] || fail "mid-turn: want 0"
    [ "$said" = "the-run $log $((now - 60))" ] || fail "mid-turn: wrong session: $said"
    grep -qx 'resumes=1' $L/.running || fail "resume count not raised"
    # cut off again (the resumed run's follower): the log names it now
    printf 'session_id: from-log\n' >> $log
    run; [ "$rc" = 0 ] && [ "''${said%% *}" = from-log ] || fail "session_id in the log: $said"
    grep -qx 'resumes=2' $L/.running || fail "count 2"
    run; [ "$rc" = 0 ] || fail "third resume"
    # the 4th cut-off: give up, the marker goes
    run; [ "$rc" = 2 ] || fail "4th: want 2"
    [ ! -e $L/.running ] || fail "marker left after giving up"
    echo "$said $(cat err)" | grep -q 'cut off 3 times' || fail "give-up reason"
    # deploys keep restarting the container while the run works: each resume
    # wrote messages ten minutes later, so the count starts again ...
    printf 'start=%s\nlog=%s\nresumes=3\ntotal=4\nlast=%s\n' $((now - 60)) $log $((now - 3000)) > $L/.running
    sqlite3 $db "insert into messages values (1, 'from-log', $((now - 100)))"
    run; [ "$rc" = 0 ] && grep -qx 'resumes=1' $L/.running || fail "a run that works between restarts: want resumed"
    # ... but not without end, and not for a resume that got nowhere
    printf 'start=%s\nlog=%s\nresumes=1\ntotal=6\nlast=%s\n' $((now - 60)) $log $((now - 3000)) > $L/.running
    run; [ "$rc" = 2 ] || fail "total: want 2"
    printf 'start=%s\nlog=%s\nresumes=3\ntotal=3\nlast=%s\n' $((now - 60)) $log $((now - 200)) > $L/.running
    run; [ "$rc" = 2 ] || fail "no work since the last resume: want 2"
    # nor are the answers of an empty session that replaced it work of the run
    sqlite3 $db "insert into sessions values ('from-log', 'oneshot', '$L', null, $((now - 5000)), 'suspended');
      insert into sessions values ('empty', 'local', '$L', 'from-log', $((now - 200)), null);
      delete from messages; insert into messages values (2, 'empty', $((now - 100)))"
    printf 'start=%s\nlog=%s\nresumes=3\ntotal=3\nlast=%s\n' $((now - 60)) $log $((now - 3000)) > $L/.running
    run; [ "$rc" = 2 ] || fail "an empty session's rows are no work: want 2"
    sqlite3 $db "delete from sessions where id in ('from-log', 'empty')"
    # the prompt never reached the gateway: no session since the marker
    log2=$L/2026-12-20T2200Z.log; : > $log2
    mark $((now + 5)) $log2
    run; [ "$rc" = 1 ] && [ ! -e $L/.running ] || fail "never admitted: want a fresh run"
    # stale (older than the window), foreign path, broken: dropped
    mark $((now - 90000)) $log
    run; [ "$rc" = 1 ] && [ ! -e $L/.running ] || fail "stale marker"
    mark $((now - 60)) /etc/passwd
    run; [ "$rc" = 1 ] && [ ! -e $L/.running ] || fail "foreign log path"
    mark $((now - 60)) "$L/../x.log"
    run; [ "$rc" = 1 ] && [ ! -e $L/.running ] || fail "dot-dot log path"
    echo garbage > $L/.running
    run; [ "$rc" = 1 ] && [ ! -e $L/.running ] || fail "broken marker"
    # state.db unreadable while a session must be looked up: give up loudly
    log3=$L/2026-12-20T2300Z.log; : > $log3
    mark $((now - 60)) $log3
    mv $db $db.away
    run; [ "$rc" = 2 ] || fail "unreadable db: want 2"
    grep -q 'cannot read' err || fail "unreadable db: no reason"

    ##### the follower #####
    F=$PWD/f; mkdir -p $F/bin
    export F
    sed -e "s|@hermesHome@|$F|g; s|@gatewayUnit@|gw.service|g; s|@maxResumes@|3|g; s|@maxPlanned@|20|g; s|@maxQuick@|4|g" \
      -e "s|@backoff@|30 60|g; s|@pollSec@|1|g; s|@maxDbErrors@|3|g; s|@verdict@|$F/bin/verdict|g" \
      -e "s|@name@|job|g; s|@skill@|job|g; s|@verdictTag@|JOB|g; s|@resumeNote@||g" \
      -e "s|/run/current-system/sw/bin/hermes|$F/bin/hermes|g" $follow > follow.sh
    cat > $F/bin/verdict <<'E'
    last=$(grep -v -e '^ *$' -e '^session_id: ' "$1" | tail -n 1)
    echo "''${last:-none}"
    case "$last" in "JOB: done"*) exit 0 ;; esac
    exit 1
    E
    # seconds pass quickly here
    printf '%s\n' "exec ${pkgs.coreutils}/bin/sleep 0.002" > $F/bin/sleep
    # the gateway unit: $F/inv its instance, $F/crashes systemd's NRestarts
    cat > $F/bin/systemctl <<'E'
    case "$*" in
      *InvocationID*) cat $F/inv ;;
      *NRestarts*) cat $F/crashes ;;
    esac
    exit 0
    E
    # each `hermes chat --resume` plays the next line of $F/plan (the last
    # one again when it runs out)
    cat > $F/bin/hermes <<'E'
    [ "$1" = chat ] || exit 0
    n=$(( $(cat $F/calls) + 1 )); echo $n > $F/calls
    act=$(sed -n "''${n}p" $F/plan); [ -n "$act" ] || act=$(tail -n 1 $F/plan)
    row() { sqlite3 $F/state.db "insert into messages (session_id, role, content, active) values ('$1', 'assistant', '$2', 1)"; }
    case $act in
      deploy) row run working; echo "inv$n" > $F/inv; exit 75 ;;
      crash) row run working; echo "inv$n" > $F/inv; echo $n > $F/crashes; exit 75 ;;
      cut) row run working; exit 75 ;;
      refused) echo "Hermes couldn't start the model connection: admission_conflict."; exit 1 ;;
      empty) sqlite3 $F/state.db "update sessions set end_reason = 'suspended' where id = 'run';
               insert or ignore into sessions values ('fresh', 'local', 'run', null)"
             row fresh 'This conversation has no history.'; echo 'This conversation has no history.'; exit 0 ;;
      done) row run 'JOB: done'; echo 'JOB: done'; exit 0 ;;
    esac
    E
    for b in $F/bin/*; do sed -i '1i #!${pkgs.runtimeShell}' $b; done
    chmod +x $F/bin/*
    follow() { # what plan...
      what=$1; shift
      rm -f $F/state.db; echo 0 > $F/calls; echo 0 > $F/crashes; echo inv0 > $F/inv; printf '%s\n' "$@" > $F/plan
      sqlite3 $F/state.db "create table sessions (id text primary key, source text, parent_session_id text, end_reason text);
        create table messages (id integer primary key, session_id text, role text, content text, active integer);
        create table session_admissions (target_session_id text, status text);
        insert into sessions values ('run', 'oneshot', null, null);
        insert into messages (session_id, role, content, active) values ('run', 'user', 'go', 1)"
      echo 'session_id: run' > f.log
      FOLLOW_GATEWAY_INVOCATION=''${FIRST-inv0} PATH=$F/bin:$PATH timeout 120 bash follow.sh run f.log > f.out 2>&1
      rc=$?; calls=$(cat $F/calls)
      echo "== $what: rc=$rc calls=$calls"; cat f.log
    }
    follow "five deploys" deploy deploy deploy deploy deploy "done"
    [ "$rc" = 0 ] && [ "$calls" = 6 ] || fail "planned restarts used up the resumes"
    follow "a job that restarts its own gateway each time" deploy
    [ "$rc" = 1 ] && [ "$calls" = 8 ] || fail "self-restarting job: want 5 free rounds and 3 resumes, then give up"
    follow "a gateway that keeps crashing" crash
    [ "$rc" = 1 ] && [ "$calls" = 3 ] || fail "crashes: want 3 resumes, then give up"
    follow "turns cut off without a restart" cut
    [ "$rc" = 1 ] && [ "$calls" = 3 ] || fail "cut off: want 3 resumes, then give up"
    follow "refused twice, then taken" refused refused "done"
    [ "$rc" = 0 ] && [ "$calls" = 3 ] || fail "refusals: want done"
    grep -q '(2/3)' f.log && fail "two quick refusals counted as two attempts"
    follow "refused for good" refused
    [ "$rc" = 1 ] && [ "$calls" = 9 ] || fail "refused for good: want 3 attempts of 3 tries"
    follow "an empty session answers" empty "done"
    [ "$rc" = 0 ] && [ "$calls" = 2 ] || fail "empty session: want resumed again"
    grep -q "is not from the run's session" f.log || fail "empty session not recognised"
    grep -q '(2/3)' f.log && fail "the empty answer counted as an attempt of its own"

    ##### the wait #####
    W=$PWD/w; mkdir -p $W/bin $W/units; export W
    sed 's|@name@|job|g' $wait > wait.sh
    # $W/units/<unit>: its state; <unit>.timer: its next start, if any
    cat > $W/bin/systemctl <<'E'
    #!${pkgs.runtimeShell}
    for u; do :; done
    case "$*" in
      is-system-running) cat $W/system ;;
      *ActiveState*) cat $W/units/$u 2>/dev/null || echo inactive ;;
      *NextElapse*) cat $W/units/$u 2>/dev/null || true ;;
      *Job*) cat $W/units/$u.job 2>/dev/null || true ;;
    esac
    E
    chmod +x $W/bin/systemctl
    waits() { # seconds units locks -> $said, $took
      local t0=$SECONDS
      said=$(PATH=$W/bin:$PATH timeout 60 bash wait.sh $(($(date +%s) + $1)) "$2" "$3" 2>w.err) || fail "wait: rc=$?"
      took=$((SECONDS - t0)); echo "wait: said='$said' took=$took"
    }
    waits 30 "a.service b.service" "$W/no-such.lock"
    [ -z "$said" ] && [ "$took" -le 3 ] || fail "nothing busy: want no wait"
    echo activating > $W/units/a.service
    waits 3 "a.service b.service" ""
    [ "$said" = a.service ] && [ "$took" -le 6 ] || fail "a unit that runs for hours: want BUSY at the deadline"
    echo 77 > $W/units/q.service.job
    waits 2 "q.service" ""
    [ "$said" = q.service ] || fail "a unit whose start is still queued: want BUSY"
    # its catch-up is being decided; during the boot that waits for us
    echo active > $W/units/c-resume.service
    echo degraded > $W/system
    waits 2 "c.service" ""
    [ "$said" = c.service ] || fail "a job about to be caught up: want BUSY"
    echo starting > $W/system
    waits 30 "c.service" ""
    [ -z "$said" ] && [ "$took" -le 3 ] || fail "a resume unit that waits for the boot: want no wait"
    waits -100 "a.service" ""
    [ "$said" = a.service ] && [ "$took" -le 2 ] || fail "deadline already past: want no wait"
    (sleep 2; echo inactive > $W/units/a.service) &
    waits 30 "a.service" ""
    [ -z "$said" ] && [ "$took" -lt 20 ] || fail "a unit that ends: want free"
    : > $W/l.lock
    flock $W/l.lock sleep 20 & sleep 0.5
    echo activating > $W/units/a.service
    waits 3 "a.service" "$W/l.lock"
    [ "$said" = "a.service $W/l.lock" ] && [ "$took" -le 6 ] || fail "one deadline for all"
    echo inactive > $W/units/a.service
    date -d '+5 minutes' '+%a %F %T %Z' > $W/units/a.timer
    waits 3 "a.service" ""
    [ -z "$said" ] && [ "$took" -ge 2 ] && [ "$took" -le 6 ] || fail "a timer due soon: want its start awaited until the deadline"
    touch $out
  ''
