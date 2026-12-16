# restart-needed.sh against fake booted/current systems: equal -> nothing
# (exit 1 with --check/--why); kernel, initrd, kernel-modules alone (a new
# NVIDIA build) or kernel-params alone (contents, not the path) differing
# -> "Restart Needed" (exit 0) and --why names exactly that part, also
# with explicit BOOTED TARGET arguments (the deploy tools' form); a missing
# booted link -> nothing; --prom prints the gauges, boot_entry_pending
# against the boot default and reboot_scheduled from the waiter's state.
# Then fleet-boot-entry-stranded's PromQL (./promql.nix) through promtool:
# fires only for an entry pending with no waiter and no reboot already owed.
{ pkgs }:
let
  promql = import ./promql.nix;
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = [
            {
              alert = "stranded";
              expr = promql.bootEntryStranded;
              "for" = "30m";
            }
          ];
        }
      ];
    }
  );
  # 2026-12-16 replayed: som (entry pending, waiter active for the first
  # 60 min, then stopped), vit (entry pending, waiter active throughout),
  # bam (entry pending and already owed: fleet-reboot-pending's case), sgp
  # (nothing), nas (entry pending, no waiter, but the boot fell back from
  # that entry: self-heal's case, no page).
  series = instance: pending: scheduled: owed: fallback: [
    {
      series = ''boot_entry_pending{instance="${instance}",job="u"}'';
      values = pending;
    }
    {
      series = ''reboot_scheduled{instance="${instance}",job="u"}'';
      values = scheduled;
    }
    {
      series = ''restart_needed{instance="${instance}",job="u"}'';
      values = owed;
    }
    {
      series = ''selfheal_boot_fallback{instance="${instance}",job="u"}'';
      values = fallback;
    }
  ];
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "1m";
      tests = [
        {
          interval = "5m";
          input_series =
            series "som" "1x40" "1x12 0x28" "0x40" "0x40"
            ++ series "vit" "1x40" "1x40" "0x40" "0x40"
            ++ series "bam" "1x40" "0x40" "1x40" "0x40"
            ++ series "sgp" "0x40" "0x40" "0x40" "0x40"
            ++ series "nas" "1x40" "0x40" "0x40" "1x40";
          alert_rule_test = [
            # waiter still active: nothing
            {
              eval_time = "55m";
              alertname = "stranded";
              exp_alerts = [ ];
            }
            # stopped at 65 m: pending, not firing, for 30 min
            {
              eval_time = "90m";
              alertname = "stranded";
              exp_alerts = [ ];
            }
            # 30 min after the stop: som only
            {
              eval_time = "100m";
              alertname = "stranded";
              exp_alerts = [
                {
                  exp_labels = {
                    instance = "som";
                    job = "u";
                  };
                }
              ];
            }
          ];
        }
      ];
    }
  );
in
pkgs.runCommand "restart-needed-test"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.prometheus.cli
    ];
    script = ./restart-needed.sh;
  }
  ''
    set -euo pipefail
    rn() { bash $script "$@"; }
    # prom LINE [ENV=V...]: --prom prints LINE (captured first: grep -q on a
    # pipe would end the writer early under pipefail)
    prom() { local want=$1 out; shift; out=$(env "$@" bash $script --prom); grep -qx "$want" <<<"$out"; }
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

    export RESTART_NEEDED_BOOTED=$PWD/a RESTART_NEEDED_CURRENT=$PWD/b RESTART_NEEDED_DEFAULT=$PWD/b
    export RESTART_NEEDED_SCHEDULED=0
    [ -z "$(rn)" ]
    if rn --check; then echo "equal systems reported as owed"; exit 1; fi
    if rn --why >/dev/null; then echo "equal systems: --why exit 0"; exit 1; fi
    prom "restart_needed 0"
    prom "boot_entry_pending 0"
    prom "reboot_scheduled 0"
    if rn --why $PWD/a $PWD/b >/dev/null; then echo "explicit equal pair owed"; exit 1; fi

    for c in c:kernel d:initrd e:kernel-modules f:kernel-params; do
      diff=''${c%%:*} part=''${c#*:}
      export RESTART_NEEDED_CURRENT=$PWD/$diff
      [ "$(rn)" = "Restart Needed" ] || { echo "$diff: not owed"; exit 1; }
      rn --check
      [ "$(rn --why)" = "$part" ] || { echo "$diff: --why is not $part"; exit 1; }
      prom "restart_needed 1"
      export RESTART_NEEDED_CURRENT=$PWD/b
      [ "$(rn --why $PWD/a $PWD/$diff)" = "$part" ] || { echo "$diff: explicit --why is not $part"; exit 1; }
      # the stranded-entry shape: current unchanged, only the boot default differs
      export RESTART_NEEDED_DEFAULT=$PWD/$diff
      [ -z "$(rn)" ] || { echo "$diff: the boot default alone made it owed"; exit 1; }
      prom "restart_needed 0"
      prom "boot_entry_pending 1" || { echo "$diff: boot entry not seen as pending"; exit 1; }
      export RESTART_NEEDED_DEFAULT=$PWD/b
    done
    # a boot default with the booted system's boot parts: nothing pending
    export RESTART_NEEDED_DEFAULT=$PWD/a
    prom "boot_entry_pending 0"
    prom "reboot_scheduled 1" RESTART_NEEDED_SCHEDULED=1
    # no boot default (no profile yet): not pending
    prom "boot_entry_pending 0" RESTART_NEEDED_DEFAULT=$PWD/missing

    export RESTART_NEEDED_BOOTED=$PWD/missing RESTART_NEEDED_CURRENT=$PWD/c
    [ -z "$(rn)" ]
    if rn --check; then echo "missing booted reported as owed"; exit 1; fi
    # explicit BOOTED TARGET (the deploy tools): a missing one is an error
    rc=0; rn --why $PWD/missing $PWD/c >/dev/null 2>&1 || rc=$?
    [ $rc = 2 ] || { echo "explicit missing booted: rc $rc, not 2"; exit 1; }
    rc=0; rn --why $PWD/a $PWD/missing >/dev/null 2>&1 || rc=$?
    [ $rc = 2 ] || { echo "explicit missing target: rc $rc, not 2"; exit 1; }
    if rn --bogus 2>/dev/null; then exit 1; fi

    promtool test rules ${cases}
    touch $out
  ''
