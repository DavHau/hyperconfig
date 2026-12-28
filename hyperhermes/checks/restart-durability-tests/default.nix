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
  # A C compiler for the slow-fsync shim of test_storage_contention.py.
  nativeBuildInputs = [
    pkgs.git
    pkgs.stdenv.cc
  ];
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
    "tests/tools/test_resumed_subagent_titles.py"
    "tests/tools/test_delegate_continue.py"
    "tests/tools/test_delegate_auto_resume.py"
    # hermes-continued-subagent-auto-resume.patch, and upstream's test that a limit still reports at once
    "tests/tools/test_continued_subagent_restart.py"
    "tests/tools/test_delegate_auto_resume_silent.py"
    # hermes-store-contention.patch: the writer lock held past every patience, and slow fsyncs
    "tests/agent/test_storage_contention.py"
    # ... and together with hermes-continued-subagent-auto-resume.patch: a restart or a stop meanwhile
    "tests/tools/test_busy_store_restart.py"
    "tests/agent/test_turn_facade_lease.py"
    "tests/agent/test_tool_call_incremental_persistence.py"
    "tests/persistence_sqlite/core/test_wal_checkpoint_strategy.py"
    "tests/persistence_sqlite/core/test_state_db_corrupt_quarantine.py"
    "tests/persistence_sqlite/core/test_retired_wal_generation_capture.py"
    # hermes-restore-late-holder.patch, and upstream's tests of the same fallback
    "tests/persistence_sqlite/admin/test_restore_late_holder.py"
    "tests/persistence_sqlite/admin/test_restore_holder_scan.py"
    "tests/hermes_cli/test_restore_own_holder_guard.py"
    "tests/persistence_sqlite/core/test_wal_active_confirmed.py"
    "tests/persistence_sqlite/core/test_database_pragmas.py"
    # hermes-stuck-guard-planned-restarts.patch, and upstream's tests of the guard and of a local route's receipt
    "tests/gateway/test_stuck_guard_planned_restart.py"
    "tests/hermes_cli/test_oneshot_planned_restarts.py"
    "tests/tui_gateway/test_planned_restart_attempts.py"
    "tests/gateway/test_stuck_loop.py"
    "tests/gateway/test_active_turn_recovery.py"
    "tests/gateway/test_local_route_orphan_reap_stamp.py"
    # hermes-subagent-late-stop-report.patch
    "tests/tools/test_last_moment_stop.py"
    "tests/tools/test_late_stop_answers.py"
    # ... and together with hermes-store-contention.patch
    "tests/tools/test_late_stop_busy_store.py"
    # hermes-restart-handover-settle.patch
    "tests/tools/test_slow_handover_at_exit.py"
    # hermes-auto-resume-times-name-the-day.patch
    "tests/tools/test_auto_resume_times.py"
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
