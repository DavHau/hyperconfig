# The hermes wheel patches, in the order they apply (fuzz 0). One list for
# the package (./package.nix) and the offline checks that run the patches'
# own tests (../../checks/patch-tests.nix).
{
  hermesWheelPatches = [
    # In the order of the v1.1.2 port's commits: the patches apply with
    # fuzz 0 in exactly this order. "After X" notes name what a patch
    # builds on.
    ./patches/hermes-gateway-restart-foreign-unit.patch
    ./patches/hermes-hosted-ocr-url.patch
    ./patches/hermes-dashboard-oidc-allowed-groups.patch
    ./patches/hermes-dashboard-resume-after-restart.patch
    ./patches/hermes-openrouter-all-models.patch
    ./patches/hermes-subagent-process-notice-stays-in-child.patch
    ./patches/hermes-memory-background-consolidation.patch
    # A message from another agent into a chat session
    # (./agent-notify.nix); extends the resume patches' startup hook.
    ./patches/hermes-agent-notify.patch
    # Chat uploads up to 1 GiB (streamed, spooled to disk), the upload route
    # on every surface and staged receipts on the TUI gateway's file.attach.
    # After the resume/notify patches (shares web_server.py, methods_prompt.py).
    ./patches/hermes-chat-upload-1g.patch
    ./patches/hermes-gateway-no-home-shutdown-broadcast.patch
    ./patches/hermes-vault-generate-password.patch
    ./patches/hermes-anthropic-env-base-url.patch
    ./patches/hermes-vision-every-model.patch
    # After the dashboard resume patch: it extends that patch's startup
    # resume and shutdown drain.
    ./patches/hermes-subagents-resume-after-restart.patch
    ./patches/hermes-busy-message-yields-command.patch
    ./patches/hermes-gateway-managed-unit-only.patch
    ./patches/hermes-no-sudo-prompt.patch
    ./patches/hermes-delegate-reject-at-capacity.patch
    ./patches/hermes-delegate-collapse-duplicate-tasks.patch
    ./patches/hermes-openrouter-exclude-native.patch
    # After the subagents resume patch and the duplicate collapse: it extends
    # both (re-dispatch from every turn, no copies of resuming subagents).
    ./patches/hermes-subagents-resume-every-turn.patch
    # After the exclude-native patch: extends its catalog filter lines.
    ./patches/hermes-openrouter-no-batch.patch
    # After the generate-password patch (its login classify sits in the
    # code these move), in this order: upstream #126889, #136981, then
    # hyperhermes' frames on the Camofox page backend.
    ./patches/hermes-vault-payment-consent-needs-card.patch
    ./patches/hermes-vault-payment-iframe-fill.patch
    ./patches/hermes-vault-payment-iframe-page-backend.patch
    # After the three vault-payment patches: isolated world and two-phase
    # writes for every fill script they and upstream send.
    ./patches/hermes-vault-fill-isolated-world.patch
    # After the isolated-world patch: Dave's rule, cards and addresses fill
    # on any site after a per-fill confirmation; logins stay origin-bound.
    ./patches/hermes-vault-payment-any-site.patch
    # The vault through the host's vault broker (vault-broker.nix): the
    # agent's uid cannot read it.
    ./patches/hermes-vault-broker-client.patch
    # After the any-site patch: an unanswered card or address confirmation
    # tells the agent how to ask again instead of reading as a refusal.
    ./patches/hermes-vault-payment-confirm-unanswered.patch
    # After it: card fields by many signals and by group, any web card
    # frame embedded directly in the page, agent-named fields (`fields`),
    # and a refusal listing what was found instead of "do not retry".
    ./patches/hermes-vault-card-fields-generic.patch
    # After it: only high-entropy vault values (card numbers, passwords and
    # tokens of 8+) enter the substring scrub; a scrubbed CVC, expiry or
    # postcode was an oracle that revealed the value.
    ./patches/hermes-vault-redaction-no-oracle.patch
    # After it: every card/address field goes through a verified write ladder (script write, again after
    # focus settled, trusted keys via the page backend), a field that takes none is reported with what was
    # tried; naming a field the vault detected itself is accepted (merged), not refused.
    ./patches/hermes-vault-fill-write-ladder.patch
    # After it: a root-only owner pre-approval (vault-broker.nix,
    # hermes-vault-preapprove) stands in for one card fill's confirmation,
    # matched and used up by the agent's vault broker.
    ./patches/hermes-vault-owner-preapproval.patch
    # After the env-base-url patch (uses its anthropic_env_base_url): an
    # auxiliary call (compaction's main-model fallback, the auto route)
    # reaches the TeamClaude gateway the credential is paired with.
    ./patches/hermes-aux-anthropic-env-gateway.patch
    # Tests only since hermes v1.1.0, which revalidates the history page
    # itself (If-None-Match -> 304; an unchanged open chat is not
    # re-downloaded on every sessions tick): kept as the regression check.
    ./patches/hermes-dashboard-messages-etag.patch
    # `lazy: true` MCP servers start on first use instead of at every
    # startup (mcp 2.x reports an absent ttlMs as 0 = expired cache).
    # Order-free: touches only mcp_tool.py's list pagination.
    ./patches/hermes-mcp-lazy-absent-ttl.patch
    # On-demand dashboards exit once idle (dashboard.idle_exit_seconds,
    # ./agents.nix). Order-free: web_server.py's uvicorn builder and
    # post-bind arming, web_server_idle_exit.py, a config default.
    ./patches/hermes-dashboard-idle-exit.patch
    # web_extract's optional `country` for backends that support it (the
    # local-extract plugin with a residential proxy, ../browser/web-extract).
    # Order-free: web_tools.py, web_tools_extract.py, code_execution_tool.py.
    ./patches/hermes-web-extract-country.patch
    # The backend's own resumes (startup, hermes-notify) use the Desktop
    # app's deferred resume, so a long session's lineage is not refused;
    # failed startup resumes are retried. After the resume and notify
    # patches (session_auto_continue.py, agent_notify.py).
    ./patches/hermes-resume-long-sessions.patch
    # The WhatsApp bridge the package ships (./package.nix) runs in place
    # from HERMES_INSTALL_ROOT, not a stale mirror in HERMES_HOME.
    # Order-free: touches only gateway/platforms/whatsapp_common.py.
    ./patches/hermes-whatsapp-packaged-bridge.patch
    # Last: nothing a gateway restart stops is lost. Background jobs
    # outlive a graceful stop (re-adopted with output, exit status and
    # completion notice), a subagent's auto-resume budget is refunded
    # while it makes progress and the resumed child is told what the
    # restart did, a chat turn a restart cut short continues once
    # (agent.restart_auto_continue), and a one-shot client whose turn the
    # gateway dropped exits 75.
    ./patches/hermes-restart-durability-v1.patch
    # After it (uses its restart_drop.py; config default next to
    # restart_auto_continue): a one-shot run follows its turn across a
    # gateway restart (agent.oneshot_restart_wait_seconds), the drain's
    # socket cut no longer stops a one-shot's turn, and a submit refused
    # storage_unavailable is retried with the same id.
    ./patches/hermes-oneshot-restart-durable.patch
    # After every patch that extends tui_gateway/agent_notify.py: root's
    # hermes-notify --new starts a fresh, titled chat session
    # (./agent-notify.nix).
    ./patches/hermes-agent-notify-new-session.patch
    # A restore/edit/regenerate cut must be the row the user chose
    # (truncate_target_row_id), a deeper cut needs the token its refusal
    # gave, and one cut can be undone by its receipt as history
    # (session.rewind_undo, `hermes sessions restore-rewind`). Last:
    # touches methods_prompt.py after the upload/resume patches.
    ./patches/hermes-rewind-guard.patch
    # Last (after restart-durability's hunks in process_registry.wait): a
    # long wait on a silent process blocks until it exits or prints where
    # no completion notice reaches the caller (subagents, chat -q/-z).
    ./patches/hermes-process-wait-silent-extension.patch
    # A gateway or dashboard stop during a system shutdown fits the budget
    # the unit's ExecStop writes (./agents.nix, shutdownStopBudget), via
    # the launchd exit-budget path; a deploy restart drains as before.
    ./patches/hermes-system-shutdown-bounded-stop.patch
    # The masked `secret` prompt's answer goes to a bound caller (the
    # vault-request plugin's secret_request, ../vault-request) instead of
    # the profile .env. Touches only save_env_value_secure.
    ./patches/hermes-secret-capture-sink.patch
    # Last (extends restart-durability-v1's process_registry_restart.py and
    # session_reaper.py, and the subagent resume's continuation.py): a
    # foreground command running at a restart is handed over to the next
    # process instead of killed, and a resumed subagent continues its own
    # interrupted turn (delegation.resume_in_place), no synthetic
    # "you were stopped" turn.
    ./patches/hermes-restart-durability-v2.patch
    # A filename search for a bare word with no match retries it as
    # *word*; a regex-looking filename pattern with no match gets a glob
    # hint. Touches only tools/builtin/files/search.py _dispatch_search.
    ./patches/hermes-search-files-substring-fallback.patch
    # Tests only since hermes v1.1.0, which knows Claude Opus 5.6 (the
    # fleet's default model) itself: mandatory thinking, price, catalogs.
    ./patches/hermes-claude-opus-5-6.patch
    # After restart-durability-v2 (same functions of resumable.py): a
    # subagent its parent continued with action='continue' resumes after a
    # restart or crash too.
    ./patches/hermes-continued-subagent-auto-resume.patch
    # A terminal command's timeout is its result, never the end of the turn.
    # Touches the tool executor, its approval batch and run_agent.py.
    ./patches/hermes-terminal-timeout-keeps-turn.patch
    # A sessions.changed notice reads the journaled rows, not the whole
    # sessions table, every few seconds of use. Touches only
    # tui_gateway/change_notice_log.py.
    ./patches/hermes-change-watcher-journal-reads.patch
    # The prompt cache's context generation is a number kept by triggers, not
    # a recount of the chat's whole archive several times a minute.
    ./patches/hermes-prompt-cache-generation-kept.patch
    # After it (same place in _schema.py): the roster's message count, polled
    # every 5 s, reads a whole chat only after a compaction or the like.
    ./patches/hermes-roster-count-kept.patch
    # A foreground command that names no timeout moves to the background at
    # the 600 s cap instead of blocking for terminal.timeout. Touches only
    # tools/terminal_tool.py and tools/terminal_tool_background.py.
    ./patches/hermes-foreground-cap-without-timeout.patch
    # After the restart-durability and one-shot patches (extends their
    # limits): planned restarts are no strikes for the stuck-loop guard, and
    # a suspended local session keeps its history.
    ./patches/hermes-stuck-guard-planned-restarts.patch
    # A busy state.db pauses a run instead of ending it, and commits no longer
    # fsync inside the one writer mutex. It shares subagents/resumable.py and
    # the tool executor with the patches above.
    ./patches/hermes-store-contention.patch
    # After store-contention (same functions of resumable.py, registry.py):
    # a stop while a subagent's run is ending still reports to its parent.
    ./patches/hermes-subagent-late-stop-report.patch
    # After restart-durability-v2 (process_registry_restart.py,
    # session_reaper.py): the exit waits for a running command's hand-over,
    # and only the kind of host that ran a command adopts it.
    ./patches/hermes-restart-handover-settle.patch
    # auto_resume.py only: a deadline that is not today names its day.
    ./patches/hermes-auto-resume-times-name-the-day.patch
    # A restore that replaces a database file looks for processes holding it
    # again right before it unlinks the file and its -wal/-shm: one that
    # opened it while the snapshot was copied and verified lost its files.
    ./patches/hermes-restore-late-holder.patch
    # The guard that keeps other processes from deleting a live store's -wal
    # counts a reopened writer once and drops the count of a failed open.
    ./patches/hermes-lock-guard-count.patch
    # After mcp-lazy (tools/mcp/connection.py): a server that is tried again
    # at a fixed interval instead of being parked.
    ./patches/hermes-mcp-reconnect-interval.patch
    # The answer of a streamed turn, apart from what was said between its tools.
    ./patches/hermes-stream-final-response.patch
    # Leases and the runtime status, rewritten in every turn, without an fsync.
    ./patches/hermes-process-state-no-fsync.patch
    # After the resume patches above (auto_resume.py, resumable.py): a busy
    # credential store never ends a subagent's automatic resume, and handing
    # out a credential neither waits for the store's lock nor writes under it.
    ./patches/hermes-resume-busy-credentials.patch
    # After restart-durability-v2: no hand-over for a confined shell.
    ./patches/hermes-foreground-handover-switch.patch
    # A subagent continued or resumed after its 5 minute prompt cache expired
    # asks for 1 hour from that turn on. Touches prompt_cache_lifecycle/tier.py
    # and two comments (spawn.py, turn_context.py), so after their patches.
    ./patches/hermes-continued-subagent-cache-tier.patch
    # tool_describe and tool_call take the names an Anthropic OAuth prompt
    # shows (chat_history_lookup for session_search). Order-free: touches
    # session_rules/tool_call_entries.py and tools/deferral.py.
    ./patches/hermes-bridge-oauth-wire-names.patch
    # After resume-busy-credentials (resumable.py, spawn.py): a subagent whose
    # run ends as an error because of the shutdown is resumed, too.
    ./patches/hermes-subagent-shutdown-error.patch
    # A session that turns into or out of a cron or subagent session takes
    # its messages out of or into the trigram search index; a row left behind
    # read as "database disk image is malformed".
    ./patches/hermes-trigram-follows-session.patch
    # The dashboard's roster asked for the newest sessions every 5 s, and each
    # answer looked up the newest message of every session.
    ./patches/hermes-dashboard-disk-reads.patch
    # "Disk quota exceeded" names ~/scratch. Order-free: only
    # tools/terminal_hints.py.
    ./patches/hermes-quota-hint.patch
    # After dashboard-disk-reads (recent_page.py): an active chat with many
    # workers no longer makes each roster poll rank every session.
    ./patches/hermes-roster-poll-reads.patch
    # The skill names an Anthropic OAuth prompt lists are names skill_view can
    # load (hermes-agent was listed as claude-code). Upstream's fix, in no
    # release yet. Order-free: only agent/anthropic_adapter.py.
    ./patches/hermes-oauth-skill-wire-name.patch
    # After subagent-shutdown-error (resumable.py): the auto-resume tick no
    # longer opens every profile's store every 15 s while nothing was written.
    ./patches/hermes-auto-resume-idle.patch
    # After restart-durability-v1 (process_registry_restart.py): execute_code's
    # python runs in its own systemd scope, not in the gateway's or the
    # dashboard's cgroup.
    ./patches/hermes-code-kernel-scope.patch
    # After the resume patches (continuation.py, effect_fence.py): a resumed
    # subagent reads which of its calls a restart interrupted, by tool and
    # command, and may make those again that never started.
    ./patches/hermes-interrupted-call-names.patch
    # After roster-count-kept (shown_rows.py), roster-poll-reads
    # (recent_page.py) and auto-resume-idle: a dashboard's start counted its
    # largest chat again (up to 1 GB from disk), and its polls read rows and
    # finished records nobody had touched.
    ./patches/hermes-dashboard-start-reads.patch
    # Passwords in `sshpass -p <pw>`, `curl -u user:<pw>` and their like are
    # masked. Order-free: agent/redact.py, gateway/stream_consumer_redact.py
    # and a file of its own (one of its tests needs interrupted-call-names).
    ./patches/hermes-redact-login-flags.patch
    # After interrupted-call-names (tool_executor.py): a call that a plugin was
    # handling when the tool deadline hit has unknown effects, so a resumed
    # subagent does not make it again.
    ./patches/hermes-plugin-timeout-fenced.patch
    # Opening the session store in the moment its last other connection closes
    # no longer fails. Order-free: _holder.py and _state/dbfile.py.
    ./patches/hermes-state-db-opener-race.patch
    # After plugin-timeout-fenced (terminal_approval_batch.py): several terminal
    # calls with device="agent" in one desktop reply are no longer refused, and
    # a target changed after the consent is.
    ./patches/hermes-terminal-batch-device.patch
    # After restart-durability-v2, handover-settle and output-log changes
    # (process_registry_restart.py): a foreground command whose tee starts late
    # keeps its output and is handed over with its exit status.
    ./patches/hermes-late-tee.patch
    # Tests only: the 0.3 s deadlines of test_tool_dispatch_evidence.py begin
    # when the worker is there.
    ./patches/hermes-dispatch-evidence-test-deadline.patch
    # Tests only: a test's systemd scope probe leaves nothing for the next test,
    # nor do the store readers earlier tests left open. Order-free:
    # tests/conftest.py, test_holder_read_conn_pool.py and a file of its own.
    ./patches/hermes-scope-probe-test-isolation.patch
    # An agent with approvals off is not lent to other machines' group chats,
    # and no gateway opens a listener for them. Order-free:
    # hosted_room_execution_policy.py, room_link_listener.py and
    # session_api_turn.py (check_api_settings).
    ./patches/hermes-room-link-off.patch
    # A scheduled run that a restart ended before the model's first answer gets
    # hermes' own re-runs after 5, 15 and 30 minutes. Made on top of all
    # the patches above; store-contention edits turn_tool_round.py, too.
    ./patches/hermes-cron-lost-before-model.patch
    # After the resume patches (registry.py, spawn.py): the subagent lists and
    # events name the model a child runs on now, a fallback included.
    ./patches/hermes-subagent-live-model.patch
    # One process.kill request does not end a running job, the same again does:
    # a Desktop without desktop-rewind-keeps-jobs.patch sends one for every job
    # of a chat when a message is edited. Order-free.
    ./patches/hermes-job-stop-confirmed.patch
    # After restart-durability-v2, late-tee (process_registry_restart.py) and
    # interrupted-call-names (effect_describe.py): the terminal command an
    # execute_code cell waited for is handed over and named after a restart.
    ./patches/hermes-cell-command-handover.patch
    # After both: /stop in a dashboard chat ends that chat's jobs and
    # subagents, no longer the jobs of every chat.
    ./patches/hermes-stop-own-chat-only.patch
  ];
}
