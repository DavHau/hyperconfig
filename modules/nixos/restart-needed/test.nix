# restart-needed.sh against fake booted/current systems: equal -> nothing
# (exit 1 with --check); kernel, initrd or kernel-modules differing ->
# "Restart Needed" (exit 0); a missing booted link -> nothing.
{ pkgs }:
pkgs.runCommand "restart-needed-test"
  {
    nativeBuildInputs = [ pkgs.bash ];
    script = ./restart-needed.sh;
  }
  ''
    set -euo pipefail
    rn() { bash $script "$@"; }
    mk() { # dir kernel initrd modules
      mkdir -p $1 store/$4
      touch store/$2 store/$3
      ln -s $PWD/store/$2 $1/kernel
      ln -s $PWD/store/$3 $1/initrd
      ln -s $PWD/store/$4 $1/kernel-modules
    }
    mk a k1 i1 m1; mk b k1 i1 m1; mk c k2 i1 m1; mk d k1 i2 m1; mk e k1 i1 m2

    export RESTART_NEEDED_BOOTED=$PWD/a RESTART_NEEDED_CURRENT=$PWD/b
    [ -z "$(rn)" ]
    if rn --check; then echo "equal systems reported as owed"; exit 1; fi

    for diff in c d e; do
      export RESTART_NEEDED_CURRENT=$PWD/$diff
      [ "$(rn)" = "Restart Needed" ] || { echo "$diff: not owed"; exit 1; }
      rn --check
    done

    export RESTART_NEEDED_BOOTED=$PWD/missing RESTART_NEEDED_CURRENT=$PWD/c
    [ -z "$(rn)" ]
    if rn --check; then echo "missing booted reported as owed"; exit 1; fi
    if rn --bogus 2>/dev/null; then exit 1; fi
    touch $out
  ''
