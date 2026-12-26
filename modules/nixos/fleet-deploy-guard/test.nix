# ./fleet-deploy-guard.sh with a local repository standing in for GitHub:
# a claim of main's tip goes through and its toplevel passes the check; an
# older revision is refused at claim (exit 3) and its toplevel at the check
# (no claim); a revision not on main (an unpushed tree) is refused (exit
# 4); a second deployer is kept off while the lease runs (exit 75), and
# gets on after release; after a force-push dropped the last deployed
# revision only main's new tip is accepted; `allow` lets a person's
# rollback through; the running system and dry-activate always pass; a
# running system without the guard (the first deploy) passes.
{ pkgs }:
pkgs.runCommand "fleet-deploy-guard-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.git
      pkgs.coreutils
      pkgs.util-linux
    ];
    script = ./fleet-deploy-guard.sh;
  }
  ''
    # stdenv's errexit would end the run at the first expected refusal
    set +e -uo pipefail
    export HOME=$TMPDIR GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q -b main up
    c() { git -C up commit -q --allow-empty -m "$1"; git -C up rev-parse HEAD; }
    r1=$(c one); r2=$(c two); r3=$(c three)
    git -C up switch -q -c side "$r2"; rx=$(c unpushed); git -C up switch -q main
    export FLEET_DEPLOY_GUARD_STATE=$TMPDIR/state FLEET_DEPLOY_GUARD_RUN=$TMPDIR/run
    export FLEET_DEPLOY_GUARD_REMOTE=file://$TMPDIR/up FLEET_DEPLOY_GUARD_CURRENT=$TMPDIR/current
    # the running system carries the guard (not the first deploy)
    mkdir -p cur/sw/bin && touch cur/sw/bin/fleet-deploy-guard && chmod +x cur/sw/bin/fleet-deploy-guard
    ln -s $TMPDIR/cur current
    g() { bash "$script" "$@"; }
    T1=/nix/store/00000000000000000000000000000001-nixos-system-x
    T2=/nix/store/00000000000000000000000000000002-nixos-system-x
    T3=/nix/store/00000000000000000000000000000003-nixos-system-x
    T4=/nix/store/00000000000000000000000000000004-nixos-system-x
    want() { # rc command...
      local w=$1; shift
      said=$("$@" 2>&1); rc=$?
      echo "[$rc] $* :: $said"
      [ "$rc" = "$w" ] || { echo "FAIL: want rc=$w"; exit 1; }
    }
    want 0 g claim $T2 $r2 hermes
    want 0 g check $T2 switch
    want 0 g release hermes
    # Agave deploys a newer main
    want 0 g claim $T3 $r3 agave
    # Hermes' older tree comes late: refused at claim and at the switch
    want 75 g claim $T2 $r2 hermes
    want 0 g release agave
    want 3 g claim $T1 $r1 hermes
    want 1 g check $T2 switch
    echo "$said" | grep -q "refusing to switch" || { echo "FAIL: the refusal says why: $said"; exit 1; }
    want 1 g check $T1 boot
    want 0 g check $T3 switch
    # an unpushed tree never gets on
    want 4 g claim $T4 $rx hermes
    want 4 g on-main $rx
    want 2 g on-main main
    want 0 g on-main $r1
    [ "$said" = "$r1" ] || { echo "FAIL: on-main says $said"; exit 1; }
    want 0 g on-main
    [ "$said" = "$r3" ] || { echo "FAIL: the tip is $said"; exit 1; }
    # looking is free; the running system too
    want 0 g check $T1 dry-activate
    rm current; ln -s $T1 current
    want 0 g check $T1 switch
    rm current; ln -s $TMPDIR/cur current
    # force-push of main dropping r3: only the new tip
    git -C up reset -q --hard "$r1"; r5=$(c rewritten)
    want 3 g claim $T1 $r1 hermes
    want 0 g claim $T4 $r5 hermes
    want 0 g release hermes
    # a person's deliberate rollback
    want 1 g check $T1 switch
    want 0 g allow $T1 "rollback by hand"
    want 0 g check $T1 switch
    # a Tang peer held by one deployer's reboot: the other is kept off
    want 0 g hold agave 600
    want 75 g claim $T4 $r5 hermes
    want 75 g hold hermes
    want 0 g release agave
    want 0 g hold hermes 600
    want 0 g release hermes
    # a running system older than the guard (a rollback, an old
    # generation booted) once claims exist: claims still rule
    rm current; ln -s /nonexistent current
    want 1 g check $T2 switch
    want 0 g check $T4 switch
    # ... and before anything was claimed here: the first deploy passes
    rm -f $TMPDIR/state/high-water
    want 0 g check $T2 switch
    g status
    touch $out
  ''
