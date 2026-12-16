# Offline check of ../../modules/core/patches/hermes-system-shutdown-bounded-stop.patch
# on the patched hermes package: the shutdown marker gives a signal stop a
# budget that caps the drain and the watchdog leash, a deploy restart (no
# marker) keeps the full drain, a stale or bad marker is ignored, and the
# stale-unit check reads a system unit's timeout from the system manager.
# Plus upstream's launchd drain-cap and cron shutdown-drain tests the
# budget path shares.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-system-shutdown-stop-check";
  tests = [
    "tests/gateway/test_system_shutdown_budget.py"
    "tests/gateway/test_launchd_exit_timeout_drain_cap.py"
    "tests/gateway/test_cron_shutdown_drain.py"
  ];
}
