# Running only chosen sections (subtests) of a NixOS VM test, for the time
# while one of them fails. An overlay for the pkgs that the checks are made
# with (../../flake.nix, and the fleet's flake): every `testers.runNixOSTest`
# gets ./module.nix, which changes nothing in the test itself and adds
#
#   <check>.only.<section>                  one section
#   <check>.only.<section>.only.<section>   two, and so on
#
# The section is the subtest's name in lower case, all but letters and digits
# as "-". List them: nix eval .#checks.x86_64-linux.<check>.only --apply
# builtins.attrNames. What is outside of subtests (the setup) always runs, and
# so do the earlier subtests whose variables are used or that a comment
# `# needs: <start of a subtest's name>` in the subtest names (./select.py).
# Such a run is never the check: its derivation is vm-test-run-PARTIAL-<name>,
# and remote-check ends it with exit=partial.
#
# No default time limit here: nixpkgs' own globalTimeout, 3600 s, is twice the
# longest run of a test that sets none (1799 s on som, 2026; most take under
# 300), and what fails late fails on an assertion, not on that limit.
#
# For the test scripts themselves, ./units_up.py: waits that end once the
# unit they wait for can't come up any more.
final: prev: {
  testers = prev.testers // {
    runNixOSTest =
      test:
      prev.testers.runNixOSTest {
        imports = [
          test
          ./module.nix
        ];
      };
  };
}
