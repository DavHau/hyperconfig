# Agave's force-push handling (./agave-fleet-gate.sh, ./agave-fleet-follow-main.sh)
# and its deploy's "only main" step (./agave-fleet-deploy.sh, up to the
# deploy itself), against a local bare repository standing in for GitHub:
#  - a normal advance of main lets connections through;
#  - a force-push closes the gate (no fetch, no push can bring the dropped
#    commits back), follow-main moves the working copy onto the new main
#    with Agave's own commit on top, drops the sync's merge and the
#    dropped commits, and reopens the gate;
#  - an own commit that conflicts with the new main: nothing changes, the
#    gate stays closed with a note;
#  - the deploy pushes the working copy's own commits to main first
#    (fast-forward) and refuses uncommitted changes and a diverged copy;
#  - a deploy of what a machine already runs is a clean no-op before any
#    copy, claim or write (a newer main there: before the lock; this main
#    running with the same secrets: after the build): a stale confirm card
#    changes nothing; a reboot owed, a rotated secret, a machine behind or
#    unreachable still go the full way;
#  - agave-fleet-behind lists exactly the machines a deploy of main would
#    change (behind, reboot pending, unknown);
#  - the sync probe (alert "Agave sync stale") measures how long main had
#    a commit the working copy lacks, sees a closed gate, fails without
#    GitHub, and never moves the tracking ref.
{ pkgs }:
pkgs.runCommand "agave-fleet-sync-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.git
      pkgs.coreutils
      pkgs.util-linux
      pkgs.gnugrep
      pkgs.gnused
    ];
    gate = ./agave-fleet-gate.sh;
    follow = ./agave-fleet-follow-main.sh;
    deploy = ./agave-fleet-deploy.sh;
    autoDeploy = ../infra-space/auto-deploy/auto-deploy.sh;
    common = ../infra-space/auto-deploy/common.sh;
    behind = ./agave-fleet-behind.sh;
    syncMetrics = ./agave-fleet-sync-metrics.sh;
  }
  ''
    set +e -uo pipefail
    export HOME=$TMPDIR/home GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    mkdir -p $HOME/.ssh bin && touch $HOME/.ssh/fleet-remote
    # the gate's own ssh/socat: GitHub is the local repository; socat
    # stands for the connection it would open
    printf '#!/bin/sh\necho CONNECTED\n' > bin/socat
    chmod +x bin/*
    export PATH=$PWD/bin:$PATH
    export AGAVE_FLEET_DIR=$HOME/fleet
    fail() { echo "FAIL: $*"; exit 1; }
    git init -q --bare -b main up.git
    git clone -q up.git seed 2>/dev/null
    c() { git -C "$1" commit -q --allow-empty -m "$2"; git -C "$1" rev-parse HEAD; }
    m1=$(c seed one); m2=$(c seed two); git -C seed push -q origin main
    git clone -q -o remote up.git $HOME/fleet
    f=$HOME/fleet
    gate() { sed "s|@knownHosts@|/dev/null|" $gate > g.sh; GIT_SSH_COMMAND=true bash g.sh github.com 22 2>&1; }

    # 1. main advances: through
    said=$(gate); echo "$said" | grep -q CONNECTED || fail "first connect: $said"
    m3=$(c seed three); git -C seed push -q origin main
    said=$(gate); echo "$said" | grep -q CONNECTED || fail "advance: $said"

    # Agave: the sync merged main, and the agent made its own commit
    git -C $f fetch -q remote; git -C $f merge -q --ff-only remote/main
    echo a > $f/agave.txt; git -C $f add agave.txt; own=$(c $f "agave: own change")

    # 2. Dave force-pushes main without three
    git -C seed reset -q --hard $m2; m4=$(c seed rewritten); git -C seed push -q -f origin main
    said=$(gate); echo "$said" | grep -q "force-pushed" || fail "gate stayed open after a force-push: $said"
    [ -e $HOME/.cache/agave-fleet-gate/force-pushed ] || fail "no marker"
    said=$(gate); echo "$said" | grep -q CONNECTED && fail "gate open while the marker is there"
    # Agave's sync would now merge the rewritten main: it can't (gate closed)
    bash $follow || fail "follow-main failed"
    [ ! -e $HOME/.cache/agave-fleet-gate/force-pushed ] || fail "marker left"
    git -C $f merge-base --is-ancestor $m4 HEAD || fail "not on the new main"
    git -C $f merge-base --is-ancestor $m3 HEAD && fail "the dropped commit came back"
    [ "$(git -C $f log -1 --format=%s)" = "agave: own change" ] || fail "own commit lost"
    [ "$(git -C $f rev-parse refs/agave/before-force-push)" = "$own" ] || fail "old state not kept"
    said=$(gate); echo "$said" | grep -q CONNECTED || fail "gate stayed closed: $said"

    # 3. a conflicting own change: nothing changes, the gate stays closed
    echo b > $f/x.txt; git -C $f add x.txt; c $f "agave: x" >/dev/null
    y=$(c seed "dave: y"); git -C seed push -q origin main
    said=$(gate); echo "$said" | grep -q CONNECTED || fail "advance to y: $said"
    git -C seed reset -q --hard $m4; echo d > seed/x.txt; git -C seed add x.txt; c seed "dave: x" >/dev/null
    git -C seed push -q -f origin main
    said=$(gate); echo "$said" | grep -q "force-pushed" || fail "second force-push not seen: $said"
    before=$(git -C $f rev-parse HEAD)
    bash $follow && fail "follow-main succeeded on a conflict"
    [ "$(git -C $f rev-parse HEAD)" = "$before" ] || fail "conflict changed the working copy"
    [ -e $HOME/.cache/agave-fleet-gate/force-pushed ] || fail "marker gone after a conflict"
    grep -q "conflict" $HOME/.cache/agave-fleet-gate/note || fail "no note"
    said=$(gate); echo "$said" | grep -q "agave-fleet-follow-main" || fail "gate note missing: $said"

    # 3b. Agave pushed its own commit, then Dave force-pushed main back to
    # before it, before any further connection: the gate must still close
    rm -rf $HOME/.cache/agave-fleet-gate $f
    git -C seed reset -q --hard $m4; git -C seed push -q -f origin main
    git clone -q -o remote up.git $f
    said=$(gate); echo "$said" | grep -q CONNECTED || fail "fresh: $said"
    echo p > $f/pushed.txt; git -C $f add pushed.txt; pushed=$(c $f "agave: pushed then dropped")
    git -C $f push -q remote HEAD:main
    git -C seed fetch -q origin; git -C seed reset -q --hard origin/main~1; git -C seed push -q -f origin main
    said=$(gate); echo "$said" | grep -q "force-pushed" || fail "gate open after main dropped Agave's pushed commit: $said"
    bash $follow || fail "follow-main after a dropped push"
    git -C $f merge-base --is-ancestor $pushed HEAD && fail "Agave's dropped commit stayed in its working copy"
    # 3c. the check can't run (GitHub unreachable): closed, not open
    rm -f $HOME/.cache/agave-fleet-gate/force-pushed
    mv up.git up.git.away
    said=$(gate); echo "$said" | grep -q CONNECTED && fail "gate open while GitHub's main can't be read"
    mv up.git.away up.git

    # 4. the deploy's push-first step (auto-deploy stubbed)
    rm -rf $HOME/.cache/agave-fleet-gate
    git init -q --bare -b main up2.git
    git clone -q up2.git s2 2>/dev/null; c s2 base >/dev/null; git -C s2 push -q origin main
    rm -rf $f; git clone -q -o remote up2.git $f
    printf '#!/bin/sh\necho "auto-deploy $* rev=$AUTO_DEPLOY_REV"\n' > bin/auto-deploy; chmod +x bin/auto-deploy
    mine=$(c $f "agave: deployable")
    said=$(bash $deploy sgp som vit 2>&1) && fail "som in a list: $said"
    echo "$said" | grep -q "run of its own" || fail "no som message: $said"
    said=$(bash $deploy sgp vit 2>&1) || fail "deploy: $said"
    said2=$(bash $deploy som 2>&1) || fail "deploy som: $said2"
    said="$said
$said2"
    [ "$(git -C up2.git rev-parse main)" = "$mine" ] || fail "not pushed to main"
    echo "$said" | grep -n "auto-deploy apply" | tail -3
    [ "$(echo "$said" | grep "auto-deploy apply" | tail -1 | cut -d' ' -f3)" = som ] || fail "som not last: $said"
    echo "$said" | grep -q "rev=$mine" || fail "wrong rev"
    # upstream's recipes reboot on this phrase: it never gets through
    printf '#!/bin/sh\necho "switch: blocked by switch inhibitors"; exit 1\n' > bin/auto-deploy
    said=$(bash $deploy sgp 2>&1)
    echo "$said" | grep -q "blocked by switch inhibitors" && fail "the inhibitor phrase reached Agave's recipes: $said"
    printf '#!/bin/sh\necho "auto-deploy $* rev=$AUTO_DEPLOY_REV"\n' > bin/auto-deploy
    # a laptop whose live switch is refused gets main as its next start,
    # never a reboot; a server the reboot, never `boot`
    printf '%s\n' '#!/bin/sh' 'echo "auto-deploy $*"' 'case $3 in switch) exit 3 ;; boot) exit $(cat $TMPDIR/boot-rc) ;; esac' > bin/auto-deploy
    for rc in 0 10; do
      echo $rc > $TMPDIR/boot-rc
      said=$(bash $deploy amy 2>&1) || fail "a laptop's next start ($rc): $said"
      echo "$said" | grep -qx "auto-deploy apply amy boot" && echo "$said" | grep -q "amy RESTART-PENDING" || fail "a laptop's refused switch ($rc): $said"
      echo "$said" | grep -qE "apply amy reboot|amy done|amy already runs" && fail "a laptop rebooted or called done: $said"
    done
    echo 5 > $TMPDIR/boot-rc
    said=$(bash $deploy joy 2>&1); rc=$?
    [ $rc = 5 ] && echo "$said" | grep -q "joy held" && ! echo "$said" | grep -q RESTART-PENDING || fail "main is not a laptop's next start: rc=$rc $said"
    said=$(bash $deploy sgp 2>&1) || fail "a server's reboot: $said"
    echo "$said" | grep -qx "auto-deploy apply sgp reboot" && ! echo "$said" | grep -q "sgp boot" || fail "a server's refused switch: $said"
    printf '#!/bin/sh\necho "auto-deploy $* rev=$AUTO_DEPLOY_REV"\n' > bin/auto-deploy
    touch $f/dirty-not-tracked; echo z >> $f/README 2>/dev/null; git -C $f add README 2>/dev/null
    said=$(bash $deploy sgp 2>&1) && fail "deployed with uncommitted changes"
    git -C $f reset -q --hard
    c s2 "someone else" >/dev/null; git -C s2 pull -q --rebase origin main 2>/dev/null; git -C s2 push -q origin main
    c $f "agave: diverged" >/dev/null
    said=$(bash $deploy sgp 2>&1) && fail "deployed a diverged copy: $said"
    echo "$said" | grep -q diverged || fail "no diverged message: $said"

    # 5. a deploy of what a machine already runs is a clean no-op before
    # any copy, claim or write (a stale confirm card, a deploy of commits
    # Hermes' nightly run shipped): a newer main there = SKIPPED-NEWER
    # before the lock; this main running with the same secrets =
    # UP-TO-DATE after the build. The real auto-deploy.sh; nix, clan and
    # ssh stubbed (each machine's answers in $TMPDIR/m-<machine>/).
    rm -rf $f; git clone -q -o remote up2.git $f
    old=$(git -C $f rev-parse remote/main~1) cur=$(git -C $f rev-parse remote/main)
    newer=$(c s2 "newer, not deployed yet"); git -C s2 push -q origin main
    git -C $f fetch -q remote
    sed -e "s|@repo@|$f|; s|@remote@|remote|; s|@hostSuffix@||; s|@holder@|agave|" \
      -e "s|@lock@|$TMPDIR/deploy.lock|; s|@nix@|$PWD/bin/nix|; s|@machines@|amy bam edi nas sgp vit|; s|@steps@|$TMPDIR/steps|" \
      -e "s|@clan@|$PWD/bin/clan|; s|@common@|$common|; s|@restartNeeded@|/dev/null|; s|@canAutoUnlock@|/dev/null|; s|@verifyClosure@|/dev/null|" \
      $autoDeploy > ad.sh
    top=$gate # any store path that exists
    # nix: the build answers $top, the secret location /etc/secret-vars
    printf '%s\n' '#!/bin/sh' 'case "$*" in' \
      "  *\" build \"*) echo $top ;;" \
      "  *amy.config.system.build.toplevel*) exit 1 ;;" \
      "  *toplevel.outPath*) echo $top ;;" \
      '  *secretLocation*) echo /etc/secret-vars ;;' \
      '  *) exit 1 ;;' 'esac' > bin/nix
    # clan vars upload M --directory D: this run's secrets for M
    printf '%s\n' '#!/bin/sh' 'mkdir -p "$5"; echo "secret of $3 v''${VARS_GEN:-1}" > "$5/key"' > bin/clan
    # ssh MACHINE: guard status, facts, the vars' hash, from $TMPDIR/m-<machine>
    printf '%s\n' '#!/bin/sh' \
      'while [ $# -gt 0 ]; do case $1 in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done' \
      'm=$1 d=$TMPDIR/m-$1; shift; [ -d "$d" ] || { cat >/dev/null; exit 255; }' \
      'in="$(cat) $*"' \
      'case $in in' \
      '  *boot_id*) cat "$d/facts" ;;' \
      '  *sha256sum*) cd "$d/vars" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum | sha256sum | cut -d" " -f1 ;;' \
      '  *same-boot-parts*) cat "$d/cb" ;;' \
      '  *--why*) [ -e "$d/boot-same" ] && exit 1; echo kernel ;;' \
      '  *runs-its-main*) cat "$d/runs" ;;' \
      '  *status*) cat "$d/status" ;;' \
      '  *) echo "UNEXPECTED WRITE on $m" >> "$TMPDIR/writes"; exit 1 ;;' \
      'esac' > bin/ssh
    printf '#!/bin/sh\n' > bin/nix-store
    chmod +x bin/nix bin/nix-store bin/clan bin/ssh
    mach() { # machine high-water current booted
      mkdir -p $TMPDIR/m-$1/vars
      echo "high-water=$2" > $TMPDIR/m-$1/status
      printf 'current=%s\nbooted=%s\nprofile=%s\nkernel=x\nboot_id=1\nstate=running\nfailed=\n' "$3" "$4" "''${5:-$3}" > $TMPDIR/m-$1/facts
      echo "secret of $1 v1" > $TMPDIR/m-$1/vars/key
      echo "$3 $4" > $TMPDIR/m-$1/cb
      # whether it runs what was claimed for its high-water mark
      if [ "$3" = $top ]; then echo runs; else echo other; fi > $TMPDIR/m-$1/runs
    }
    mach sgp "$newer" $top $top          # runs main, booted it
    mach bam "$newer" $top /nix/store/old # runs main, booted an older one
    mach vit "$cur" /nix/store/old /nix/store/old  # one commit behind
    mach edi "$newer" $top /nix/store/old; touch $TMPDIR/m-edi/boot-same  # booted older, same boot parts
    echo same-boot-parts >> $TMPDIR/m-edi/cb
    mach nas "$newer" $top $top /nix/store/next  # runs main, next boot is another system
    ad() { rm -f $TMPDIR/writes; bash ad.sh apply "$@" 2>&1; }
    said=$(ad sgp switch); rc=$?
    [ $rc = 10 ] && echo "$said" | grep -q "UP-TO-DATE sgp" || fail "runs main: rc=$rc $said"
    [ ! -e $TMPDIR/writes ] || fail "the no-op wrote: $(cat $TMPDIR/writes)"
    said=$(AUTO_DEPLOY_REV=$old ad sgp switch); rc=$?
    [ $rc = 10 ] && echo "$said" | grep -q "SKIPPED-NEWER sgp" || fail "older rev than the machine's: rc=$rc $said"
    echo "$said" | grep -q "^rev " && fail "SKIPPED-NEWER after the worktree, not before the lock: $said"
    # a newer main that was only claimed there is no success: later (75)
    echo other > $TMPDIR/m-sgp/runs
    said=$(AUTO_DEPLOY_REV=$old ad sgp switch); rc=$?
    [ $rc = 75 ] && [ ! -e $TMPDIR/writes ] || fail "a newer main that is only claimed: rc=$rc $said"
    echo runs > $TMPDIR/m-sgp/runs
    said=$(ad edi switch); [ $? = 10 ] || fail "switch of a machine running main, same boot parts: $said"
    # not a no-op: a reboot owed (switch or reboot), a rotated secret, a
    # machine behind, one unreachable, a forced repair (each goes on to
    # the copy, which the stubs refuse)
    said=$(ad bam switch); [ $? != 10 ] || fail "switch with a reboot owed skipped: $said"
    said=$(ad nas switch); [ $? != 10 ] || fail "another system as the next boot, skipped: $said"
    said=$(ad bam reboot); [ $? != 10 ] || fail "reboot owed but skipped: $said"
    said=$(AUTO_DEPLOY_FORCE=1 ad sgp switch); [ $? != 10 ] || fail "forced repair skipped: $said"
    said=$(AUTO_DEPLOY_FORCE=1 AUTO_DEPLOY_REV=$old ad sgp switch); echo "$said" | grep -q SKIPPED-NEWER && fail "forced: $said"
    said=$(VARS_GEN=2 ad sgp switch); [ $? != 10 ] || fail "rotated secret skipped: $said"
    said=$(ad vit switch); [ $? != 10 ] || fail "a machine behind main skipped: $said"
    said=$(ad amy switch); [ $? != 10 ] || fail "an unreachable machine skipped: $said"
    # through Agave's deploy: a clear message, exit 0
    printf '#!/bin/sh\nexec bash %s "$@"\n' "$PWD/ad.sh" > bin/auto-deploy; chmod +x bin/auto-deploy
    said=$(bash $deploy sgp 2>&1) || fail "agave deploy of an up-to-date machine failed: $said"
    echo "$said" | grep -q "sgp already runs this main or a newer one" || fail "no clear message: $said"

    # 6. agave-fleet-behind: main's system vs what each machine runs
    mach joy "$newer" $top /nix/store/old   # a laptop that runs main, booted older
    sed "s|@machines@|amy bam edi joy sgp vit|" $behind > behind.sh
    said=$(AGAVE_FLEET_NIX=$PWD/bin/nix bash behind.sh 2>&1); rc=$?
    [ $rc = 1 ] || fail "behind: rc=$rc $said"
    echo "$said" | grep -qx "sgp up-to-date" || fail "behind: sgp: $said"
    echo "$said" | grep -q "^bam reboot-pending" || fail "behind: bam: $said"
    echo "$said" | grep -q "^vit behind" || fail "behind: vit: $said"
    echo "$said" | grep -q "^amy unknown" || fail "behind: amy: $said"
    echo "$said" | grep -q "^edi up-to-date" || fail "behind: edi (same boot parts): $said"
    echo "$said" | grep -q "^joy reboot-pending (a laptop" || fail "behind: joy: $said"
    echo "$said" | grep -qx "behind: amy bam vit" || fail "behind list: $said"
    said=$(AGAVE_FLEET_NIX=$PWD/bin/nix bash behind.sh -oProxyCommand=x 2>&1); echo "$said" | grep -q "not a fleet machine" || fail "behind took an option as a machine: $said"
    said=$(AGAVE_FLEET_NIX=$PWD/bin/nix bash behind.sh sgp 2>&1) || fail "behind sgp alone: $said"
    git -C $f worktree list | grep -q agave-fleet-behind && fail "behind left its worktree"

    # 7. the sync probe: lag 0 when the working copy has main; a commit it
    # lacks counts from when the probe first saw it; the gate's marker
    sed "s|@knownHosts@|/dev/null|" $syncMetrics > sm.sh
    sm() { AGAVE_FLEET_HOME=$HOME AGAVE_FLEET_MAIN_URL=$PWD/up2.git AGAVE_FLEET_SSH=true bash sm.sh; }
    git -C $f merge -q --ff-only remote/main
    said=$(sm) || fail "probe: $said"
    echo "$said" | grep -qx "agave_fleet_sync_lag_seconds 0" || fail "probe lag: $said"
    echo "$said" | grep -qx "agave_fleet_gate_closed 0" || fail "probe gate: $said"
    [ "$(git -C $f rev-parse refs/remotes/remote/main)" = "$newer" ] || fail "probe moved the tracking ref"
    c s2 "a commit Agave's sync never brought" >/dev/null; git -C s2 push -q origin main
    said=$(sm); echo "$said" | grep -qx "agave_fleet_sync_missing_commits 1" || fail "probe missing: $said"
    om=$HOME/.cache/agave-fleet-sync-metrics/oldest-missing
    read -r h at < $om; echo "$h $((at - 7200))" > $om   # first seen 2 h ago
    said=$(sm); lag=$(echo "$said" | sed -n 's/^agave_fleet_sync_lag_seconds //p')
    [ "$lag" -ge 7200 ] || fail "probe lag after 2 h: $said"
    [ "$(git -C $f rev-parse refs/remotes/remote/main)" = "$newer" ] || fail "probe moved the tracking ref"
    mkdir -p $HOME/.cache/agave-fleet-gate; touch -d '2 hours ago' $HOME/.cache/agave-fleet-gate/force-pushed
    said=$(sm); echo "$said" | grep -qx "agave_fleet_gate_closed 1" || fail "probe gate closed: $said"
    secs=$(echo "$said" | sed -n 's/^agave_fleet_gate_closed_seconds //p'); [ "$secs" -ge 7000 ] || fail "gate seconds: $said"
    mv up2.git up2.away; sm >/dev/null 2>&1 && fail "probe succeeded without GitHub"; mv up2.away up2.git
    echo ALL-OK
    touch $out
  ''
