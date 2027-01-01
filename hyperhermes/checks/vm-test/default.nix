# Chosen sections of a VM test (../../lib/vm-test): which subtests a section
# needs (./select_test.py); the test itself stays the very same derivation;
# a partial run has another name, runs what was chosen and what that needs,
# and nothing else; units_up ends a wait for a unit that restarts for ever or
# has failed, and not one that comes up after some restarts.
{ pkgs, nixpkgs }:
let
  inherit (pkgs) lib;
  test = {
    name = "vm-test";
    globalTimeout = 600;
    nodes.machine =
      { pkgs, ... }:
      let
        service = script: {
          inherit script;
          startLimitIntervalSec = 0;
          serviceConfig = {
            Restart = "on-failure";
            RestartSec = "200ms";
          };
        };
      in
      {
        systemd.services.loops = service "exit 1";
        systemd.services.late = service ''
          echo >> /run/late
          [ $(wc -l < /run/late) -gt 4 ] || exit 1
          exec sleep infinity
        '';
        systemd.services.fails = {
          script = "exit 1";
        };
      };
    testScript = ''
      import time
      ${builtins.readFile ../../lib/vm-test/units_up.py}
      machine.wait_for_unit("multi-user.target")

      def ends_early(unit):
          began = time.monotonic()
          try:
              with units_up(machine, unit):
                  machine.succeed(f"systemctl start --no-block {unit}")
                  machine.wait_until_succeeds("test -e /run/never", timeout=300)
          except Exception as e:
              assert "can still come up" in str(e), e
          else:
              raise AssertionError("the wait succeeded")
          assert time.monotonic() - began < 120

      with subtest("Marks: one"):
          machine.succeed("echo one >> /run/marks")
          one = 1

      with subtest("marks: two"):
          machine.succeed("echo two >> /run/marks")

      with subtest("marks: three"):
          # needs: marks: two
          machine.succeed(f"echo three{one} >> /run/marks")

      with subtest("marks: all"):
          assert machine.succeed("cat /run/marks").split() == ["one", "two", "three1"]

      with subtest("a unit that restarts for ever"):
          ends_early("loops")

      with subtest("a unit that fails"):
          ends_early("fails")

      with subtest("a unit that comes up late"):
          with units_up(machine, "late"):
              machine.succeed("systemctl start --no-block late")
              machine.wait_until_succeeds("systemctl is-active late && test $(systemctl show -P NRestarts late) = 4", timeout=300)
    '';
  };
  full = pkgs.testers.runNixOSTest test;
  # without ../../lib/vm-test
  plain = nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.testers.runNixOSTest test;
  # "marks: all" fails without the sections before it, which it does not name
  three = full.only.marks-three;
  alone = pkgs.testers.testBuildFailure full.only.marks-all.config.rawTestDerivation;
in
assert full.drvPath == plain.drvPath;
assert lib.hasInfix "PARTIAL" three.name && three.drvPath != full.drvPath;
assert
  builtins.attrNames full.only == [
    "a-unit-that-comes-up-late"
    "a-unit-that-fails"
    "a-unit-that-restarts-for-ever"
    "marks-all"
    "marks-one"
    "marks-three"
    "marks-two"
  ];
pkgs.runCommand "vm-test-sections" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  cp ${../../lib/vm-test/select.py} select_sections.py
  cp ${./select_test.py} select_test.py
  python3 -m unittest -v select_test
  python3 select_sections.py ${full.driver}/test-script marks-three > three
  for there in 'echo one' 'echo two' 'echo three'; do grep -q "$there" three; done
  for gone in 'cat /run/marks' 'ends_early("'; do
    if grep -q "$gone" three; then echo "left in: $gone"; exit 1; fi
  done
  ls -d ${full} ${three} ${full.only.a-unit-that-fails.only.marks-one}
  grep -q 'PARTIAL RUN' ${alone}/testBuildFailure.log
  touch $out
''
