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
  # All of upstream's storage tests with ours among them, for every change to a
  # patch that touches persistence/ (hermes-store-contention,
  # hermes-restore-late-holder, ...): a failure there has to be looked at, none
  # is known and accepted.
  shards = 12;
  tests = [
    "tests/persistence_sqlite"
    "tests/tools/test_background_restart_safe.py"
    # hermes-stream-final-response.patch
    "tests/gateway/test_stream_final_response.py"
    # hermes-process-state-no-fsync.patch
    "tests/gateway/test_process_state_without_fsync.py"
    # hermes-foreground-handover-switch.patch
    "tests/tools/test_foreground_handover_off.py"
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
    # hermes-restore-late-holder.patch: upstream's test of the same fallback
    "tests/hermes_cli/test_restore_own_holder_guard.py"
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
    # hermes-resume-busy-credentials.patch, and upstream's tests of the pool and of the refusals it changes
    "tests/tools/test_auto_resume_busy_credentials.py"
    # hermes-subagent-shutdown-error.patch
    "tests/tools/test_subagent_shutdown_error.py"
    # hermes-auto-resume-idle.patch: a store left alone never hides a subagent to resume
    "tests/tools/test_auto_resume_idle_reads.py"
    "tests/tools/test_output_log_retirement.py"
    "tests/persistence_sqlite/authority/test_poll_reads.py"
    # hermes-code-kernel-scope.patch, and upstream's tests of the kernel and of the scope it shares
    "tests/tools/test_code_kernel_scope.py"
    "tests/tools/test_code_kernel.py"
    "tests/tools/test_code_kernel_owned_group.py"
    "tests/tools/test_local_foreground_scope.py"
    # hermes-redact-login-flags.patch, and upstream's tests of the pass it extends and of streamed replies
    "tests/agent/test_redact_login_flags.py"
    "tests/agent/test_redact.py"
    "tests/agent/test_redact_cli_flag_context.py"
    "tests/agent/test_redact_leak_shapes.py"
    "tests/gateway/test_stream_consumer_secret_holdback.py"
    "tests/gateway/test_stream_consumer_long_secret_holdback.py"
    # hermes-plugin-timeout-fenced.patch, and upstream's tests of the deadline, the stop and the plugin wrappers
    "tests/tools/test_plugin_timeout_fenced.py"
    "tests/agent/test_sequential_tool_timeout.py"
    "tests/agent/test_concurrent_stop_phase.py"
    "tests/agent/test_terminal_approval_batch.py"
    "tests/hermes_cli/test_plugins_middleware_chain.py"
    # hermes-terminal-batch-device.patch
    "tests/agent/test_terminal_batch_device.py"
    # hermes-late-tee.patch
    "tests/tools/test_late_tee.py"
    # hermes-subagent-live-model.patch, and upstream's tests of the lists and events it changes
    "tests/tools/test_subagent_live_model.py"
    "tests/tui_gateway/test_subagent_roster.py"
    "tests/tui_gateway/test_subagent_snapshot.py"
    "tests/agent/test_subagent_progress.py"
    "tests/gateway/test_fanout_roster_delivery.py"
    # hermes-cell-command-handover.patch, and upstream's tests of the replay notices it extends
    "tests/tools/test_cell_command_handover.py"
    "tests/agent/test_replay_cleanup.py"
    # hermes-job-stop-confirmed.patch, and upstream's tests of the two clients' side
    "tests/tui_gateway/test_job_stop_confirmed.py"
    "tests/hermes_cli/test_gateway_tools.py"
    "tests/gateway/test_desktop_process_verbs.py"
    # hermes-stop-own-chat-only.patch, and upstream's tests of the gateway's /stop and of what belongs to a chat
    "tests/tui_gateway/test_stop_own_chat_only.py"
    "tests/gateway/test_stop_kills_chat_processes.py"
    "tests/gateway/test_session_process_lineage.py"
    "tests/tui_gateway/test_subagent_process_notice_stays_out_of_parent.py"
    "tests/tools/test_persist_on_release.py"
    # hermes-dispatch-evidence-test-deadline.patch
    "tests/agent/test_tool_dispatch_evidence.py"
    # hermes-scope-probe-test-isolation.patch, and upstream's test that the leftover broke
    "tests/gateway/test_systemd_scope_probe_isolation.py"
    "tests/hermes_cli/test_kanban_gateway_restart_handoff.py"
    # hermes-cron-lost-before-model.patch, and upstream's tests of the re-runs and of the recovery it extends
    "tests/cron/test_lost_before_model.py"
    "tests/cron/test_unreachable_retry.py"
    "tests/cron/test_cron_recovery.py"
    "tests/cron/test_cron_recover_pause.py"
    "tests/cron/test_canonical_receipt_bookkeeping.py"
    "tests/cron/test_live_firer_receipt_recovery.py"
    "tests/gateway/test_session_cron.py"
    # hermes-interrupted-call-names.patch, and upstream's tests of the effect fence it changes
    "tests/tools/test_interrupted_call_names.py"
    "tests/agent/subagents/test_resume_effect_fence.py"
    "tests/agent/subagents/test_effect_occurrences.py"
    "tests/agent/subagents/test_resume_fence_owner_after_compression.py"
    "tests/session_rules/test_safe_continuation.py"
    "tests/contracts/authority/test_subagent_ledger_contract.py"
    "tests/tools/test_delegate_auto_resume_route.py"
    "tests/tools/test_dashboard_subagent_auto_resume.py"
    "tests/agent/test_credential_pool.py"
    "tests/agent/test_credential_pool_operations.py"
    "tests/agent/test_credential_pool_disk_order.py"
    "tests/hermes_cli/test_auth_lock_timeout_diagnosis.py"
    # Upstream's own tests of what v2 changes: lease holders, auto-continue, the notification turn claim.
    "tests/neutral/test_neutral_helpers.py"
    "tests/tui_gateway/test_auto_continue.py"
    "tests/tui_gateway/test_notification_turn_release.py"
  ];
  # The boot-time check that starts an on-demand dashboard for left work: its stale-checkpoint guard.
  extra = ''
    ${pkgs.python3}/bin/python3 ${./dashboard-pending-test.py} ${../../modules/core/dashboard-pending.py} >> $out
  '';
}
