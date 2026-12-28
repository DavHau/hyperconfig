# Test of ./server.py and ./client.py without a VM (check remote-checks;
# with sshd and the real nix: ./vm-test.nix):
# real git, a stub ssh that runs the forced command, a stub nix, and files
# in place of /proc and the free disk space. The results come back the same
# from there and from here; an unreachable or full machine means here; disk
# is reserved per item; the oldest goes first, an abandoned or replaced one goes; a repair passes the memory limit but not the disk's;
# a crash resumes at the item it was at, and gives up the third time; the
# service's own stop does not count; the key can do nothing else.
{ pkgs }:
let
  inherit (import ./package.nix {
    inherit pkgs;
    host = "there";
  }) server client;
in
pkgs.runCommand "remote-checks-test"
  {
    nativeBuildInputs = [
      pkgs.git
      pkgs.jq
      pkgs.procps
      pkgs.util-linux
      server
      client
    ];
  }
  ''
    # The state is in memory: the server syncs each change to disk, and holds its
    # lock meanwhile. On 2026-12-28 som stood still for 66 s, and "ord2 does not
    # wait" was all this test had to say; its limits are for hangs only now.
    state=$(mktemp -d /dev/shm/remote-checks.XXXXXX); ln -s $state state
    export HOME=/build REMOTE_CHECKS_STATE=$state REMOTE_CHECKS_PROC=/build/proc REMOTE_CHECKS_DISK=/build/disk REMOTE_CHECKS_DAEMON=/build/daemon
    export SETTLE_SECONDS=0 ABANDONED_SECONDS=8 NO_ROOM_SECONDS=1000 REMOTE_POLL=0.2 REMOTE_CHECK_REPO=/build/src CALLS=/build/calls
    mkdir -p bin proc/pressure proc/sys/kernel/random go; touch calls
    echo b0 > proc/sys/kernel/random/boot_id
    free_() { echo "MemAvailable: $(($1 * 1048576)) kB" > proc/meminfo; echo "$2" > disk.new; mv disk.new disk; }
    io() { echo "full avg10=0.00 avg60=$1.00 avg300=0.00 total=0" > proc/pressure/io; }
    io 0; free_ 60 100

    # nix: notes the call and where; "wait-X" goes on when go/X is there
    cat > bin/nix <<'E'
    #!${pkgs.runtimeShell}
    for a; do :; done
    echo $$ >> /build/nix-pids
    echo "''${WHERE:-here} ''${a#*#}" >> $CALLS
    case ''${a#*#} in
      *wait-*) while [ ! -e /build/go/''${a##*wait-} ]; do sleep 0.1; done ;;
      *newdaemon*) [ -z "$WHERE" ] || { echo "oom_kill 0" > /build/daemon; exit 1; } ;;
      *vmkill*) [ -z "$WHERE" ] || { echo "oom_kill $RANDOM$RANDOM" > /build/daemon; exit 1; } ;;
      *oom*) [ -z "$WHERE" ] || kill -9 $$ ;;
      *.drvme.*) echo -n /nix/store/00000000000000000000000000000000-me.drv; exit 0 ;;
      *bad*) echo broken >&2; exit 3 ;;
    esac
    echo -n "out of ''${a#*#}"
    E
    cat > bin/ssh <<'E'
    #!${pkgs.runtimeShell}
    [ ! -e /build/down ] || { echo "no route to host" >&2; exit 255; }
    while [ "$1" = -o ]; do shift 2; done
    shift
    export SSH_ORIGINAL_COMMAND="$*"
    if [ -e /build/lose-start ] && [[ $* == start\ * ]]; then rm /build/lose-start; exit 255; fi
    # the answer to a start gets lost, and the job has begun
    if [ -e /build/lose ] && [[ $* == start\ * ]]; then rm /build/lose; remote-checks ssh > /dev/null; sleep 3; exit 255; fi
    exec remote-checks ssh
    E
    chmod +x bin/*; export PATH=$PWD/bin:$PATH

    git init -q src; git -C src -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
    rev=$(git -C src rev-parse HEAD)
    # run outside the sandbox it must not reach the real nix, nor stay behind
    export REMOTE_CHECKS_NIX=$PWD/bin/nix
    cleanup() {
      local rc=$? p
      set +e
      for p in ''${pid:-} $(jobs -pr); do kill $p 2>/dev/null; done
      [ ! -e nix-pids ] || kill_nix
      rm -rf "$state"
      exit $rc
    }
    trap cleanup EXIT
    serve() { WHERE=there setsid remote-checks serve & pid=$!; }
    fail() { echo "FAILED: $1"; tail -n 30 *.log calls state/jobs/*/log; exit 1; }
    until_() { local end=$((SECONDS + 240)); while [ $SECONDS -lt $end ]; do if eval "$1"; then return 0; fi; sleep 0.1; done; return 1; }
    # the machine goes down: everything dies at once, another boot id
    # by the pids the stub noted, never by name: this text gets run outside
    # the sandbox too, where "bin/nix" is every agent's nix
    kill_nix() {
      local p; for p in $(cat nix-pids); do
        if tr '\0' ' ' 2>/dev/null < /proc/$p/cmdline | grep -qF "$PWD/bin/nix "; then kill -9 $p; fi
      done
    }
    crash() { echo b$RANDOM$RANDOM > proc/sys/kernel/random/boot_id; kill -9 $pid; kill_nix; wait $pid 2>/dev/null || :; }
    serve
    # (ping answers without the service)
    until_ '[ -e state/repo.git/refs ] && ssh x ping | grep -q ^ok' || fail "no service"

    # there; one bad item fails the run, the others still go
    remote-check a.log $rev eval:som good || fail "a good run"
    grep -q "^on there" a.log && grep -q "^eval:som rc=0" a.log && grep -q "^good rc=0" a.log && [ "$(tail -n1 a.log)" = exit=0 ] || fail "its log"
    ! grep -q ^here calls || fail "it ran here"
    rc=0; remote-check b.log $rev bad1 good || rc=$?
    [ $rc = 1 ] && grep -q "^bad1 rc=3" b.log && grep -q "^good rc=0" b.log && [ "$(grep -c ^exit= b.log)" = 1 ] || fail "a bad run"
    # picked up again, not run again; RETRY runs it again
    n=$(wc -l < calls); remote-check a2.log $rev eval:som good; [ "$(wc -l < calls)" = $n ] || fail "a finished run ran again"
    RETRY=1 remote-check a2.log $rev eval:som good; [ "$(wc -l < calls)" = $((n + 2)) ] || fail "RETRY"
    # an evaluation is remembered for a landing (tools/land-build), a failed one not
    export LAND_BUILD_CACHE=$PWD/lb
    remote-check ev.log $rev eval:drvme || fail "an evaluation"
    LOCAL=1 remote-check ev2.log $rev eval:drvme bad2 || :
    [ "$(cat lb/*)" = /nix/store/00000000000000000000000000000000-me.drv ] && ls lb | grep -qx "$(git -C src rev-parse HEAD^{tree})-nixosConfigurations.drvme.config.system.build.toplevel" || fail "an evaluation is not remembered"
    # nor one that another run wrote into the same log
    rm -r lb; remote-check ev3.log $rev wait-shared & ev3=$!
    until_ 'grep -q "there .*wait-shared" calls' || fail "ev3 did not start"
    { printf '%4096s\n' ""; echo /nix/store/00000000000000000000000000000000-me.drv; echo "eval:drvme rc=0 "; } >> ev3.log
    touch go/shared; wait $ev3 && grep -q "^eval:drvme" ev3.log && [ ! -e lb ] || fail "another run's evaluation is remembered"
    echo "ok: runs there"

    # unreachable: here, with the same kind of log
    touch down
    remote-check c.log $rev eval:som good || fail "unreachable"
    grep -q "^not on there: no route" c.log && grep -q "^here nixosConf" calls && [ "$(tail -n1 c.log)" = exit=0 ] || fail "not here instead"
    rm down
    # full: here after REMOTE_WAIT, and not there as well later
    free_ 60 51
    REMOTE_WAIT=1 remote-check d.log $rev full1 || fail "a full disk"
    grep -q "^not on there: no room" d.log && grep -q "^here .*full1" calls || fail "full, but not here"
    free_ 60 100; sleep 2.5; ! grep -q "^there .*full1" calls || fail "a cancelled job ran"
    # a repair too: it must not wait there for ever
    free_ 60 51
    REMOTE_WAIT=1 REPAIR=1 timeout 60 remote-check d2.log $rev full2 || fail "a repair and a full disk"
    # the oldest goes first: an evaluation, for which there is room, does
    # not pass a build that waits for disk, and seven more keep their order
    free_ 60 60
    remote-check d3.log $rev full3 & d3=$!
    until_ 'ssh x ping | grep -q waiting=1' || fail "full3 does not wait"
    remote-check d4.log $rev eval:small & d4=$!
    until_ 'ssh x ping | grep -q waiting=2' || fail "a younger run passed an older one"
    sleep 2.5; ! grep -q "^there .*small" calls || fail "a younger run passed an older one that needs more"
    for i in 1 2 3 4 5 6 7; do
      remote-check q$i.log $rev ord$i & q[$i]=$!
      until_ "ssh x ping | grep -q waiting=$((i + 2))" || fail "ord$i does not wait"
    done
    # nobody asks for the first any more: it goes, and the next has its turn
    kill $d3; wait $d3 || :
    until_ 'grep -q "^there .*small" calls' || fail "an abandoned run holds up the line"
    ! grep -q "full3" calls || fail "an abandoned run ran"
    free_ 60 200; wait $d4 "''${q[@]}" || fail "the line"
    # (by the server's own times: they start at once, and the stubs race)
    [ "$(jq -rs 'map(select(.items[0] | startswith("ord"))) | sort_by(.started) | map(.items[0][3:]) | add' state/jobs/*/job.json)" = 1234567 ] || fail "not in order"
    # killed there: says nothing about the commit, so here, and not kept
    free_ 60 200
    for i in 1 2; do remote-check o.log $rev oom || fail "killed there"; done
    grep -q "^not on there: no result" o.log && [ "$(grep -c "^there .*oom" calls)" = 2 ] || fail "a killed run is kept"
    # so for a build whose VM was killed, where nix only says that it failed
    echo "oom_kill 0" > daemon
    remote-check vk.log $rev vmkill && grep -q "^not on there: no result" vk.log || fail "a build killed there counts as the commit's failure"
    # what has begun there is not run here as well
    touch lose; remote-check l.log $rev wait-l & l=$!
    until_ 'grep -q "there .*wait-l" calls' || fail "l did not start"
    sleep 4; touch go/l; wait $l && ! grep -q "^here .*wait-l" calls || fail "ran in both places"
    [ ! -e lose ] || fail "no answer was lost: that proves nothing"
    # one that can't be started ends, and holds up nobody
    chmod -x bin/nix
    remote-check ns.log $rev unstartable & ns=$!
    until_ 'grep -q "could not be started" state/jobs/*/log' || fail "one that can't be started stays"
    chmod +x bin/nix; wait $ns || :
    # a retry that never got there does not return the old result
    ! remote-check rt.log $rev bad-rt || fail "bad-rt"
    touch lose-start
    ! RETRY=1 remote-check rt.log $rev bad-rt || fail "bad-rt again"
    grep -q "^not on there" rt.log && [ "$(grep -c "^here .*bad-rt" calls)" = 1 ] || fail "a retry returned the old result"
    # the disk is swamped, also by others' work
    io 90; REMOTE_WAIT=10 remote-check i.log $rev swamped; grep -q "^not on there: .*busy" i.log || fail "starts on a swamped disk"; io 0
    # a caller that gives up does not take the job from another
    free_ 60 51
    remote-check k1.log $rev both & k1=$!
    until_ 'ssh x ping | grep -q "waiting=[12]"' || fail "both does not wait"
    sleep 1; REMOTE_WAIT=1 remote-check k2.log $rev both || fail "the one that gave up"
    free_ 60 200; wait $k1 || fail "the other"
    grep -q "^on there" k1.log && ! grep -q "^not on" k1.log && [ "$(grep -c "^there .*both" calls)" = 1 ] || fail "lost its job to the one that gave up"
    echo "ok: falls back"

    # disk: 50 stay free and each build may need 15, so 90 is enough for two
    free_ 60 90
    for i in 1 2 3; do remote-check w$i.log $rev wait-w$i & done
    until_ '[ "$(grep -c "there .*wait-w" calls)" = 2 ]' || fail "not two builds"
    sleep 2.5; [ "$(grep -c "there .*wait-w" calls)" = 2 ] || fail "a third build with no disk for it"
    ssh x ping | grep -q "running=2 waiting=1" || fail "ping"
    # memory short: a repair starts, others don't; short disk stops it too
    free_ 5 200
    REPAIR=1 remote-check r1.log $rev rep1 || fail "a repair waits for memory"
    free_ 5 60
    REPAIR=1 remote-check r2.log $rev rep2 & r2=$!
    sleep 2.5; ! grep -q "there .*rep2" calls || fail "a repair starts into a full disk"
    free_ 60 200; wait $r2 || fail "that repair never ran"
    touch go/w1 go/w2 go/w3
    until_ '[ "$(cat w[123].log | grep -c ^exit=0)" = 3 ]' || fail "the three"
    # a newer version of the same change by the same agent ends the older
    # one's runs, waiting and running; another agent's, and other changes' stay
    commit() { git -C src cat-file commit $rev | sed "s/^\(committer .*>\) .*/\1 $2 +0000\nchange-id $1/" | git -C src hash-object -t commit -w --stdin; }
    v1=$(commit chg 1000) v2=$(commit chg 2000) o1=$(commit other 1000)
    free_ 60 200
    export NIX_SLOT_OWNER=me
    remote-check v1.log $v1 wait-v1 & v1p=$!
    until_ 'grep -q "there .*wait-v1" calls' || fail "v1 did not start"
    NIX_SLOT_OWNER=you remote-check y.log $v1 wait-y & y=$!
    remote-check o1.log $o1 wait-o1 & o=$!
    until_ 'grep -q "there .*wait-y" calls && grep -q "there .*wait-o1" calls' || fail "y and o1 did not start"
    free_ 60 51
    remote-check v1b.log $v1 late & v1b=$!
    until_ 'ssh x ping | grep -q "running=3 waiting=1"' || fail "late does not wait"
    remote-check v2.log $v2 new & v2p=$!
    ! wait $v1p && ! wait $v1b && [ "$(tail -qn1 v1.log v1b.log | sort -u)" = exit=replaced ] || fail "older versions stay"
    until_ '! pgrep -f "bin/nix.*wait-v1"' || fail "a replaced run goes on"
    ! grep -q late calls || fail "a replaced run ran here"
    until_ 'ssh x ping | grep -q "running=2 waiting=1"' || fail "the others' runs"
    # an older version started later replaces nothing
    remote-check v1c.log $v1 again & v1c=$!
    until_ 'ssh x ping | grep -q "running=2 waiting=2"' || fail "an older version replaced a newer"
    free_ 60 200; touch go/y go/o1
    wait $y $o $v2p $v1c || fail "the runs that stay"
    # replaced and at once started again: its own result, not the old process's
    free_ 60 200
    p1=$(commit fast 1000) p2=$(commit fast 2000)
    git -C src push -q /build/state/repo.git $p1:refs/agent/$p1 $p2:refs/agent/$p2
    ssh x start $p1 0 0 me bad-x wait-p > /dev/null
    until_ 'grep -q "there .*wait-p" calls' || fail "p1 did not start"
    ssh x start $p2 0 0 me eval:p2 > /dev/null; ssh x start $p1 0 0 me bad-x wait-p > /dev/null
    touch go/p
    ! remote-check p1.log $p1 bad-x wait-p && grep -q "^bad-x rc=3" p1.log && [ "$(grep -c "^bad-x rc" p1.log)" = 1 ] || fail "a run started again took the old one's result"
    unset NIX_SLOT_OWNER
    echo "ok: replaced"

    # each item needs its own room: none starts into what the first left
    free_ 60 200
    REMOTE_WAIT=2 remote-check m.log $rev wait-m later & m=$!
    until_ 'grep -q "there .*wait-m" calls' || fail "m did not start"
    free_ 60 55; touch go/m
    wait $m || fail "a job that found no room later"
    ! grep -q "there .*later" calls && grep -q "^here .*later" calls || fail "a later item started into a full disk"
    free_ 60 200
    echo "ok: admission"

    # a crash: goes on by itself at the item it was at; the caller waits on
    remote-check e.log $rev first wait-e & e=$!
    until_ 'grep -q "there .*wait-e" calls' || fail "e did not start"
    crash; serve
    until_ '[ "$(grep -c "there .*wait-e" calls)" = 2 ]' || fail "not resumed after a crash"
    [ "$(grep -c "there .*first" calls)" = 1 ] || fail "a finished item ran again"
    # the service's own stop goes on as well, and does not count
    for i in 3 4 5; do
      kill $pid; wait $pid || :; serve
      until_ "[ \"\$(grep -c 'there .*wait-e' calls)\" = $i ]" || fail "not resumed after stop $i"
    done
    touch go/e; wait $e || fail "a resumed run fails"
    [ "$(tail -n1 e.log)" = exit=0 ] || fail "its log"
    # what takes the machine down each time is given up
    remote-check g.log $rev wait-g & g=$!
    # (the service alone dying is no such try)
    until_ 'grep -q "there .*wait-g" calls' || fail "g did not start"
    kill -9 $pid; kill_nix; wait $pid 2>/dev/null || :; serve
    for i in 2 3 4; do until_ "[ \"\$(grep -c 'there .*wait-g' calls)\" = $i ]" || fail "try $i"; crash; serve; done
    rc=0; wait $g || rc=$?
    [ $rc = 1 ] && [ "$(tail -n1 g.log)" = exit=gave-up ] || fail "not given up"
    sleep 1.5; [ "$(grep -c "wait-g" calls)" = 4 ] || fail "ran again after giving up"
    echo "ok: restarts"

    # the time limit counts from the start: a run that waited longer than it
    # gets all of it, one that runs longer is ended
    kill $pid; wait $pid || :
    free_ 60 51
    ITEM_SECONDS=4 DISK_GIB='{"huge":40}' serve
    remote-check t.log $rev wait-t & t=$!
    until_ 'ssh x ping | grep -q waiting=1' || fail "t does not wait"
    sleep 6; free_ 60 200
    until_ 'grep -q "there .*wait-t" calls' || fail "t did not start"
    sleep 1; touch go/t; wait $t && grep -q "^on there" t.log && ! grep -q "^not on" t.log || fail "waiting counts towards the time limit"
    ! remote-check t2.log $rev wait-t2 && grep -q "^wait-t2 rc=124" t2.log || fail "no time limit"
    # a check known to be large reserves its own amount: 50 + 40 > 80
    free_ 60 80
    remote-check h.log $rev huge & h=$!
    until_ 'ssh x ping | grep -q waiting=1' || fail "the large one starts without its room"
    sleep 2; ! grep -q "there .*huge" calls || fail "the large one starts without its room"
    free_ 60 95; wait $h && grep -q "there .*huge" calls || fail "the large one"
    # the disk runs full all the same: the build started last
    # ends, and runs here
    kill $pid; wait $pid || :; serve
    free_ 60 200
    remote-check s1.log $rev wait-s1 & s1=$!
    until_ 'grep -q "there .*wait-s1" calls' || fail "s1 did not start"
    sleep 1.5; remote-check s2.log $rev wait-s2 & s2=$!
    until_ 'grep -q "there .*wait-s2" calls' || fail "s2 did not start"
    free_ 60 20
    until_ 'grep -q "^here .*wait-s2" calls' || fail "no build is stopped on a full disk"
    free_ 60 200; touch go/s1 go/s2
    wait $s1 && wait $s2 && ! grep -q "^here .*wait-s1" calls || fail "after a stop for the disk"
    # nix-daemon goes away during a build: not the commit's fault
    echo "oom_kill 5" > daemon
    remote-check nd.log $rev newdaemon || fail "a new nix-daemon counts as the commit's failure"
    # nor is one killed for memory when the daemon had not run before
    rm daemon; RETRY=1 remote-check nd2.log $rev vmkill-first || fail "a build killed for memory after a boot counts as the commit's failure"
    # a wait for disk before the first item does not shorten the second's
    kill $pid; wait $pid || :
    NO_ROOM_SECONDS=6 serve
    free_ 60 51
    remote-check nc.log $rev wait-nc nc2 & nc=$!
    until_ 'ssh x ping | grep -q waiting=1' || fail "nc does not wait"
    sleep 2; free_ 60 200
    until_ 'grep -q "there .*wait-nc" calls' || fail "nc did not start"
    sleep 5; free_ 60 51; touch go/nc; sleep 3; free_ 60 200
    wait $nc && grep -q "^there .*nc2" calls || fail "an old wait for disk counts for the next item"
    # no room for a whole line, whatever each needs: all go back after one
    # wait, not one each
    kill $pid; wait $pid || :
    NO_ROOM_SECONDS=8 DISK_GIB='{"line2": 32}' serve
    free_ 60 51
    s=$(date +%s); for i in 1 2 3; do timeout 60 remote-check l$i.log $rev line$i & l[$i]=$!; done
    wait ''${l[1]} && wait ''${l[2]} && wait ''${l[3]} && [ $(($(date +%s) - s)) -lt 16 ] || fail "each one in line waits anew for disk"
    free_ 60 200
    # no room although nothing else runs: handed back soon, not after REMOTE_WAIT
    kill $pid; wait $pid || :
    NO_ROOM_SECONDS=1 serve
    free_ 60 51
    timeout 60 remote-check nr.log $rev noroom & nr=$!
    until_ 'ssh x ping | grep -q waiting=1' || fail "noroom does not wait"
    timeout 60 remote-check nr2.log $rev noroom2 || fail "the second without room"
    wait $nr && [ "$(cat nr.log nr2.log | grep -c "^not on there: no room on its disk")" = 2 ] || fail "one that can't fit holds up the line"
    free_ 60 200
    echo "ok: time limit and disk"

    # the key: nothing but the commands
    for c in "" "bash" "ping; id" "log /etc/passwd" "status x" "start $rev 0 0 me a;id" "start $rev 0 0 me --help" "start $rev 0 0 me eval:x#y" "start HEAD 0 0 me a" "start $rev 0 0 m/e a" "git-upload-pack 'repo.git'" "git-receive-pack 'x'; id"; do
      rc=0; said=$(ssh x "$c" 2>&1) || rc=$?
      [ $rc = 2 ] && [[ $said == remote-checks:* ]] || fail "accepted: $c ($rc $said)"
    done
    echo "ok: the key"
    kill $pid; wait $pid || :
    touch $out
  ''
