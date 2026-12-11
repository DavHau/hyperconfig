# Offline check of ../../modules/core/patches/hermes-dashboard-idle-exit.patch
# on the patched hermes package: the patch's own pytest file
# (tests/hermes_cli/test_dashboard_idle_exit_on_demand.py; the wheel drops
# tests/, so it is taken from the patch) against the installed modules. HTTP
# requests in flight count as clients; the watchdog waits for the idle
# window, for no background work and for the retirement fence;
# dashboard.idle_exit_seconds arms it for a plain dashboard. The unit side
# (start on connection, idle exit, nothing lost) is ../core.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-dashboard-idle-exit-check";
  tests = [
    "tests/hermes_cli/test_dashboard_idle_exit_on_demand.py"
  ];
}
