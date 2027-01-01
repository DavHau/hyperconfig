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
    export REMOTE_CHECKS_USAGE=/build/usage.json REMOTE_CHECKS_BUILDS=$state/builds; mkdir state/builds
    export SETTLE_SECONDS=0 ABANDONED_SECONDS=8 NO_ROOM_SECONDS=1000 REMOTE_POLL=0.2 REMOTE_CHECK_REPO=/build/src CALLS=/build/calls REMOTE_ANSWER=2
    mkdir -p bin proc/pressure proc/sys/kernel/random go; touch calls
    echo b0 > proc/sys/kernel/random/boot_id
    free_() { echo "MemAvailable: $(($1 * 1048576)) kB" > proc/meminfo; echo "$2" > disk.new; mv disk.new disk; }
    io() { echo "full avg10=0.00 avg60=$1.00 avg300=0.00 total=0" > proc/pressure/io; }
    # what a protected service feels, in % of the last minute
    export REMOTE_CHECKS_CGROUPS=/build/cg PROTECT="voice.service container@v.service gone.service"
    feels() { mkdir -p cg/$1; printf 'some avg10=0.00 avg60=%s avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' $2 > cg/.new; mv cg/.new cg/$1/io.pressure; }
    feels system.slice/voice.service 0; feels machine.slice/container@v.service 0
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
      *grow-*) echo "building '/nix/store/x.drv'..."; while [ ! -e /build/go/''${a##*grow-} ]; do sleep 0.1; done ;;
      *bad*) echo broken >&2; exit 3 ;;
    esac
    echo -n "out of ''${a#*#}"
    E
    cat > bin/ssh <<'E'
    #!${pkgs.runtimeShell}
    [ ! -e /build/down ] || { echo "no route to host" >&2; exit 255; }
    # the network is gone and nobody says so: no answer, no error
    [ ! -e /build/silent ] || exec sleep 1000
    while [ "$1" = -o ]; do shift 2; done
    shift
    export SSH_ORIGINAL_COMMAND="$*"
    # the command arrives, its answer does not (/build/lost-<command>)
    if [ -e "/build/lost-''${1%% *}" ]; then mv "/build/lost-''${1%% *}" "/build/was-lost-''${1%% *}"; remote-checks ssh > /dev/null; exit 255; fi
    if [ -e "/build/break-''${1%% *}" ]; then rm "/build/break-''${1%% *}"; remote-checks ssh > /dev/null; echo Traceback >&2; exit 1; fi
    # a server from before the tokens
    if [ -e /build/old-server ] && [[ $* =~ ^start\ [0-9a-f]+\ .\ [rs] ]]; then echo "remote-checks: bad start" >&2; exit 2; fi
    if [ -e /build/no-push ] && [[ $* == git-receive-pack* ]]; then exit 1; fi
    # no answer, and it is carried out later; the next one breaks off before that
    if [ -e /build/late-start ] && [[ $* == start\ * ]]; then mv /build/late-start /build/next-start; (sleep 3; exec remote-checks ssh) > /dev/null 2>&1 < /dev/null & exit 255; fi
    if [ -e /build/next-start ] && [[ $* == start\ * ]]; then rm /build/next-start; echo Traceback >&2; exit 1; fi
    if [ -e /build/lock-push ] && [[ $* == git-receive-pack* ]]; then rm /build/lock-push; echo "error: cannot lock ref: reference already exists" >&2; exit 1; fi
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
    # some sections of a check are not the check, there or here
    for l in 0 1; do
      rc=0; LOCAL=$l remote-check part.log $rev good.only.one good || rc=$?
      [ $rc = 3 ] && grep -q "^good.only.one rc=partial" part.log && grep -q "^good rc=0" part.log && [ "$(tail -n1 part.log)" = exit=partial ] || fail "a partial run"
      rc=0; LOCAL=$l remote-check part.log $rev bad1.only.one || rc=$?
      [ $rc = 1 ] && grep -q "^bad1.only.one rc=3" part.log && [ "$(tail -n1 part.log)" = exit=1 ] || fail "a failed partial run"
    done
    : > calls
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
    [ ! -e lose-start ] && [ "$(grep -c "^there .*bad-rt" calls)" = 2 ] && ! grep -q "^here .*bad-rt" calls || fail "a retry returned the old result"
    # a retry whose answer was lost is not run once more, also when it has ended meanwhile
    touch lost-start
    ! RETRY=1 remote-check rt2.log $rev bad-rt || fail "bad-rt a third time"
    [ -e was-lost-start ] && [ "$(grep -c "bad-rt" calls)" = 3 ] && ! grep -q "^here .*bad-rt" calls || fail "a retry without an answer ran twice"

    rm -rf ~/.cache/remote-check
    # the connection drops silently while it runs, and the job ends meanwhile: the
    # log says so, and the result comes from there once it is back; nothing runs twice
    remote-check si.log $rev wait-si & si=$!
    until_ 'grep -q "there .*wait-si" calls && grep -q "^on there" si.log' || fail "si did not start"
    touch silent; until_ 'grep -q "no answer from there since" si.log' || fail "a dead connection is not told"
    touch go/si; until_ 'grep -q "^exit=0" state/jobs/*/log && jq -e "select(.items == [\"wait-si\"] and .state == \"done\")" state/jobs/*/job.json' > /dev/null || fail "si did not end"
    rm silent; wait $si || fail "a result that was ready before the reconnect"
    grep -q "answers again" si.log && grep -q "^wait-si rc=0" si.log && [ "$(grep -c wait-si calls)" = 1 ] || fail "si: ran twice, or its result is lost, or the gap is not told"
    # it still runs when the caller's patience ends: undecided, never started here;
    # so for a new call while there is no answer, and one after it gets the result
    REMOTE_GONE=3 timeout 150 remote-check sj.log $rev wait-sj & sj=$!
    until_ 'grep -q "there .*wait-sj" calls && grep -q "^on there" sj.log' || fail "sj did not start"
    touch silent; ! wait $sj && [ "$(tail -n1 sj.log)" = exit=no-answer ] || fail "sj: not undecided"
    ! REMOTE_GONE=3 timeout 150 remote-check sj2.log $rev wait-sj && [ "$(tail -n1 sj2.log)" = exit=no-answer ] || fail "sj2: not undecided"
    rm silent; remote-check sj3.log $rev wait-sj & sj=$!
    until_ 'grep -q "^on there" sj3.log' || fail "sj3 did not find it"
    touch go/sj; wait $sj && [ "$(grep -c wait-sj calls)" = 1 ] || fail "sj ran twice"
    # LOCAL=1 is the way out, and one never started there still runs here
    touch silent; LOCAL=1 remote-check sl.log $rev local1 && remote-check sn.log $rev never || fail "here during an outage"
    grep -q "^here .*never" calls || fail "one never started there"; rm silent
    # it was taken back, and the answer to that is lost
    free_ 60 51; touch lost-cancel
    REMOTE_WAIT=1 remote-check lc.log $rev lc1 || fail "lc1"
    [ -e was-lost-cancel ] && [ "$(grep -c lc1 calls)" = 1 ] || fail "lc1 ran twice"
    free_ 60 200
    # a command that breaks off there says nothing about the job
    touch break-start break-status break-log; remote-check br.log $rev br1 || fail "br1"
    [ ! -e break-start ] && [ ! -e break-status ] && [ ! -e break-log ] && [ "$(grep -c br1 calls)" = 1 ] || fail "br1 ran twice"
    # so for taking it back: it stays in line there, and runs there alone
    free_ 60 51; touch break-cancel; sed -i 's/^\(    if .*break-.*\)remote-checks ssh > .dev.null; /\1/' bin/ssh
    REMOTE_WAIT=1 remote-check bc.log $rev bc1 & bc=$!
    until_ '[ ! -e break-cancel ]' || fail "bc1 is not taken back"
    free_ 60 200; wait $bc && [ "$(grep -c bc1 calls)" = 1 ] || fail "bc1 ran twice"
    # taking it back never gets an answer though the rest does: it ends
    free_ 60 51; mkdir hold; echo 'if [ -e /build/hold/cancel ] && [[ $SSH_ORIGINAL_COMMAND == cancel* ]]; then exec sleep 1000; fi' > hold/x
    sed -i '/^exec remote-checks ssh/e cat /build/hold/x' bin/ssh; touch hold/cancel
    ! REMOTE_WAIT=1 REMOTE_GONE=4 timeout 100 remote-check hc.log $rev hc1 && [ "$(tail -n1 hc.log)" = exit=no-answer ] || fail "never ends while only 'cancel' hangs"
    rm hold/cancel; free_ 60 200; until_ 'grep -q "there .*hc1" calls' || fail "hc1"

    # RETRY, then no answer, and the job ends: the same call again is no second retry
    remote-check ra.log $rev wait-ra & ra=$!; touch go/ra; wait $ra; rm go/ra
    RETRY=1 REMOTE_GONE=3 remote-check ra.log $rev wait-ra & ra=$!
    until_ '[ "$(grep -c "there .*wait-ra" calls)" = 2 ] && grep -q "^on there" ra.log' || fail "ra did not start"
    touch silent; ! wait $ra; [ "$(tail -n1 ra.log)" = exit=no-answer ] || fail "ra: not undecided"
    touch go/ra; until_ 'jq -e "select(.items == [\"wait-ra\"] and .state == \"done\")" state/jobs/*/job.json > /dev/null' || fail "ra did not end"
    rm silent; RETRY=1 remote-check ra2.log $rev wait-ra && [ "$(grep -c wait-ra calls)" = 2 ] || fail "a RETRY that is picked up ran again"
    RETRY=1 remote-check ra2.log $rev wait-ra && [ "$(grep -c wait-ra calls)" = 3 ] || fail "a new RETRY did not run"
    # two callers' retries of one run, and one's start sent again after its end
    t1=r111111111111 t2=r222222222222; j=$(ssh x start $rev 0 $t1 a eval:two)
    until_ 'ssh x status $j aaaaaaaaaaaa | grep -q exit=0' || fail "two"
    free_ 60 51; ssh x start $rev 0 r333333333333 a eval:two > /dev/null; free_ 5 200
    ssh x start $rev 0 $t2 b eval:two > /dev/null; free_ 60 200
    until_ 'ssh x status $j aaaaaaaaaaaa | grep -q exit=0' || fail "two again"
    n=$(grep -c "\.two\." calls); ssh x start $rev 0 r333333333333 a eval:two > /dev/null; ssh x start $rev 0 $t2 b eval:two > /dev/null
    ssh x status $j aaaaaaaaaaaa | grep -q exit=0 && [ "$(grep -c "\.two\." calls)" = $n ] || fail "a start sent again is a new retry"
    # a job that came to nothing after the earlier call: started there anew
    free_ 60 51; remote-check ab.log $rev ab1 & ab=$!
    until_ 'grep -q "^on there" ab.log' || fail "ab1"; kill $ab; wait $ab || :
    [ -n "$(ls ~/.cache/remote-check)" ] || fail "an ended call leaves no note"
    until_ 'jq -e "select(.items == [\"ab1\"] and .exit == \"cancelled\")" state/jobs/*/job.json > /dev/null' || fail "ab1 is not dropped"
    free_ 60 200; remote-check ab2.log $rev ab1 && grep -q "there .*ab1" calls && ! grep -q "^here .*ab1" calls || fail "ab1 is not started anew"
    # it can't be pushed, but another caller's is there
    remote-check np.log $rev wait-np & np=$!
    until_ 'grep -q "there .*wait-np" calls' || fail "np did not start"
    touch no-push; rm -rf ~/.cache/remote-check; git -C state/repo.git update-ref -d refs/agent/$rev
    remote-check np2.log $rev wait-np & np2=$!
    until_ 'grep -q "^on there" np2.log' || fail "np2 does not follow what is there"
    rm no-push; touch go/np; wait $np && wait $np2 && [ "$(grep -c wait-np calls)" = 1 ] || fail "np ran twice"
    # a server from before the tokens
    touch old-server; remote-check os.log $rev os1 && RETRY=1 remote-check os.log $rev os1 || fail "an old server"
    [ "$(grep -c "there .*os1" calls)" = 2 ] && ! grep -q "^here .*os1" calls || fail "an old server's retry"; rm old-server
    # its log was emptied by another's RETRY, which fails: not the old end with the new log
    echo 0 > flips; remote-check fl.log $rev wait-fl & fl=$!; until_ 'grep -q "^on there" fl.log' || fail "fl"
    printf '#!${pkgs.runtimeShell}\n%s\n' 'if [[ $* == *" log "* ]] && [ -e /build/flips ]; then rm /build/flips; exit 0; fi; exec /build/bin/ssh.real "$@"' > bin/ssh.new
    chmod +x bin/ssh.new; mv bin/ssh bin/ssh.real; mv bin/ssh.new bin/ssh; touch go/fl
    wait $fl && [ ! -e flips ] && grep -q "^wait-fl rc=0" fl.log || fail "an empty log counts as the result"
    mv bin/ssh.real bin/ssh
    # picked up by a second call, then replaced by a newer version: it stays so
    vers() { git -C src cat-file commit $rev | sed "s/^\(committer .*>\) .*/\1 $1 +0000\nchange-id pick/" | git -C src hash-object -t commit -w --stdin; }
    old=$(vers 1000) new=$(vers 2000)
    NIX_SLOT_OWNER=me remote-check pu.log $old wait-pu & pu=$!
    until_ 'grep -q "there .*wait-pu" calls && grep -q "^on there" pu.log' || fail "pu did not start"
    kill $pu; wait $pu || :
    NIX_SLOT_OWNER=me remote-check pu2.log $old wait-pu & pu=$!
    until_ 'grep -q "running wait-pu" pu2.log' || fail "pu2 does not follow it"
    NIX_SLOT_OWNER=me remote-check pn.log $new pn1 || fail "pn"
    ! wait $pu && [ "$(tail -n1 pu2.log)" = exit=replaced ] && [ "$(grep -c wait-pu calls)" = 1 ] || fail "a replaced run was started again"
    # a plain call does not use up the RETRY that another call will pick up
    remote-check pl.log $rev pl1 || fail "pl1"
    RETRY=1 REMOTE_GONE=3 remote-check pl.log $rev wait-pl & pl=$!
    until_ 'grep -q "there .*wait-pl" calls && grep -q "^on there" pl.log' || fail "pl did not start"
    touch silent; ! wait $pl || fail "pl: not undecided"; rm silent; touch go/pl
    remote-check pl2.log $rev wait-pl && RETRY=1 remote-check pl3.log $rev wait-pl && [ "$(grep -c wait-pl calls)" = 1 ] || fail "a plain call used up a RETRY"
    # a start sent again after another's RETRY made a new run; and without the commit
    j=$(ssh x start $rev 0 raaaaaaaaaaaa a eval:srv); until_ 'ssh x status $j aaaaaaaaaaaa | grep -q exit=0' || fail "srv"
    ssh x start $rev 0 rbbbbbbbbbbbb b eval:srv > /dev/null; until_ '[ "$(grep -c "\.srv\." calls)" = 2 ] && ssh x status $j aaaaaaaaaaaa | grep -q exit=0' || fail "srv again"
    mv state/repo.git/refs state/repo.git/refs.off
    ssh x start $rev 0 raaaaaaaaaaaa a eval:srv | grep -qx $j || fail "a known start needs the commit"
    mv state/repo.git/refs.off state/repo.git/refs
    ssh x status $j aaaaaaaaaaaa | grep -q exit=0 && [ "$(grep -c "\.srv\." calls)" = 2 ] || fail "an earlier run's start is a new retry"
    # a start without an answer is carried out later: "no such job" proves nothing
    touch late-start; remote-check la.log $rev tardy || fail "tardy"
    [ ! -e next-start ] || fail "tardy: nothing was lost"; sleep 4; [ "$(grep -c tardy calls)" = 1 ] || fail "tardy ran twice"
    # room appears while it can't be taken back: its result counts
    free_ 60 51; touch hold/cancel; REMOTE_WAIT=1 remote-check hr.log $rev hr1 & hr=$!
    until_ 'grep -q "does not take it back" hr.log' || fail "hr1"
    free_ 60 200; wait $hr && [ "$(grep -c hr1 calls)" = 1 ] && grep -q "^hr1 rc=0" hr.log || fail "hr1 ran, and nobody looked"
    rm hold/cancel
    # two push the same commit at once: the slower one asks again
    touch lock-push; remote-check lp.log $rev lp1 && [ ! -e lock-push ] && ! grep -q "^here .*lp1" calls || fail "a push at the same moment as another's leads to here"
    # an ended call that waits for memory, called again as a repair: it starts
    free_ 5 200; remote-check rp.log $rev rp1 & rp=$!
    until_ 'grep -q "^on there" rp.log' || fail "rp"; kill $rp; wait $rp || :
    REPAIR=1 timeout 60 remote-check rp2.log $rev rp1 && grep -q "^there .*rp1" calls && ! grep -q "^here .*rp1" calls || fail "a call taken up as a repair does not start"
    free_ 60 200
    # the answer with the log is lost
    touch lost-log; remote-check ll.log $rev nolog || fail "nolog"
    [ -e was-lost-log ] && grep -q "^nolog rc=0" ll.log && [ "$(grep -c nolog calls)" = 1 ] || fail "nolog ran twice"
    [ -z "$(ls ~/.cache/remote-check)" ] || fail "ended jobs are still noted: $(ls ~/.cache/remote-check)"
    # a busy disk that no protected service feels stops nothing
    io 90; feels system.slice/voice.service 9.00; feels system.slice/other.service 99.00
    REMOTE_WAIT=20 remote-check i.log $rev eval:busy1 busy2 && grep -q "^there .*busy1" calls && grep -q "^there .*busy2" calls || fail "a busy disk that nobody feels stops the line"
    # one that it does feel holds back builds, not evaluations
    io 0; feels machine.slice/container@v.service 40.00
    REMOTE_WAIT=20 remote-check i2.log $rev eval:slow1 && grep -q "^there .*slow1" calls || fail "a slow disk stops an evaluation"
    REMOTE_WAIT=5 remote-check i3.log $rev slow2; grep -q "^not on there: .*too slow for container@v.service: it waited 40 %" i3.log && ! grep -q "^there .*slow2" calls || fail "a build starts while a protected service waits for the disk"
    # the order stays: an evaluation behind that build waits with it
    remote-check i4.log $rev slow3 & i4=$!
    until_ 'ssh x ping | grep -q "protected=2 felt=40 running=0 waiting=1"' || fail "slow3 does not wait"
    remote-check i5.log $rev eval:slow4 & i5=$!
    until_ 'ssh x ping | grep -q "waiting=2"' || fail "an evaluation passes the build before it"
    sleep 2.5; ! grep -q "slow[34]" calls || fail "the order"
    REPAIR="the line itself" remote-check i6.log $rev slow5 && grep -q "^there .*slow5" calls || fail "a repair waits for a slow disk"
    feels machine.slice/container@v.service 0; wait $i4 $i5 && [ "$(jq -rs 'map(select(.items[0] | test("slow[34]$"))) | sort_by(.started) | map(.items[0][-1:]) | add' state/jobs/*/job.json)" = 34 ] || fail "goes on when it is over"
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

    # the service is gone for good while a job runs and one waits: both end, are
    # run here, say why, and do not run there once it is back
    # (it is looked at twice, longer apart than the service's rounds of 1 s)
    export GRACE_SECONDS=2 REMOTE_ANSWER=20
    echo "100000.00 1.00" > proc/uptime; old() { touch -d "20 minutes ago" state/alive; }
    remote-check dr.log $rev wait-dr & dr=$!
    until_ 'grep -q "^there .*wait-dr" calls && grep -q "^on there" dr.log' || fail "dr did not start"
    # (a long job: the service goes on saying that it lives, and is believed)
    old; until_ '[ -n "$(find state/alive -mmin -5)" ]' || fail "no sign of life while a job runs"
    remote-checks alive || fail "a living service counts as gone"
    free_ 60 51; remote-check dw.log $rev dw1 & dw=$!
    until_ 'ssh x ping | grep -q "running=1 waiting=1"' || fail "dw1 does not wait"
    # its rounds fail (a full disk, a broken job), and what runs is not cut off
    w=state/jobs/$(sed -n 's/^on there, job //p' dw.log); chmod a-w $w; free_ 60 52; sleep 3; old
    until_ '[ -n "$(find state/alive -mmin -5)" ]' || fail "a run whose service can't write counts as gone"
    chmod u+w $w; free_ 60 51
    kill -9 $pid; kill_nix; wait $pid 2>/dev/null || :
    # a short stop, and a machine that has just booted, end nothing
    j=$(sed -n 's/^on there, job //p' dr.log)
    ssh x status $j aaaaaaaaaaaa | grep -q "^running" && remote-checks alive || fail "a short stop ends a job"
    old; echo "60.00 1.00" > proc/uptime
    ssh x status $j aaaaaaaaaaaa | grep -q "^running" && remote-checks alive || fail "a boot ends a job"
    echo "100000.00 1.00" > proc/uptime; touch go/dr
    ! remote-checks alive 2> alive.txt && grep -q "has not worked for" alive.txt || fail "nobody is told that the service is gone"
    until_ 'grep -q "^exit=" dr.log && grep -q "^exit=" dw.log' || fail "the client waits for a service that is gone"
    wait $dr && wait $dw || fail "not run here instead"
    [ "$(cat dr.log dw.log | grep -c "^not on there: .*service there has")" = 2 ] || fail "the client does not say why"
    timeout 60 remote-check dn.log $rev dn1 && grep -q "^not on there: .*service there has not worked" dn.log || fail "a job is given to a service that is gone"
    # it hangs with its lock: no definite word about the job, but an end
    ssh x start $rev 0 sdddddddddddd a dh1 > /dev/null 2>&1 || :
    free_ 60 200; serve; until_ 'remote-checks alive 2>/dev/null' || fail "it is back, and counts as gone"
    sleep 3; [ "$(grep -cE "^there .*(wait-dr|dw1|dn1|dh1)" calls)" = 1 ] || fail "an ended job ran there after all"
    remote-check dl.log $rev wait-dl & dl=$!
    until_ 'grep -q "^there .*wait-dl" calls && grep -q "^on there" dl.log' || fail "dl did not start"
    kill -9 $pid; kill_nix; wait $pid 2>/dev/null || :; old
    flock state/lock sleep 1000 & hang=$!
    j=$(sed -n 's/^on there, job //p' dl.log); rc=0; said=$(ssh x status $j aaaaaaaaaaaa 2>&1) || rc=$?
    [ $rc = 1 ] && [[ $said == *hangs* ]] || fail "a service that hangs ($rc $said)"
    pkill -P $hang; wait $hang || :; touch go/dl; until_ 'grep -q "^exit=" dl.log' || fail "dl does not end"; wait $dl || fail "dl"
    # a job's directory is deleted while it runs: the client is told, its nix ends,
    # and the service goes on
    serve; until_ 'remote-checks alive 2>/dev/null' || fail "not back"
    remote-check dd.log $rev wait-dd & dd=$!
    until_ 'grep -q "^there .*wait-dd" calls && grep -q "^on there" dd.log' || fail "dd did not start"
    n=$(tail -n1 nix-pids); rm -rf "state/jobs/$(sed -n 's/^on there, job //p' dd.log)"
    until_ 'grep -q "^not on there: .*no such job" dd.log' || fail "a deleted job goes on for the client"
    until_ "! kill -0 $n 2>/dev/null" || fail "a deleted job goes on there"
    kill -0 $pid || fail "a deleted job ends the service"
    touch go/dd; wait $dd || fail "dd here"
    echo "ok: no service"

    # disk of running builds: 50 stay free, 6 are the evaluations', a build is 15
    pid_of() { until_ "[ -n \"\$(pgrep -fx '.*bin/nix build .*[.]$1')\" ]" || fail "$1 does not run"; pgrep -fx ".*bin/nix build .*[.]$1"; }
    has() { echo "{\"free\": ''${3:-999}, \"used\": {\"$1\": $2}}" > usage.new; mv usage.new usage.json; }
    free_ 60 80; remote-check g1.log $rev grow-g1 & g1=$!
    until_ 'grep -q "^there .*grow-g1" calls' || fail "g1"
    # an evaluation whose turn it is does not wait for what g1 has reserved
    free_ 60 60; timeout 60 remote-check ge.log $rev eval:quick || fail "an evaluation"
    grep -q "^there .*[.]quick[.]" calls || fail "an evaluation waits for the disk of running builds"
    # but does not start into what stays free
    free_ 60 51; REMOTE_WAIT=2 remote-check gf.log $rev eval:full; ! grep -q "^there .*[.]full[.]" calls || fail "an evaluation starts into what stays free"
    # the next builds have no room, and the order stays
    free_ 60 80; remote-check g2.log $rev grow-g2 & g2=$!
    until_ 'ssh x ping | grep -q "running=1 waiting=1"' || fail "g2 starts without its room"
    remote-check g3.log $rev grow-g3 & g3=$!
    until_ 'ssh x ping | grep -q "running=1 waiting=2"' || fail "a build passes the one before it"
    # what g1 has written is not reserved once more: 10 of its 15 are on disk
    free_ 60 77; sleep 2; ! grep -q "there .*grow-g2" calls || fail "g2 starts without its room"
    # (nor what was freed since the last look)
    has "$(pid_of grow-g1)" 10 70; sleep 2; ! grep -q "there .*grow-g2" calls || fail "g2 starts into what was freed after the look"
    has "$(pid_of grow-g1)" 10
    until_ 'grep -q "^there .*grow-g2" calls' || fail "what is written stays reserved"
    # measured long ago: all counts again
    touch -d "20 minutes ago" usage.json; sleep 2; ! grep -q "there .*grow-g3" calls || fail "g3 starts without its room"
    free_ 60 200; touch go/g1 go/g2 go/g3; wait $g1 && wait $g2 && wait $g3 || fail "the growing ones"
    # after three measured runs a small one reserves what it took, a large one too
    for n in 1 2 3; do for s in small:0.4 large:30; do
      rm -f go/''${s%:*}; RETRY=1 remote-check gr.log $rev "grow-''${s%:*}" & gr=$!; has "$(pid_of "grow-''${s%:*}")" "''${s#*:}"; sleep 2.5; touch "go/''${s%:*}"; wait $gr || fail "$s"
    done; done
    rm -f go/small go/large usage.json; free_ 60 58
    REMOTE_WAIT=60 RETRY=1 remote-check gs.log $rev grow-small & gs=$!
    until_ '[ "$(grep -c "^there .*grow-small" calls)" = 4 ]' || fail "a small build reserves as much as any"
    touch go/small; wait $gs; free_ 60 80
    RETRY=1 remote-check gl.log $rev grow-large & gl=$!
    until_ 'ssh x ping | grep -q "running=0 waiting=1"' || fail "a large build reserves no more than any"
    free_ 60 95; until_ '[ "$(grep -c "^there .*grow-large" calls)" = 4 ]' || fail "the large one"
    touch go/large; wait $gl; free_ 60 200
    # one that builds nothing teaches nothing
    remote-check gn.log $rev wait-gn & gn=$!; has "$(pid_of wait-gn)" 5; sleep 2.5; touch go/gn; wait $gn || fail "gn"
    jq -e '[."grow-small"[][1], ."grow-large"[][1], ."grow-g1"[][1]] == [3, 3, 1] and ."wait-gn" == null' state/peaks.json > /dev/null || fail "peaks: $(cat state/peaks.json)"
    # the measuring itself
    mkdir -p proc/4711 state/builds/nix-4711-1/x state/builds/nix-9-1; printf 'nix-daemon\0004242\000' > proc/4711/cmdline
    head -c 20M /dev/urandom > state/builds/nix-4711-1/x/disk; ln state/builds/nix-4711-1/x/disk state/builds/nix-4711-1/x/again; head -c 1M /dev/urandom > state/builds/nix-9-1/disk
    timeout 3 remote-checks usage || :; jq -e '.free == 200 and (.used | keys == ["4242"] and .["4242"] > 0.019 and .["4242"] < 0.021)' usage.json > /dev/null || fail "usage: $(cat usage.json)"
    rm -r usage.json state/builds/*
    # stopped for want of disk: it reserves more the next time, for a day
    remote-check go.log $rev grow-over & go=$!; has "$(pid_of grow-over)" 45; sleep 2.5; free_ 60 20
    until_ 'grep -q "^here .*grow-over" calls' || fail "over is not stopped"; free_ 60 90; touch go/over; wait $go || fail "over"
    rm -f usage.json; REMOTE_WAIT=2 remote-check go2.log $rev grow-over || fail "over again"
    grep -q "^not on there: .*48 needed" go2.log || fail "one that outgrew its reservation gets the same again"
    # a damaged file is no reason to stand still
    echo '{"good": 5, "grow-small": {"x": [3]}}' > state/peaks.json; RETRY=1 remote-check gd.log $rev good && grep -q "^on there" gd.log || fail "a damaged peaks.json"
    echo '{"good": {"99999": [Infinity, 3]}}' > state/peaks.json; RETRY=1 remote-check gd2.log $rev good && grep -q "^on there" gd2.log && kill -0 $pid || fail "an endless number ends the service"
    rm state/peaks.json
    # an urgent one says why, and passes a full line
    free_ 5 200; REPAIR="CVE-2026-1" timeout 60 remote-check gu.log $rev eval:urgent && grep -q "^there .*[.]urgent[.]" calls && grep -q "CVE-2026-1" gu.log || fail "an urgent one waits, or does not say why"
    free_ 60 200
    echo "ok: disk as measured"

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
    # so do some of its sections
    free_ 60 80; remote-check hs.log $rev huge.only.one & h=$!
    until_ 'ssh x ping | grep -q waiting=1' || fail "a section of the large one starts without its room"
    free_ 60 95; rc=0; wait $h || rc=$?; [ $rc = 3 ] && grep -q "^on there" hs.log || fail "a section of the large one"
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
