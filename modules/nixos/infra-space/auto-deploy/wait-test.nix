# A deploy's waits and its sources (./common.sh, ./auto-deploy.sh), no VM:
# 1. `auto-deploy apply` with ssh, clan and nix stubbed: it builds, copies
#    and checks while another deploy holds the lock, and the lock stays
#    free for others until it is ready; under the lock it looks again: the
#    machine got this very main meanwhile = exit 10, no claim, no write, and
#    the lock is free at once; a newer main = exit 10; the wait for the lock
#    is in the status file with the holder's command line; one place in the
#    deploys' line, given back after the build. `apply <laptop> boot`: what
#    a live switch refuses becomes the next boot, nothing else changes.
# 2. with a real nix store and real collections (nix's own and, given it,
#    fast-nix-gc as the hosts run it): the fetched source and the built
#    system survive a collection between two nix calls while the deploy
#    lives, not after its end, a SIGKILL included; a source that is gone all
#    the same is fetched again and the call repeated, once.
{
  pkgs,
  fastNixGc ? null,
}:
pkgs.runCommand "auto-deploy-wait-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.git
      pkgs.nix
      pkgs.util-linux
      pkgs.procps
      pkgs.python3Minimal
    ]
    ++ pkgs.lib.optional (fastNixGc != null) fastNixGc;
    script = ./auto-deploy.sh;
    common = ./common.sh;
  }
  ''
    set +e -uo pipefail
    export HOME=$TMPDIR/home GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    work=$PWD; export work
    mkdir -p $HOME bin
    fail() { echo "FAIL: $*"; exit 1; }
    until_() { timeout "$1" bash -c "until $2; do sleep 0.05; done"; }

    # --- 1. the order
    git init -q --bare -b main up.git
    git clone -q up.git repo 2>/dev/null
    c() { git -C repo commit -q --allow-empty -m "$1"; git -C repo push -q origin HEAD:main; git -C repo rev-parse HEAD; }
    old=$(c old); cur=$(c cur)
    top=$script   # any path that exists
    other=$common
    printf '%s\n' '#!${pkgs.runtimeShell}' 'case "$*" in' \
      '  *" build "*) echo build >> $work/calls; while [ -e $work/hold-build ]; do sleep 0.05; done; echo '"$top"' ;;' \
      '  *" copy "*) echo copy >> $work/calls ;;' \
      '  *prefetch*) echo "{\"storePath\":\"'"$top"'\"}" ;;' \
      '  *secretLocation*) echo /etc/secret-vars ;;' \
      '  *toplevel.outPath*) echo '"$top"' ;;' \
      '  *unattendedReboot*) if [ -e $work/fail-eval-once ]; then rm $work/fail-eval-once; exit 1; fi; echo 1 ;;' \
      '  *tangPeers* | *tangClient*) ;;' \
      '  *) exit 1 ;;' 'esac' > bin/nix
    printf '%s\n' '#!${pkgs.runtimeShell}' '[ ! -e $work/clan-fails ] || { echo "the store is out of sync"; exit 1; }' 'mkdir -p "$5"; echo secret > "$5/key"' > bin/clan
    printf '%s\n' '#!${pkgs.runtimeShell}' \
      'while [ $# -gt 0 ]; do case $1 in -o) shift 2 ;; -*) shift ;; *) break ;; esac; done; shift' \
      'case "$*" in *DEPLOY_KEEPS*) cat >/dev/null; exit 0 ;; esac' \
      'script=$(cat); in="$script $*"' 'case $in in' \
      '  *goes-down*) [ ! -e $work/som-silent ] || exit 255; [ ! -e $work/going-down ] || exit 3 ;;' \
      '  *--unit=auto-deploy-reboot*) echo reboot >> $work/calls; touch $work/going-down ;;' \
      '  *still-activating*) [ ! -e $work/activation-silent ] || exit 255; [ ! -e $work/activating ] || { echo auto-deploy-switch.service; exit 3; }; [ ! -e $work/unconfirmed ] || exit 4 ;;' \
      '  *runs-its-main*) cat $work/runs 2>/dev/null || echo runs ;;' \
      '  *waits-for-boot*) cat $work/waits 2>/dev/null ;;' \
      '  *next-boot*) [ ! -e $work/boot-mute-early ] || exit 255; [ ! -e $work/boot-mute ] || ! grep -qx boot-entry $work/calls || exit 255; bash -c "''${script//"/sys/firmware/efi/efivars"/$work/efi}" "''${@:3}" ;;' \
      '  *--unit=auto-deploy-boot*) echo boot-entry >> $work/calls; bash -c "$script" "''${@:3}"; [ ! -e $work/boot-fails ] || exit 1; [ -e $work/boot-lost-early ] || loader "$4" +2; [ ! -e $work/boot-lost ] || exit 255; [ ! -e $work/boot-fails-late ] || exit 1 ;;' \
      '  *"nix-env -p"*) echo "profile ''${!#}" >> $work/calls; sed -i "s|^profile=.*|profile=''${!#}|" $work/facts ;;' \
      '  *" release "*) echo release >> $work/released ;;' \
      '  *boot_id*) if [ -s $work/miss-facts ]; then sed -i 1d $work/miss-facts; exit 255; fi; cat $work/facts ;;' \
      '  *sha256sum*) bash -c "''${script//"/run/clan-vars-restart-units"/$work/units}" - $work/vars ;;' \
      '  *--why*) [ ! -e $work/why-silent ] || exit 255; [ ! -e $work/why-fails ] || { rm $work/why-fails; exit 255; }; exit 1 ;;' \
      '  *dry-activate*) echo checked >> $work/calls; cat $work/units-change 2>/dev/null; [ ! -e $work/activating ] || { echo "Could not acquire lock"; echo "dry-activate failed (rc=11)"; exit 0; }; T=$work/new-system bash -c "$(sed -n "/^P=/,\$p" <<<"$script")" ;;' \
      '  *systemctl\ reboot* | *switch-to-configuration*\ switch*) echo touched >> $work/calls ;;' \
      '  *newest-there*) echo "high-water=$(cat $work/hw)" ;;' \
      '  *claim*) echo claim >> $work/calls; [ ! -e $work/claim-newer ] || exit 3; [ ! -e $work/claim-mute ] || exit 255; [ ! -e $work/claim-ok ] || exit 0; echo refused; exit 4 ;;' \
      '  *status*) echo "high-water=$(cat $work/hw)" ;;' \
      '  *) exit 0 ;;' 'esac' > bin/ssh
    # the plan of the new system, for the script's own end to read
    mkdir -p new-system/bin
    printf '%s\n' '#!${pkgs.runtimeShell}' 'cat $work/plan; rc=$(cat $work/plan-rc); [ ! -e $work/plan-once ] || { rm $work/plan-once; echo 0 > $work/plan-rc; }; exit $rc' > new-system/bin/switch-to-configuration
    # plan VERB UNIT: the last one of a long list
    plan() { echo "would $1 the following units: $(seq -s ", " -f "acme-order-renew-%g.service" 40), $2" > plan; }
    : > plan; echo 0 > plan-rc
    chmod +x new-system/bin/*
    # no namespaces in this sandbox: the look must ask for its own /run/nixos
    printf '%s\n' '#!${pkgs.runtimeShell}' '[ "$1" = -m ] || exit 9; shift; touch $work/own-lock; exec "$@"' > bin/unshare
    printf '%s\n' '#!${pkgs.runtimeShell}' '[ "$1" = --bind ] && [ "$3" = /run/nixos ]' > bin/mount
    # nix-slot: its arguments, then the command
    printf '%s\n' '#!${pkgs.runtimeShell}' 'echo "place $*" >> $work/calls' \
      '[ "$1" != --done ] || exit 0' 'while [ "$1" != -- ]; do shift; done; shift; exec "$@"' > bin/nix-slot
    printf '%s\n' '#!${pkgs.runtimeShell}' > bin/nix-store
    # the boot entry's unit: what it is asked to run, and in what environment
    printf '%s\n' '#!${pkgs.runtimeShell}' 'echo "$*" > $work/entry-unit' > bin/systemd-run
    chmod +x bin/*
    export PATH=$PWD/bin:$PATH
    mkdir vars units; echo secret > vars/key
    touch lock empty
    sed -e "s|@repo@|$PWD/repo|; s|@remote@|origin|; s|@hostSuffix@||; s|@holder@|hermes|; s|@lock@|$PWD/lock|" \
      -e "s|@nix@|$PWD/bin/nix|; s|@machines@|sgp som amy|; s|@steps@|$PWD/steps|; s|@clan@|$PWD/bin/clan|; s|@common@|$common|" \
      -e "s|@restartNeeded@|$PWD/empty|; s|@canAutoUnlock@|$PWD/empty|; s|@verifyClosure@|$PWD/empty|" $script > ad.sh
    facts() { printf 'current=%s\nbooted=%s\nprofile=%s\nkernel=x\nboot_id=1\nstate=running\nfailed=\n' "$1" "$1" "$1" > facts; }
    begin() { : > calls; : > status; : > out; facts $other; echo "$old" > hw; }
    apply() { AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_TELL=1 bash ad.sh apply sgp switch >> out 2>&1; }

    # a long build leaves the lock to others
    begin; touch hold-build
    apply & a=$!
    until_ 20 "grep -q build $work/calls" || { cat out; fail "no build"; }
    flock -n lock true || fail "the lock is held during the build"
    rm hold-build
    wait $a; rc=$?
    [ -e own-lock ] || fail "a look takes the machine's own switch lock"
    [ $rc = 2 ] && grep -q refused out || { cat out; fail "the plain way ended with $rc"; }
    [ "$(grep -vc '^place' calls)" = 4 ] && [ "$(tail -n 1 calls)" = claim ] || { cat calls; fail "not build, copy, check, claim"; }
    [ "$(grep -c '^place --deploy' calls)" = 1 ] || { cat calls; fail "not one place for the apply"; }
    # and it goes back between the build and the copy
    [ "$(grep -A1 -x build calls | tail -n 1)" = "place --done" ] && [ "$(grep -A1 -x 'place --done' calls | tail -n 1)" = copy ] || { cat calls; fail "the place is kept after the build"; }
    echo "ok: the lock is free during a build; one place, until it is built"

    # another deploy holds the lock: build, copy and check go on, the wait
    # and its holder are told; that deploy ships this very main meanwhile
    begin
    flock lock bash -c 'sleep 60 # other-deploy-of-sgp' & h=$!
    until_ 5 "! flock -n lock true"
    apply & a=$!
    until_ 20 "grep -q checked $work/calls" || { cat out; fail "nothing is prepared while the lock is held"; }
    until_ 10 "grep -q '^still waiting for the deploy lock .*held by pid [0-9]*: .*other-deploy-of-sgp' $work/status" || { cat status out; fail "the holder is not in the status file"; }
    facts $top; echo "$cur" > hw
    pkill -P $h; wait $h
    wait $a; rc=$?
    [ $rc = 10 ] && grep -q "UP-TO-DATE sgp" out || { cat out; fail "shipped by another meanwhile: rc=$rc"; }
    ! grep -q claim calls || fail "claimed a machine that needs nothing"
    flock -n lock true || fail "the lock is not given back"
    echo "ok: prepared behind the lock, told who has it, up-to-date under it"

    # the lock stays held: exit 75, who has it, nothing touched
    begin
    flock lock sleep 60 & h=$!
    until_ 5 "! flock -n lock true"
    DEPLOY_LOCK_WAIT=2 apply; rc=$?
    pkill -P $h; wait $h
    [ $rc = 75 ] && grep -q "BUSY sgp: .*held after 2 s by pid" out && ! grep -q claim calls || { cat out; fail "a lock that stays held: rc=$rc"; }
    # with a caller's lock no place is waited for (an older
    # deploy-parallel.sh holds the lock already)
    begin
    AUTO_DEPLOY_LOCK_FD=6 apply 6>>lock
    grep -q claim calls && ! grep -q place calls || { cat calls out; fail "waits for a place under its caller's lock"; }
    # \`lock CMD\`: the command keeps the lock when its caller is gone
    bash ad.sh lock sleep 30 & h=$!
    until_ 5 "! flock -n lock true"
    until_ 5 "[ \"\$(cat /proc/$h/comm)\" != bash ]" || fail "lock CMD does not become CMD"
    kill $h; wait $h 2>/dev/null
    flock -n lock true || fail "lock CMD leaves the lock"
    echo "ok: a held lock is BUSY, no place under a caller's lock"

    # a live switch that would stop ssh or the mesh, behind many other units,
    # is refused (3: needs a reboot) before anything is written
    for unit in sshd.service zerotierone.service; do
      plan stop $unit
      begin; apply; rc=$?
      [ $rc = 3 ] && ! grep -q claim calls || { cat out; fail "a live switch that stops $unit: rc=$rc"; }
    done
    # so is one that changes a mount
    : > plan; echo "CHANGE mount-unit pool.mount" > units-change
    begin; apply; rc=$?; rm units-change
    [ $rc = 3 ] && ! grep -q claim calls || { cat out; fail "a live switch that changes a mount: rc=$rc"; }
    # so is one that needs another init interface
    echo 100 > plan-rc
    begin; apply; rc=$?
    [ $rc = 3 ] && ! grep -q claim calls || { cat out; fail "a live switch to another init interface: rc=$rc"; }
    # a plan that fails there, twice, is a failure (2): neither a reason to
    # reboot nor to try for hours
    echo 1 > plan-rc
    begin; apply; rc=$?
    [ $rc = 2 ] && grep -q "fails there" out && ! grep -q BUSY out && ! grep -q claim calls || { cat out; fail "a live switch without a plan: rc=$rc"; }
    # and one that fails once is made again
    touch plan-once
    begin; apply; grep -q claim calls || { cat out; fail "a plan that fails once ends the deploy"; }
    echo 0 > plan-rc
    # the same for the look at the boot parts
    touch why-fails
    begin; apply; grep -q claim calls || { cat out; fail "a failed look at the boot parts asks for a reboot"; }
    # no answer at all: later, no reboot and no switch
    touch why-silent
    begin; DEPLOY_LOOK_WAIT=2 apply; rc=$?
    [ $rc = 75 ] && ! grep -q claim calls && ! grep -q "needs a reboot" out || { cat out; fail "no answer about the boot parts: rc=$rc"; }
    # nor does the plan ask for one
    printf 'current=%s\nbooted=%s\nprofile=%s\n' $top $other $top > facts
    DEPLOY_LOOK_WAIT=2 bash ad.sh plan sgp > planned 2>&1; rm why-silent
    grep -q "^reboot-unknown" planned && ! grep -qE "REBOOT-NEEDED|reboot-pending" planned || { cat planned; fail "the plan asks for a reboot without an answer"; }
    # no answer to whether another switch goes on is not "none does"
    touch activation-silent
    begin; DEPLOY_LOOK_WAIT=2 apply; rc=$?; rm activation-silent
    [ $rc = 75 ] && ! grep -q claim calls || { cat out; fail "goes on without an answer about other switches: rc=$rc"; }
    # one missed look is not an offline machine, none at all is
    begin; seq 2 > miss-facts; apply
    grep -q claim calls || { cat out; fail "two missed looks end the deploy"; }
    begin; seq 99 > miss-facts; DEPLOY_LOOK_WAIT=2 apply; rc=$?; rm miss-facts
    [ $rc = 2 ] && grep -q "sgp offline" out && ! grep -q claim calls || { cat out; fail "no answer at all: rc=$rc"; }
    # a restart of ssh keeps the connections
    plan restart sshd.service
    begin; apply; grep -q claim calls || { cat out; fail "a restart of sshd refuses the switch"; }
    : > plan
    echo "ok: no live switch that stops ssh or the mesh, or without a plan"

    # the same rule as deploy-parallel.sh asks for it (switch_look), the
    # whole question run against two systems on disk
    mkdir -p was/etc/systemd/system new-system/etc/systemd/system run-nixos
    cat > rule.sh <<'EOF'
    nixc=(nix)
    r() {
      shift
      [ ! -e $work/mute ] || return 255
      bash -c "$(sed "s|/run/current-system|$work/was|; s|/run/booted-system|$work/was|; s|mkdir -p /run/nixos|mkdir -p $work/run-nixos|; s|cp -a /run/nixos/|cp -a $work/run-nixos/|; s|/run/deploy-look|$work/deploy-look|")" - "$@"
    }
    . $common
    switch_look sgp $work/new-system; rc=$?
    echo "$changes"; echo "rc=$rc $said"
    EOF
    look() { bash rule.sh > looked 2>&1; tail -n 1 looked; }
    was=was/etc/systemd/system new=new-system/etc/systemd/system
    says() { [[ $(look) == $1 ]] || { cat looked; fail "$2"; }; }
    for d in $was $new; do echo same > $d/pool.mount; mkdir $d/zfs-import.target.d; echo a > $d/zfs-import.target.d/x.conf; done
    echo 1 > was/switch-inhibitors; echo 1 > new-system/switch-inhibitors
    plan restart sshd.service
    says "rc=0 " "a switch that changes no mount is refused"
    echo other > $new/pool.mount; says "rc=1 *mount-unit pool.mount*" "a changed mount"
    rm $new/pool.mount; says "rc=1 *mount-unit pool.mount*" "a mount that goes away"
    echo same > $new/pool.mount; echo n > $new/data.mount; says "rc=1 *mount-unit data.mount*" "a new mount"
    rm $new/data.mount; echo b > $new/zfs-import.target.d/x.conf; says "rc=1 *mount-unit zfs-import.target.d*" "a changed zfs import"
    echo a > $new/zfs-import.target.d/x.conf
    # fileSystems: lines of /etc/fstab, no unit files
    fstab() { printf '%s\n' "# made by $1" "pool/root / zfs $2 0 0" "/dev/$1 none swap defaults" "''${@:3}" > $1/etc/fstab; }
    fstab was defaults; fstab new-system defaults; says "rc=0 " "an fstab with the same mounts is refused"
    fstab new-system defaults,noatime; says "rc=1 *mount-unit fstab:/" "changed options in fstab"
    fstab new-system defaults "pool/data /data zfs defaults 0 0"; says "rc=1 *mount-unit fstab:/data" "a new mount in fstab"
    fstab was defaults "pool/data /data zfs defaults 0 0"; fstab new-system defaults; says "rc=1 *mount-unit fstab:/data" "a mount that leaves fstab"
    fstab was defaults
    echo 2 > new-system/switch-inhibitors; says "rc=1 *switch-inhibitors*" "a changed inhibitor"
    echo 1 > new-system/switch-inhibitors; plan stop zerotierone.service; says "rc=1 *zerotierone*" "a stop of the mesh"
    : > plan; echo 1 > plan-rc; says "rc=3 " "a look that fails there"
    echo 0 > plan-rc; touch mute; says "rc=2 " "no answer is not a yes"
    rm -r mute new-system/etc new-system/switch-inhibitors was
    echo "ok: both tools refuse the same live switches"

    # this container goes down already: nothing is begun, and it says so
    printf '%s\n' '#!${pkgs.runtimeShell}' '[ -e $work/stopping ] && echo stopping || echo running' > bin/systemctl; chmod +x bin/systemctl
    touch stopping; begin; apply; rc=$?; rm stopping
    [ $rc = 75 ] && grep -q "^INTERRUPTED" status && ! grep -qx build calls || { cat out; fail "a deploy begins while its container stops: rc=$rc"; }

    # what takes this container down waits for the other deploy runs,
    # without the deploy lock
    apply_reboot() { AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_TELL=1 bash ad.sh apply som reboot "$@" >> out 2>&1; }
    touch claim-ok fail-eval-once
    for flag in --detach ""; do
      rm -f going-down
      # another run, for as long as we say
      flock -s lock.runs sleep 600 & h=$!
      until_ 5 "! flock -n lock.runs true"
      begin
      apply_reboot $flag & a=$!
      until_ 20 "grep -q '^still waiting for other deploy runs to end before som goes down' $work/status" || { cat status out; fail "a reboot does not wait for other deploys ($flag)"; }
      flock -n lock true || fail "that wait holds the deploy lock"
      ! grep -q claim calls || fail "that wait comes after the claim"
      pkill -P $h; wait $h
      until_ 20 "grep -qx reboot $work/calls" || { cat out calls; fail "no reboot when the others have ended ($flag)"; }
      # (without --detach it would wait for som to come back)
      [ -n "$flag" ] || kill $a 2>/dev/null
      wait $a
    done
    # scheduled, and that run has ended: a new deploy and a second reboot
    # wait until som is back or the reboot is off
    until_ 5 "flock -n lock.runs true" || fail "an ended run still counts"
    begin
    apply & a=$!
    AUTO_DEPLOY_STATUS=$PWD/status bash ad.sh apply som reboot --detach >> out2 2>&1 & b=$!
    until_ 20 "[ \"\$(grep -c 'som reboots or switches right now' $work/status)\" = 2 ]" || { cat status out; fail "a deploy starts while som goes down"; }
    sleep 1; ! grep -qxE 'build|reboot' calls || { cat calls out out2; fail "a deploy goes on while som goes down"; }
    # nor when som, seen going down, stops answering
    touch som-silent; sleep 3
    ! grep -qx build calls || { cat calls out; fail "a deploy goes on when som stops answering"; }
    rm som-silent going-down claim-ok
    wait $a; wait $b
    grep -qx build calls || { cat out; fail "a deploy does not go on when the reboot is off"; }
    flock -s lock.runs sleep 600 & h=$!
    until_ 5 "! flock -n lock.runs true"
    begin; DEPLOY_LOCK_WAIT=2 apply_reboot --detach; rc=$?
    [ $rc = 75 ] && grep -q "BUSY som: other deploys still run" out || { cat out; fail "a reboot over a running deploy: rc=$rc"; }
    # a switch that restarts the container: the same; any other: goes on
    plan restart container@infra-space.service
    begin; AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_LOCK_WAIT=2 bash ad.sh apply som switch --detach >> out 2>&1; rc=$?
    [ $rc = 75 ] || { cat out; fail "a switch that restarts the container over a running deploy: rc=$rc"; }
    : > plan
    begin; AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_LOCK_WAIT=2 bash ad.sh apply som switch --detach >> out 2>&1
    grep -q claim calls || { cat out; fail "a plain switch of som waits for other deploys"; }
    # a rotated secret may restart it too, and the plan does not show that
    echo older > vars/key
    begin; AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_LOCK_WAIT=2 bash ad.sh apply som switch --detach >> out 2>&1; rc=$?
    [ $rc = 75 ] && ! grep -q claim calls || { cat out; fail "a switch with a new secret over a running deploy: rc=$rc"; }
    echo secret > vars/key
    # so may one that came with a run that ended before its switch
    echo older > units/.activated
    begin; AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_LOCK_WAIT=2 bash ad.sh apply som switch --detach >> out 2>&1; rc=$?
    [ $rc = 75 ] && ! grep -q claim calls || { cat out; fail "a secret that is not activated yet: rc=$rc"; }
    # none on som at all (an upload cut off midway): this run brings them
    rm units/.activated; mv vars novars
    begin; AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_LOCK_WAIT=2 bash ad.sh apply som switch --detach >> out 2>&1; rc=$?
    [ $rc = 75 ] || { cat out; fail "som without its secrets can't be switched: rc=$rc"; }
    mv novars vars
    # not to know is no reason to wait: the run ends and says why
    touch clan-fails
    begin; AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_LOCK_WAIT=2 bash ad.sh apply som switch --detach >> out 2>&1; rc=$?
    [ $rc = 2 ] && grep -q "out of sync" out && ! grep -q claim calls || { cat out; fail "secrets that can't be compared: rc=$rc"; }
    rm clan-fails
    # known only once it has the deploy lock: no wait there, no claim
    for late in plan secret; do
      exec 6>>lock; flock 6
      begin
      AUTO_DEPLOY_STATUS=$PWD/status DEPLOY_TELL=1 bash ad.sh apply som switch --detach >> out 2>&1 6>&- & a=$!
      until_ 20 "grep -q 'waiting for the deploy lock' $work/status" || { cat status out; fail "no wait for the lock"; }
      case $late in
        plan) plan restart container@infra-space.service; facts $top-other ;;
        secret) echo older > vars/key ;;
      esac
      exec 6>&-
      wait $a; rc=$?
      [ $rc = 75 ] && ! grep -q claim calls || { cat out; fail "a late $late that restarts the container: rc=$rc"; }
      : > plan; echo secret > vars/key
    done
    pkill -P $h; wait $h
    # som away from the start is no reason to wait
    touch som-silent; begin; apply; rm som-silent
    grep -qx build calls || { cat out; fail "a deploy waits for a som that is away"; }
    # a run counts from its start to its end
    begin; touch hold-build
    apply & a=$!
    until_ 20 "grep -q build $work/calls" || fail "no build"
    ! flock -n lock.runs true || fail "a deploy does not count as one"
    rm hold-build; wait $a
    until_ 5 "flock -n lock.runs true" || fail "an ended deploy still counts"
    echo "ok: what takes som down waits for the other deploys"

    # 2026-12-29: another deploy's detached switch still runs, its lock is
    # free: this one waits for its end and then finds nothing to do
    begin; touch activating
    apply & a=$!
    until_ 20 "grep -q '^waiting .*another deploy of sgp is not over yet (auto-deploy-switch.service)' $work/status" || { cat status out; fail "goes on beside a switch that still runs"; }
    ! flock -n lock true || fail "waits for that switch without the lock"
    facts $top; echo "$cur" > hw; rm activating
    wait $a; rc=$?
    [ $rc = 10 ] && grep -q "UP-TO-DATE sgp" out && ! grep -q claim calls || { cat out; fail "deployed by a switch that still ran: rc=$rc"; }
    # one that shipped something older: this deploy goes on after it
    begin; touch activating
    apply & a=$!
    until_ 20 "grep -q '^waiting .*another deploy of sgp' $work/status" || fail "no wait"
    ! grep -q claim calls || fail "claims a machine that is being switched"
    rm activating; wait $a
    grep -q claim calls || { cat out; fail "does not go on after the other switch"; }
    # one that does not end: later, nothing touched
    begin; touch activating
    DEPLOY_ACTIVATION_WAIT=2 apply; rc=$?; rm activating
    [ $rc = 75 ] && grep -q "BUSY sgp: another deploy of it is still not over" out && ! grep -q claim calls || { cat out; fail "a switch that does not end: rc=$rc"; }
    # its confirm: waited for, not for ever
    begin; touch unconfirmed
    DEPLOY_CONFIRM_WAIT=2 apply; rm unconfirmed
    grep -q "^waiting .*not over yet" status && grep -q claim calls || { cat status out; fail "an unconfirmed switch"; }
    # a newer main that is claimed there but not running is no success
    begin; c newest > hw; echo other > runs
    AUTO_DEPLOY_REV=$cur apply; rc=$?
    [ $rc = 75 ] && grep -q "BUSY sgp: the newer main" out && ! grep -q claim calls || { cat out; fail "a claimed main counts as running: rc=$rc"; }
    # nor one without a record of what runs there (they end with a reboot)
    begin; git -C repo rev-parse HEAD > hw; : > runs
    AUTO_DEPLOY_REV=$cur apply; rc=$?
    [ $rc = 75 ] || { cat out; fail "a claimed main without a record counts as running: rc=$rc"; }
    begin; git -C repo rev-parse HEAD > hw; printf 'other\nruns\n' > runs
    AUTO_DEPLOY_REV=$cur apply; rc=$?; rm runs
    [ $rc = 10 ] && grep -q "SKIPPED-NEWER sgp" out || { cat out; fail "a newer main that runs: rc=$rc"; }
    # the same when only its guard says so (the look before had no answer)
    touch claim-newer
    begin; echo other > runs; apply; rc=$?
    [ $rc = 75 ] && grep -q "BUSY sgp: a newer main was claimed" out || { cat out; fail "a refused claim counts as running: rc=$rc"; }
    begin; rm runs; apply; rc=$?
    [ $rc = 10 ] || { cat out; fail "a refused claim, the newer main runs: rc=$rc"; }
    rm claim-newer; touch claim-mute
    begin; apply; rc=$?; rm claim-mute
    [ $rc = 75 ] && grep -q "no answer to the claim" out || { cat out; fail "a claim without an answer: rc=$rc"; }
    # what the machine itself is asked: the lock is seen, not taken
    ( . $common 2>/dev/null; echo "$activating_q" ) | sed "s|/run/nixos/switch-to-configuration.lock|$work/stc.lock|" > q.sh
    mv bin/systemctl systemctl.off; printf '%s\n' '#!${pkgs.runtimeShell}' 'echo inactive; exit 3' > bin/systemctl; chmod +x bin/systemctl
    : > stc.lock; bash q.sh; [ $? = 0 ] || fail "a free lock counts as a switch"
    # (held by a process that lives: in a sandbox /proc/locks has no others)
    said=$(flock stc.lock bash q.sh); [ $? = 3 ] && [ "$said" = switch-to-configuration ] || { cat /proc/locks; fail "a running switch is not seen"; }
    sed -i 's/echo inactive/case "$*" in is-system-running) echo stopping ;; *) echo inactive ;; esac/' bin/systemctl
    bash q.sh; [ $? = 3 ] || fail "a machine that goes down is not seen"
    sed -i 's/echo stopping/exit 1/' bin/systemctl
    bash q.sh; [ $? = 255 ] || fail "a systemd that does not answer is an idle one"
    sed -i 's/) exit 1/) echo running/' bin/systemctl
    bash q.sh || fail "an ended switch still counts"
    printf '%s\n' '#!${pkgs.runtimeShell}' 'printf "{\n \"pending\": {\n  \"new\": 1 }, \"rolledBack\": null }\n"' > bin/selfheal; chmod +x bin/selfheal
    bash q.sh >/dev/null; [ $? = 4 ] || fail "an armed guard is not seen"
    printf '%s\n' '#!${pkgs.runtimeShell}' 'printf "{\n \"pending\": null,\n \"rolledBack\": null }\n"' > bin/selfheal
    bash q.sh || fail "a confirmed system counts as unconfirmed"
    rm bin/selfheal; mv systemctl.off bin/systemctl
    echo "ok: a switch that outlives its deploy is waited for"

    # a newer main came meanwhile
    begin
    flock lock sleep 60 & h=$!
    until_ 5 "! flock -n lock true"
    apply & a=$!
    until_ 20 "grep -q checked $work/calls" || fail "not prepared"
    c newer > hw; facts /nix/store/newer
    pkill -P $h; wait $h
    wait $a; rc=$?
    [ $rc = 10 ] && grep -q "SKIPPED-NEWER sgp" out && ! grep -q claim calls || { cat out; fail "a stale build went on: rc=$rc"; }
    echo "ok: a build that main left behind is not deployed"

    # a laptop takes what a live switch refuses as its next boot (`boot`)
    printf '%s\n' '#!${pkgs.runtimeShell}' 'echo $work/esp' > bin/bootctl
    # loader TOPLEVEL COUNTER: systemd-boot prefers TOPLEVEL's entry
    printf '%s\n' '#!${pkgs.runtimeShell}' 'e=$work/esp/loader; mkdir -p $e/entries; id=nixos-$(basename "$1"); rm -f $e/entries/$id*' \
      'printf "title x\noptions init=%s/init quiet\n" "$1" > "$e/entries/$id$2.conf"' \
      'printf "timeout 5\npreferred %s.conf\ndefault nixos-*\n" "$id" > $e/loader.conf' > bin/loader
    chmod +x bin/bootctl bin/loader
    # efi NAME STRING...: an EFI variable of systemd-boot as efivarfs has it
    mkdir efi
    efi() { python3 -c 'import sys; sys.stdout.buffer.write(b"\7\0\0\0" + "".join(s + "\0" for s in sys.argv[1:]).encode("utf-16-le"))' "''${@:2}" > efi/$1-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f; }
    unset_efi() { rm -f efi/LoaderEntr*; }
    efi LoaderInfo "systemd-boot 262"
    entry() { echo "nixos-$(basename $1).conf"; }
    ap() { AUTO_DEPLOY_STATUS=$PWD/status bash ad.sh apply "$@" >> out 2>&1; }
    fact() { sed -n "s/^$1=//p" facts; }
    untouched() { ! grep -qxE 'touched|reboot' calls && [ "$(fact current)" = $other ] && [ "$(fact booted)" = $other ]; }
    touch claim-ok
    start() { begin; rm -rf esp entry-unit; loader $other ""; : > released; }
    entry_unit="--wait --collect --quiet --unit=auto-deploy-boot -E LOCALE_ARCHIVE"
    plan stop NetworkManager.service
    start; ap amy switch; rc=$?
    [ $rc = 3 ] && grep -q 'use `apply amy boot`' out && ! grep -q claim calls || { cat out; fail "a laptop's refused switch: rc=$rc"; }
    start; ap amy boot; rc=$?
    [ $rc = 0 ] && grep -q "^amy: main .* takes effect at Dave's next restart" out && untouched || { cat calls out; fail "boot of a laptop: rc=$rc"; }
    [ "$(grep -v '^place' calls | tr '\n' ' ')" = "build copy checked claim profile $top boot-entry " ] || { cat calls; fail "not build, copy, check, claim, profile, boot entry"; }
    [ -s released ] || fail "boot keeps the machine's lease"
    # its entry gets no fresh tries from a job (selfheal.py, cmd_pre_switch)
    [ "$(cat entry-unit)" = "$entry_unit -E SELFHEAL_NO_FRESH_TRIES=1 $top/bin/switch-to-configuration boot" ] || { cat entry-unit; fail "a laptop's boot entry may get fresh tries"; }
    # again: nothing to do, also while the uploaded secrets wait for that
    # boot; the plan says whose turn it is
    echo older > units/.activated
    : > calls; : > out; ap amy boot; rc=$?
    [ $rc = 10 ] && grep -q "RESTART-PENDING amy" out && ! grep -qE 'copy|claim|profile|boot-entry' calls || { cat calls out; fail "a repeated boot: rc=$rc"; }
    bash ad.sh plan amy > planned 2>&1
    grep -q "^restart-pending (laptop: main is set for its next boot" planned && ! grep -q "^up-to-date" planned || { cat planned; fail "the plan of a laptop that waits for its restart"; }
    # a new secret is no repeat
    echo older > vars/key
    : > calls; ap amy boot; rc=$?
    [ $rc = 0 ] && grep -qx boot-entry calls || { cat out; fail "a new secret for the next boot: rc=$rc"; }
    echo secret > vars/key; rm units/.activated
    # a switch is still refused, not called done; one that is allowed goes on
    : > calls; ap amy switch; rc=$?
    [ $rc = 3 ] || { cat out; fail "a switch of a laptop that waits for its restart: rc=$rc"; }
    : > plan; : > calls; ap amy switch
    grep -qx claim calls && grep -qx touched calls || { cat calls out; fail "an allowed switch after a boot"; }
    # it failed to come up with this main and fell back: said, not repeated as good
    start; facts $other; sed -i "s|^profile=.*|profile=$top|" facts; loader $top +0-2
    bash ad.sh plan amy > planned 2>&1
    grep -q "^boot-entry-bad" planned && ! grep -q "^restart-pending" planned || { cat planned; fail "the plan of a laptop that fell back"; }
    # nor is it armed again: nothing is written, night after night
    for _ in 1 2; do
      : > calls; : > out; ap amy boot; rc=$?
      [ $rc = 5 ] && grep -q "amy failed to come up with this very main before.*nothing changed" out && ! grep -qxE 'claim|profile.*|boot-entry' calls && [ -e esp/loader/entries/nixos-$(basename $top)+0-2.conf ] || { cat calls out; fail "a laptop that fell back is armed again: rc=$rc"; }
    done
    # but a person may
    : > calls; : > out; AUTO_DEPLOY_FORCE=1 ap amy boot; rc=$?
    [ $rc = 0 ] && [ "$(cat entry-unit)" = "$entry_unit $top/bin/switch-to-configuration boot" ] || { cat entry-unit out; fail "a forced boot of a laptop that fell back: rc=$rc"; }
    # a server: no reboot into the fallback, also when the profile was set
    # back since (main would be a new generation, with an entry of its own)
    for was in $top $other; do
      start; sed -i "s|^profile=.*|profile=$was|" facts; loader $top +0-2; [ $was = $top ] || loader $other ""
      ap som reboot --detach; rc=$?
      [ $rc = 7 ] && grep -q "^auto-deploy: REBOOT-NEEDED-MANUAL som: this very main failed to come up there before" out && ! grep -qxE 'claim|profile.*|boot-entry|reboot' calls || { cat calls out; fail "a server that fell back is rebooted (profile $was): rc=$rc"; }
      : > calls; : > out; AUTO_DEPLOY_FORCE=1 ap som reboot --detach; rc=$?; rm -f going-down
      [ $rc = 0 ] && grep -qx reboot calls && [ "$(cat entry-unit)" = "$entry_unit $top/bin/switch-to-configuration boot" ] || { cat entry-unit calls out; fail "a forced reboot of a server that fell back: rc=$rc"; }
    done
    # nor when another generation of the same system still has tries: the
    # loader's own choice is the spent one
    start; sed -i "s|^profile=.*|profile=$top|" facts; loader $top +0-2
    spent=$(basename $top)
    sed "s/^title .*/title another generation/" esp/loader/entries/nixos-$spent+0-2.conf > esp/loader/entries/nixos-twin+2.conf
    ap som reboot --detach; rc=$?
    [ $rc = 7 ] && grep -q "REBOOT-NEEDED-MANUAL som" out && ! grep -qxE 'claim|profile.*|boot-entry|reboot' calls || { cat calls out; fail "a spent entry with a twin that has tries: rc=$rc"; }
    rm esp/loader/entries/nixos-twin+2.conf
    # with tries left, or when only an older main is bad: the reboot, still
    # without fresh tries
    for bad in "$top +1-1" "/nix/store/older +0-2"; do
      start; loader $bad
      ap som reboot --detach; rc=$?; rm -f going-down
      [ $rc = 0 ] && grep -qx reboot calls && [ "$(cat entry-unit)" = "$entry_unit -E SELFHEAL_NO_FRESH_TRIES=1 $top/bin/switch-to-configuration boot" ] || { cat entry-unit calls out; fail "a server's reboot ($bad): rc=$rc"; }
    done
    # no answer about the entries is not "none failed"
    touch boot-mute-early
    start; DEPLOY_LOOK_WAIT=1 ap som reboot --detach; rc=$?; rm boot-mute-early
    [ $rc = 75 ] && ! grep -qxE 'claim|reboot' calls || { cat calls out; fail "no answer about the boot entries: rc=$rc"; }
    echo "ok: a main that failed to boot is not armed again by a job"
    # a server has reboot
    start; ap sgp boot; rc=$?
    [ $rc = 2 ] && grep -q "sgp is a server" out && [ ! -s calls ] || { cat calls out; fail "boot of a server: rc=$rc"; }
    # a failed install: the profile is again what boots next, be it the
    # running system or an earlier boot's
    touch boot-fails
    for was in $other /nix/store/earlier; do
      start; sed -i "s|^profile=.*|profile=$was|" facts; loader $was +2
      ap amy boot; rc=$?
      [ $rc = 2 ] && [ "$(fact profile)" = $was ] && untouched && [ "$(grep -c '^profile' calls)" = 2 ] && ! grep -q "takes effect" out || { cat calls out facts; fail "a failed boot entry (profile $was): rc=$rc"; }
    done
    rm boot-fails
    # one that failed after loader.conf was written: main boots next, so the
    # profile stays main and nothing else is said
    touch boot-fails-late
    start; ap amy boot; rc=$?
    [ $rc = 0 ] && [ "$(fact profile)" = $top ] && [ "$(grep -c '^profile' calls)" = 1 ] && untouched && grep -q "boot failed on amy .*which stands" out && grep -q "takes effect at Dave's next restart" out || { cat calls out facts; fail "an install that failed after loader.conf: rc=$rc"; }
    # unless something else boots
    efi LoaderEntryPreferred "$(entry $other)"
    start; ap amy boot; rc=$?; rm boot-fails-late; unset_efi
    [ $rc = 2 ] && [ "$(fact profile)" = $other ] || { cat out; fail "a late failure with another next boot: rc=$rc"; }
    # EFI variables that rank above loader.conf decide what boots
    for v in LoaderEntryOneShot LoaderEntryPreferred; do
      for tries in "" +2 +1-1; do
        start; loader $other "$tries"; efi $v "$(entry $other)"
        ap amy boot; rc=$?
        [ $rc = 5 ] && grep -qF "next-boot: next=$other (by the EFI variable $v)" out && ! grep -q "takes effect" out || { cat out; fail "$v picks another entry (tries '$tries'): rc=$rc"; }
        : > out; ap amy boot; rc=$?
        [ $rc = 5 ] || { cat out; fail "$v, repeated: rc=$rc"; }
        bash ad.sh plan amy > planned 2>&1
        grep -q "^next-boot-other .*$other by=$v" planned && ! grep -q "^restart-pending" planned || { cat planned; fail "the plan with $v"; }
        unset_efi
      done
      # one that names main itself, or no entry there is, changes nothing
      for e in "$(entry $top)" nixos-gone.conf; do
        start; efi $v "$e"; ap amy boot; rc=$?; unset_efi
        [ $rc = 0 ] && grep -q "takes effect" out || { cat out; fail "$v = $e: rc=$rc"; }
      done
    done
    # an entry without tries left: the one-shot starts it, `preferred` not
    start; loader $other +0-2; efi LoaderEntryPreferred "$(entry $other)"; ap amy boot; rc=$?
    [ $rc = 0 ] || { cat out; fail "a preferred entry without tries left: rc=$rc"; }
    efi LoaderEntryOneShot "$(entry $other)"; : > out; ap amy boot; rc=$?; unset_efi
    [ $rc = 5 ] || { cat out; fail "a one-shot entry without tries left: rc=$rc"; }
    # the one-shot goes first; no file of its own: known from the last boot
    start; efi LoaderEntryPreferred "$(entry $other)"; efi LoaderEntryOneShot "$(entry $top)"; ap amy boot; rc=$?; unset_efi
    [ $rc = 0 ] || { cat out; fail "the one-shot does not go first: rc=$rc"; }
    start; efi LoaderEntries "$(entry $other)" auto-windows; efi LoaderEntryOneShot auto-windows; ap amy boot; rc=$?; unset_efi
    [ $rc = 5 ] && grep -q "next=auto-windows" out || { cat out; fail "a one-shot Windows: rc=$rc"; }
    # self-heal's LoaderEntryDefault ranks below `preferred`
    start; efi LoaderEntryDefault "$(entry $other)"; ap amy boot; rc=$?; unset_efi
    [ $rc = 0 ] || { cat out; fail "LoaderEntryDefault counts: rc=$rc"; }
    # not known what decides: no promise
    mv efi noefi; start; ap amy boot; rc=$?; mv noefi efi
    [ $rc = 5 ] && ! grep -q "takes effect" out || { cat out; fail "without systemd-boot's variables: rc=$rc"; }
    # an older main, asked for while a newer one waits for the restart: done
    # (10), not later (75), unless that one does not boot next
    start; git -C repo rev-parse HEAD > hw; echo other > runs; echo $top > waits; loader $top +2
    AUTO_DEPLOY_REV=$cur ap amy boot; rc=$?
    [ $rc = 10 ] && grep -q "SKIPPED-NEWER amy.*set for its next boot" out && ! grep -q claim calls || { cat out; fail "a newer main waits for its restart: rc=$rc"; }
    loader $other ""; AUTO_DEPLOY_REV=$cur ap amy boot; rc=$?
    [ $rc = 75 ] || { cat out; fail "a newer main that does not boot next: rc=$rc"; }
    # never for a server
    loader $top +2; AUTO_DEPLOY_REV=$cur ap sgp switch; rc=$?; rm runs waits
    [ $rc = 75 ] || { cat out; fail "a server that waits for its reboot: rc=$rc"; }
    echo "ok: what the boot loader really starts next"
    # the connection lost: judged by what the boot loader has
    touch boot-lost
    start; ap amy boot; rc=$?
    [ $rc = 0 ] && [ "$(fact profile)" = $top ] || { cat out; fail "a boot entry written without us: rc=$rc"; }
    touch boot-lost-early
    start; ap amy boot; rc=$?; rm boot-lost boot-lost-early
    [ $rc = 2 ] && [ "$(fact profile)" = $other ] || { cat out; fail "a boot entry that never came: rc=$rc"; }
    # no answer is no promise
    touch boot-mute
    start; DEPLOY_LOOK_WAIT=1 ap amy boot; rc=$?; rm boot-mute
    [ $rc = 4 ] && ! grep -q "takes effect" out && [ ! -s released ] || { cat out; fail "no answer after the boot entry: rc=$rc"; }
    rm claim-ok
    echo "ok: a laptop gets main as its next boot, and nothing else"
    rm -rf bin; hash -r

    # --- 2. collections, in a store of our own
    export NIX_STORE_DIR=$PWD/s/store NIX_STATE_DIR=$PWD/s/var NIX_LOG_DIR=$PWD/s/log NIX_CONF_DIR=$PWD/s/etc
    export NIX_REMOTE= NIX_CONFIG="experimental-features = nix-command flakes
    flake-registry = $PWD/registry.json
    substituters =
    build-users-group ="
    mkdir -p s/store s/etc src
    echo '{"flakes":[],"version":2}' > registry.json
    nix-store --init 2>/dev/null
    collect() {
      ${
        if fastNixGc != null then
          ''fast-nix-gc --keep-recent 0h --ensure-free 100% --no-vacuum --store-dir $NIX_STORE_DIR --state-dir $NIX_STATE_DIR >> gc.log 2>&1 || { tail gc.log; fail "fast-nix-gc"; }''
        else
          ""
      }
      nix-store --gc >> gc.log 2>&1 || { tail gc.log; fail "nix-store --gc"; }
    }
    echo '{ outputs = _: { v = "main"; }; }' > src/flake.nix
    printf '%s\n' "wt=$PWD/src; nixc=(nix); clan=none; r() { :; }; . $common" > dep.sh
    # fails once the source it is given is gone, as clan did
    printf '%s\n' 'p=$(cat $work/clan-source)' \
      'echo try >> $work/tries' \
      '[ -e "$p" ] || { echo "error: opening file \"$p\": No such file or directory"; exec cat $work/next-source > $work/clan-source; }' \
      'echo evaluated' > clan.sh

    # the control: unprotected, the collection takes it
    p=$(nix-store --add src); collect
    [ ! -e "$p" ] || fail "the collection keeps what nothing holds: this test proves nothing"

    cat dep.sh - > life.sh <<'EOF'
    keep_source
    out=$(nix-store --add $work/dep.sh); keep "$out" || exit 1
    echo "$out" > $work/kept-out
    touch $work/ready
    while [ ! -e $work/stop ]; do sleep 0.05; done
    EOF
    for how in end KILL; do
      rm -f ready stop
      bash life.sh & d=$!
      until_ 20 "[ -e $work/ready ]" || fail "keep"
      kept="$(ls -d $NIX_STORE_DIR/*-source) $(cat kept-out)"
      collect
      for p in $kept; do [ -e "$p" ] || fail "$p collected under a running deploy"; done
      if [ $how = end ]; then touch stop; else kill -KILL $d; fi
      wait $d 2>/dev/null
      until_ 5 "! grep -qsa DEPLOY_KEEPS= /proc/[0-9]*/environ" || fail "still held after the deploy's $how"
      collect
      for p in $kept; do [ ! -e "$p" ] || fail "$p stays after the deploy's $how"; done
    done
    echo "ok: source and system outlive a collection, not the deploy"

    # a collection that runs already has read the environments: it is told
    # (nix's gc.lock and socket, answered as a collector does)
    cat > gc.py <<'EOF'
    import fcntl, os, socket, sys
    state = os.environ["NIX_STATE_DIR"]
    lock = open(state + "/gc.lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    os.makedirs(state + "/gc-socket", exist_ok=True)
    path = state + "/gc-socket/socket"
    if os.path.exists(path): os.unlink(path)
    s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen(5)
    open("gc-up", "w").close()
    while True:
        c, _ = s.accept()
        for line in c.makefile("r"):
            print(line.strip(), file=open("told", "a"), flush=True)
            c.sendall(b"1")
    EOF
    p=$(nix-store --add dep.sh)
    python3 gc.py & g=$!
    until_ 10 "[ -e gc-up ]" || fail "gc.py"
    cat dep.sh - > told.sh <<EOF
    keep "$p"
    EOF
    timeout 20 bash told.sh || fail "keep during a collection"
    kill $g; wait $g 2>/dev/null
    grep -q "$(basename "$p")" told || fail "a running collection is not told what to keep"
    echo "ok: a collection that runs already is told"

    # gone all the same (a deploy tool that could not keep it): once more
    cat dep.sh - > again.sh <<'EOF'
    with_source $work/again.log bash $work/clan.sh
    EOF
    sed -i 's|exec cat .*|cp $work/next-source $work/clan-source; exit 1; }|' clan.sh
    p=$(nix-store --add src); mv src src-source; p=$(nix-store --add src-source); echo "$p" > clan-source; collect
    [ ! -e "$p" ] || fail "not collected"
    mv src-source src
    nix-store --add dep.sh > next-source
    : > tries; bash again.sh || { cat again.log; fail "a missing source fails the deploy"; }
    [ "$(wc -l < tries)" = 2 ] && grep -q evaluated again.log && grep -q "fetching it again" again.log || { cat again.log; fail "not run again once"; }
    # any other failure is not repeated
    : > tries; echo 'echo try >> $work/tries; echo "error: attribute missing"; exit 3' > clan.sh
    bash again.sh; [ $? = 3 ] && [ "$(wc -l < tries)" = 1 ] || fail "another failure was repeated"
    echo "ok: a missing source is fetched again"
    touch $out
  ''
