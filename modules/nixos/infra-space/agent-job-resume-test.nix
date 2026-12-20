# ./agent-job-interrupted.sh (an agent job's run cut off by a container
# restart or reboot is resumed at the container's start, ./agent-job.nix
# header, Restarts), with a real SQLite state.db: no marker = nothing; the
# marker of a run cut off mid-turn (no session_id in its log yet) finds its
# session by cwd and start time (not a subagent's, not an older run's) and
# raises the resume count; a session_id in the log wins; the prompt never
# reached the gateway = a fresh run; a stale, broken or foreign-path marker
# is dropped; the 4th cut-off gives up (exit 2); an unreadable state.db
# gives up loudly.
{ pkgs }:
pkgs.runCommand "agent-job-resume-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.sqlite
    ];
    script = ./agent-job-interrupted.sh;
  }
  ''
    set +e -uo pipefail
    fail() { echo "FAIL: $*"; exit 1; }
    L=$PWD/home/job
    mkdir -p $L
    db=$PWD/state.db
    sed -e "s|@logDir@|$L|g; s|@stateDb@|$db|g; s|@name@|job|g; s|@maxResumes@|3|g; s|@window@|86400|g" \
      $script > i.sh
    now=$(date +%s)
    sqlite3 $db "create table sessions (id text, source text, cwd text, parent_session_id text, started_at real);
      insert into sessions values ('old-run', 'oneshot', '$L', null, $((now - 7200)));
      insert into sessions values ('the-run', 'oneshot', '$L', null, $((now - 50)));
      insert into sessions values ('its-child', 'subagent', '$L', 'the-run', $((now - 40)));
      insert into sessions values ('compacted', 'oneshot', '$L', 'the-run', $((now - 30)));
      insert into sessions values ('elsewhere', 'oneshot', '/home/other', null, $((now - 45)));"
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
    touch $out
  ''
