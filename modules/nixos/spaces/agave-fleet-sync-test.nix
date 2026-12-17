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
#    (fast-forward) and refuses uncommitted changes and a diverged copy.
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
    touch $f/dirty-not-tracked; echo z >> $f/README 2>/dev/null; git -C $f add README 2>/dev/null
    said=$(bash $deploy sgp 2>&1) && fail "deployed with uncommitted changes"
    git -C $f reset -q --hard
    c s2 "someone else" >/dev/null; git -C s2 pull -q --rebase origin main 2>/dev/null; git -C s2 push -q origin main
    c $f "agave: diverged" >/dev/null
    said=$(bash $deploy sgp 2>&1) && fail "deployed a diverged copy: $said"
    echo "$said" | grep -q diverged || fail "no diverged message: $said"
    echo ALL-OK
    touch $out
  ''
