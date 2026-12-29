# Offline check of ../../modules/core/patches/hermes-quota-hint.patch on the
# patched hermes package: a command that hits a storage limit names ~/scratch.
# Plus upstream's own tests of the failure hints.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-quota-hint-check";
  tests = [
    "tests/hyperhermes/test_quota_hint.py"
    "tests/tools/test_terminal_hints.py"
  ];
}
