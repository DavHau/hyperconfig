# restart-needed.sh against fake booted/current systems: equal -> nothing
# (exit 1 with --check/--why); kernel, initrd, kernel-modules alone (a new
# NVIDIA build) or kernel-params alone (contents, not the path) differing
# -> "Restart Needed" (exit 0) and --why names exactly that part, also
# with explicit BOOTED TARGET arguments (the deploy tools' form); a missing
# booted link -> nothing; --prom prints the gauge.
{ pkgs }:
pkgs.runCommand "restart-needed-test"
  {
    nativeBuildInputs = [ pkgs.bash ];
    script = ./restart-needed.sh;
  }
  ''
    set -euo pipefail
    rn() { bash $script "$@"; }
    mk() { # dir kernel initrd modules params
      mkdir -p $1 store/$4
      touch store/$2 store/$3
      ln -s $PWD/store/$2 $1/kernel
      ln -s $PWD/store/$3 $1/initrd
      ln -s $PWD/store/$4 $1/kernel-modules
      echo "$5" > $1/kernel-params
    }
    # b: same boot parts as a, another toplevel
    mk a k1 i1 m1 "quiet x=1"; mk b k1 i1 m1 "quiet x=1"
    mk c k2 i1 m1 "quiet x=1"; mk d k1 i2 m1 "quiet x=1"
    mk e k1 i1 m2 "quiet x=1"; mk f k1 i1 m1 "quiet x=2"

    export RESTART_NEEDED_BOOTED=$PWD/a RESTART_NEEDED_CURRENT=$PWD/b
    [ -z "$(rn)" ]
    if rn --check; then echo "equal systems reported as owed"; exit 1; fi
    if rn --why >/dev/null; then echo "equal systems: --why exit 0"; exit 1; fi
    [ "$(rn --prom | tail -1)" = "restart_needed 0" ]
    if rn --why $PWD/a $PWD/b >/dev/null; then echo "explicit equal pair owed"; exit 1; fi

    for c in c:kernel d:initrd e:kernel-modules f:kernel-params; do
      diff=''${c%%:*} part=''${c#*:}
      export RESTART_NEEDED_CURRENT=$PWD/$diff
      [ "$(rn)" = "Restart Needed" ] || { echo "$diff: not owed"; exit 1; }
      rn --check
      [ "$(rn --why)" = "$part" ] || { echo "$diff: --why is not $part"; exit 1; }
      [ "$(rn --prom | tail -1)" = "restart_needed 1" ]
      export RESTART_NEEDED_CURRENT=$PWD/b
      [ "$(rn --why $PWD/a $PWD/$diff)" = "$part" ] || { echo "$diff: explicit --why is not $part"; exit 1; }
    done

    export RESTART_NEEDED_BOOTED=$PWD/missing RESTART_NEEDED_CURRENT=$PWD/c
    [ -z "$(rn)" ]
    if rn --check; then echo "missing booted reported as owed"; exit 1; fi
    # explicit BOOTED TARGET (the deploy tools): a missing one is an error
    rc=0; rn --why $PWD/missing $PWD/c >/dev/null 2>&1 || rc=$?
    [ $rc = 2 ] || { echo "explicit missing booted: rc $rc, not 2"; exit 1; }
    rc=0; rn --why $PWD/a $PWD/missing >/dev/null 2>&1 || rc=$?
    [ $rc = 2 ] || { echo "explicit missing target: rc $rc, not 2"; exit 1; }
    if rn --bogus 2>/dev/null; then exit 1; fi
    touch $out
  ''
