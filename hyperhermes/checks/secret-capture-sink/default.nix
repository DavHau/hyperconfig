# Offline check of ../../modules/core/patches/hermes-secret-capture-sink.patch on
# the patched hermes package: a bound sink takes the masked `secret` answer for
# its name and nothing lands in the profile .env; another name, or after the
# block, is saved as before. Plus upstream's secret-capture tests the save path
# shares.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-secret-capture-sink-check";
  tests = [
    "tests/hermes_cli/test_config_secret_sink.py"
  ];
}
