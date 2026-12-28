# Offline check of ../../modules/core/patches/hermes-process-wait-silent-extension.patch
# on the patched hermes package: where no completion notice reaches the caller,
# a long wait on a silent process blocks until it exits, prints, is released by
# a steer, or the cap elapses; short waits, printing processes and notified
# callers keep the plain window. Plus the existing wait tests it must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-process-wait-silent-check";
  tests = [
    "tests/tools/test_process_wait_silent_extension.py"
    "tests/tools/test_process_wait_clarity.py"
    "tests/tools/test_process_wait_auto_notify.py"
    "tests/agent/test_tool_deadline_declared_floor.py"
    # hermes-terminal-timeout-keeps-turn.patch, with the two upstream files it changes
    "tests/agent/test_terminal_timeout_keeps_turn.py"
    "tests/agent/test_terminal_approval_batch.py"
    "tests/agent/test_interrupt_issuer_attribution.py"
    # hermes-foreground-cap-without-timeout.patch, with the tests of the two paths it uses
    "tests/tools/test_foreground_cap_yields.py"
    "tests/tools/test_terminal_foreground_timeout_cap.py"
    "tests/tools/test_terminal_yield_to_background.py"
    "tests/tools/test_busy_message_yields_command.py"
  ];
}
