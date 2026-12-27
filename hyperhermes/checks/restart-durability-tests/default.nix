# Offline check of ../../modules/core/patches/hermes-restart-durability-v1.patch
# on the patched hermes package: the patch's own pytest files against the
# installed modules (background jobs outliving a graceful stop and re-armed
# for their completion notice, the subagent auto-resume refund and restart
# note, the chat-turn auto-continue on a real SQLite admission store, the
# one-shot exit 75). The live side (a real unit restarted mid-work) is
# ../restart-durability.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-restart-durability-tests-check";
  # The subagent tests create a git worktree for the child.
  nativeBuildInputs = [ pkgs.git ];
  tests = [
    "tests/tools/test_background_restart_safe.py"
    "tests/tools/test_restart_safe_dashboard_handover.py"
    "tests/tools/test_subagent_restart_durability.py"
    "tests/gateway/test_restart_auto_continue.py"
    "tests/hermes_cli/test_gateway_drop_exit_code.py"
    # hermes-oneshot-restart-durable.patch
    "tests/hermes_cli/test_oneshot_restart_durable.py"
    # hermes-restart-durability-v2.patch
    "tests/tools/test_restart_durability_v2.py"
    # hermes-continued-subagent-auto-resume.patch, and upstream's test that a limit still reports at once
    "tests/tools/test_continued_subagent_restart.py"
    "tests/tools/test_delegate_auto_resume_silent.py"
    # Upstream's own tests of what v2 changes: lease holders, auto-continue, the notification turn claim.
    "tests/neutral/test_neutral_helpers.py"
    "tests/persistence_sqlite/coordination/test_lease_pid_namespace.py"
    "tests/tui_gateway/test_auto_continue.py"
    "tests/tui_gateway/test_notification_turn_release.py"
  ];
  # The boot-time check that starts an on-demand dashboard for left work: its stale-checkpoint guard.
  extra = ''
    ${pkgs.python3}/bin/python3 ${./dashboard-pending-test.py} ${../../modules/core/dashboard-pending.py} >> $out
  '';
}
