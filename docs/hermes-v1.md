# hermes-agent v1.0 switch (bookmark `hermes-v1`)

Dave (2026-12-11): "Hermes 1.0 is out. Prepare everything so we can switch the
whole fleet to it including the desktop apps etc. Let me know if there are any
major issues to expect. Make sure to make a ZFS snapshot before switching."

State: PREPARED on bookmark `hermes-v1`, not merged, not deployed. The
restart-durability patch for v1 lives on bookmark `durability-v1` (on top of
this one) and lands together with it.

## What changes

- `hyperhermes/flake.nix`: `hermes-agent` v0.23.0 -> v1.0.2 (750c82d8c6).
- 37 wheel patches ported (table below); 2 dropped. The patched package
  builds; the patch list in `modules/core/package.nix` is in the port's
  commit order (fuzz 0 needs it).
- Desktop app (`hyperhermes/pkgs/hermes-desktop`): `desktop.nix` follows
  upstream's v1.0.2 `nix/desktop.nix` (pnpm build, split electron bundles);
  all 10 desktop patches ported onto the redesigned 1.0 app.
- Config (`modules/core/options.nix`):
  - `dashboard.sessions = "legacy"`: 1.0 would otherwise relay dashboard and
    `hermes serve` chats into the gateway (upstream #163897). Our on-demand
    dashboards, their drain, auto-continue, idle exit and SSO front assume
    in-process chats. Moving to gateway-run chats is a later, separate step.
  - `delegation.auto_resume = true` (upstream's subagent survival, off by
    default). The old keys `delegation.resume_after_restart` and
    `resume_max_attempts` are removed: nothing reads them any more.
  - `security.allow_lazy_installs = false`: 1.0 would install the catalog's
    default plugins (the Hermes Mobile connector) and the plugins of
    platforms that left core into every home at runtime. Agents get only what
    Nix links in.
- infra-space (`modules/nixos/infra-space/hermes.nix`):
  `approvals.{cron,single_query,unattended}_mode = "approve"` for the infra
  agent only (see issue 2), platform/toolset lists re-derived for v1.0.2.
- `modules/core/dashboard-pending.py`: the old `resuming`/`resume_claimed`
  states are gone; it now also counts stopped subagents the dashboard promised
  to resume (`resumable_subagents`).
- Checks: `subagent-shell` removed (upstream fixed it), `openrouter-native`
  updated for moved modules and the newer Sonnet, `resume` rewritten for the
  1.0 resume mechanism.

## Config keys we set that v1.0.2 changed

| key | v1.0.2 | action |
|---|---|---|
| `dashboard.sessions` | new, unset = gateway relay | set `legacy` |
| `delegation.auto_resume` | new, default off | set on |
| `delegation.max_iterations` | subagents have no step cap by default | left unset (Dave: no caps) |
| `delegation.resume_after_restart`, `resume_max_attempts` | ours, read by the old patch only | removed |
| `security.allow_lazy_installs` | now also gates default-plugin installs | set false |
| `approvals.mode = off` (core) | still bypasses every approval layer incl. the new unattended-ship guard | unchanged |
| `approvals.{cron,single_query,unattended}_mode` | now also gate pushes to main | infra agent: approve |
| `telemetry.shared_metrics.offer_version` | still 2 | unchanged |
| `group_sessions_per_user`, `skills.disabled`, `stt.*` | still read | unchanged |
| webhooks `X-Webhook-Signature` | V1 header refused | none of ours send it (grep) |
| platforms dingtalk/feishu/wecom/weixin/qqbot/yuanbao | left core | none in use; kept in infra's toolset caps |
| ByteRover/RetainDB memory | left core | not used |
| CLI `hermes chat -Q -s -t --max-turns --in --query-file --resume` | unchanged | agent jobs keep working |

## Patch triage

Wheel patches (`modules/core/patches`), in port order; desktop patches
(`pkgs/hermes-desktop/patches`) at the end. "tests" = the patch's own tests
plus the upstream suites next to the changed code, compared with bare v1.0.2.

| patch | purpose | status | tests |
|---|---|---|---|
| hermes-gateway-restart-foreign-unit | (unchanged) | rebased: applies unchanged | covered by the hyperhermes checks |
| hermes-hosted-ocr-url | (unchanged) | rebased: applies (offset) | covered by the hyperhermes checks |
| hermes-dashboard-oidc-allowed-groups | (unchanged) | rebased: applies unchanged | covered by the hyperhermes checks |
| hermes-dashboard-resume-after-restart | (unchanged) | rebased: applies (offset) | covered by the hyperhermes checks |
| hermes-openrouter-all-models | (unchanged) | rebased: applies unchanged | covered by the hyperhermes checks |
| hermes-subagent-process-notice-stays-in-child | (unchanged) | rebased: applies unchanged | covered by the hyperhermes checks |
| hermes-memory-background-consolidation | (unchanged) | rebased: applies unchanged | covered by the hyperhermes checks |
| hermes-agent-notify | (unchanged) | rebased: applies (offset) | covered by the hyperhermes checks |
| hermes-chat-upload-1g | (unchanged) | rebased: applies (offset) | covered by the hyperhermes checks |
| hermes-vault-generate-password | create_login: generate, save, fill signup password | rewritten (pinned channel + stamp cleanup of v1.0.2; new-password never keystroked) | tests: 6 passed; vault suite 899 passed (base 893) |
| hermes-vault-payment-consent-needs-card | no card prompt without a card field | rewritten (#126889 closed unmerged; pinned pre-inspection, stamps removed) | tests: 6 passed; vault suite 905 passed |
| hermes-vault-payment-iframe-fill | card fill into Stripe/Braintree/Adyen iframes | rewritten (#136981 open; pinned session, frame stamps cleanup, frame read-back) | tests: 19 passed; vault suite 924 passed |
| hermes-vault-payment-iframe-page-backend | card frames on Camofox, Square/Adyen hosts, grouped redaction | rebased (pinned channel; backend read-back/unstamp) | tests: 33 passed (iframe + page_backend); vault suite 938 passed |
| hermes-vault-fill-isolated-world | secret scripts in isolated world, two-phase writes | rewritten; partly upstream (strict null-proto templates in v1.0.2) | tests: hostile-page 23 passed; vault suite 968 passed |
| hermes-vault-payment-any-site | cards/addresses fill anywhere after per-fill consent | rewritten (CheckedPage/pinned; driven tab wins before unique probe) | tests: consent+origin_guard+iframe+hostile 89 passed; vault suite all pass |
| hermes-vault-broker-client | vault through host broker, agent uid can't read | rewritten (broker snapshot for v1.0.2 fill_context; update_item refused under broker) | tests: 7 passed (unstubbed); vault suite 999 passed |
| hermes-vault-payment-confirm-unanswered | unanswered card consent is not a decline | rebased (upstream 35bb5ddb19 covers unlock/code only) | tests: consent+trusted 53 passed; vault suite 1002 passed (2 = pytest.sh stub, pass unstubbed) |
| hermes-vault-card-fields-generic | generic card fields (any frame, group/text signals), agent field targets | rewritten (per-nonce stamps, pinned, isolated writes; ref mark removed by unstamp) | tests: card_fields_generic 81 passed; vault suite 1083 passed (2 = pytest.sh stub) |
| hermes-vault-redaction-no-oracle | only high-entropy vault values enter the substring scrub (no short-value oracle) | rebased (gate in agent/redact_vault_values.py, v1.0.2 moved the registry; not upstream) | tests: no_oracle + card_fields_generic + hostile 131 passed; vault suite 1110 passed (2 = pytest.sh stub); all 37 vault/redaction test files outside tests/gateway 714 passed |
| hermes-anthropic-env-base-url | stock base_url yields to ANTHROPIC_BASE_URL gateway | rebased; doctor part upstream (757f17f552, b02de3d46d) | tests: 46 passed; neighbours 528 passed, 3 fail = same on bare v1.0.2 (test_anthropic_discovery_headers) |
| hermes-vision-every-model | aux.vision describes only for blind mains; per-model check_fn cache | rebased (not upstream; #158499 is Nous lookup only) | tests: 114 passed (image_routing+registry); neighbours: 6 fail = same on bare v1.0.2 |
| hermes-openrouter-exclude-native | keep OpenRouter off natively-served vendors' models | rebased (delegate -> agent/subagents/*) | tests: offline check all passed (ported copy ~/.hermes-v1/w-prov-checks: import path + sonnet-latest -> claude-sonnet-5-5); neighbours 810+203 passed, only pre-existing base failure |
| hermes-openrouter-no-batch | never offer/use OpenRouter :batch ids for chat | rebased (clean) | tests: offline checks openrouter-no-batch/-native/-catalog all passed; neighbours 418 passed (= base) |
| hermes-aux-anthropic-env-gateway | aux accepts ANTHROPIC_BASE_URL gateway as explicit base_url | rebased | tests: 3 new + 266 aux neighbours passed (= base); compaction VM check not run here |
| hermes-gateway-no-home-shutdown-broadcast | no "shutting down" ping to idle home channels | rewritten (1 call removed; upstream still broadcasts on plain stops, only mutes loops/takeovers/drain marker) | 74 passed (4 gateway test files incl. our negated ones) |
| hermes-gateway-managed-unit-only | only the agent unit starts its gateway | rebased (upstream discovery still knows only hermes-gateway*.service) | checks/managed-unit script: all passed; upstream runtime tests 43/43 (umask 077) |
| hermes-no-sudo-prompt | HERMES_SUDO_PROMPT=0: never a sudo card | rewritten (code moved to terminal_backends/sudo.py, bots/desktop/install.py; still needed: #154649 askpass still prompts) | own 4 tests pass; upstream sudo tests: same 10 env failures as bare v1.0.2 |
| hermes-dashboard-messages-etag | messages page ETag/304 | rewritten, much smaller: reuses upstream #165247 list-route helper (lists only upstream) | own 8 tests pass |
| hermes-mcp-lazy-absent-ttl | lazy MCP servers stay lazy (absent ttlMs) | rebased (code moved to tools/mcp/connection.py), still needed | 3 passed |
| hermes-dashboard-idle-exit | on-demand dashboards exit when idle | rebased (+ fixed moved import tools.process_registry -> terminal_backends.process_registry, else probe fails -> never exits) | 9 passed |
| hermes-web-extract-country | web_extract country= (residential exit) | rebased (merged with upstream website-policy block; RPC args only when set) | upstream web/code_execution tests: same 1 env failure as bare; checks/web-extract runs in nix |
| hermes-subagents-resume-after-restart | restart-killed subagents continue; dashboard runs auto_resume too | rewritten (upstream delegation.auto_resume #154163 #154353 #164016 covers it; kept: legacy-dashboard scheduler) | tests: 5 new + 179 upstream auto_resume/resumable/continue/ledger passed |
| hermes-busy-message-yields-command | user message backgrounds running command, never kills | rebased (tools/interrupt.py -> tools/context.py; gateway _busy_interrupt_text) | tests: 4+2 passed; neighbours 237 passed / 7 failed, the same 7 fail on bare v1.0.2 |
| hermes-delegate-reject-at-capacity | full background pool rejects at once, never inline | rewritten (agent/subagents/batch.py; _RESUME_META dropped; inline note renamed not_accepted; auto_resume detached_only keeps transient 'capacity' refusal) | tests: 11 passed; agent/subagents 344 passed / 4 failed, same 4 as base |
| hermes-delegate-collapse-duplicate-tasks | collapse repeated delegate_task entries, drop empty strays | rebased (agent/subagents/spawn.py; runs before refuse_waiting_duplicates; resume skip dropped) | tests: 30 passed + 106 related passed |
| hermes-subagents-resume-every-turn | steers kept for waiting child; no duplicate re-dispatch | rewritten, partly upstream (auto_resume resumes independent of turns, refuses waiting-goal duplicates, lists waiting children); kept: steer stored for a waiting child and given on resume, duplicate refusal also vs a child running again after resume, task force:true | tests: 4 new + 219 + 270 related pa |
| hermes-background-jobs-survive-restart | background jobs survive restart, losses reported | superseded by hermes-restart-durability-v1.patch (durability agent) | not ported here |
| hermes-subagent-own-shell | child shell exports don't leak to parent/siblings | dropped (upstream 71df1d5878 "fix(terminal): keep a delegated child's shell exports out of its parent", #84536) | bare v1.0.2 passes the check's scenario; checks/subagent-shell must drop release_child_env/_CHILD_ENV_MARK |
| hermes-resume-long-sessions | deferred backend resumes, retries, resume-miss monitor | rebased; subagent misses rewritten onto upstream resumable_subagents (scheduler=dashboard waiting >10 min or gave up) | tests: 4 new + 131 tui_gateway resume/auto_continue passed |
| desktop-model-row-full-name | model name wraps, price on second line | rewritten (onto #163623/#163445 row layout) | full-name + model-catalog-menu.test.tsx: 52 passed |
| desktop-session-deeplink | hermes://session/<id> deep link opens that chat | rebased | none (main.ts one-hunk; typecheck in nix build) |
| desktop-oauth-first-login | picking unsigned OAuth gateway runs interactive sign-in | rebased | connections-oauth-first-login.test.ts: 5 passed |
| desktop-links-external | web links open only in system browser, on click | rewritten (openExternal permission deny dropped: upstream cd3cb53ca3) | preview-links-external 8 passed; electron preview-guest-links-external 3 passed |
| desktop-thread-reading-anchor | scrolled-up reader keeps place; PageUp from composer | rewritten (stable row keys dropped: upstream 0ad094f8cd TranscriptRowKeys) | reading-anchor + find-in-page-reapply 51 passed; thread/ scroll/ composer/ find suites 595 passed |
| desktop-gzip-json | REST client requests and decodes gzip JSON | rebased | electron api-transport-gzip + api-transport 35 passed |
| desktop-messages-revalidate | ETag/If-None-Match revalidation of JSON GETs | rebased | electron json-revalidation + gzip + transport 45 passed; oauth/connection suites 154 = base |
| desktop-chat-upload-1g | stream attachments to dashboard upload route, 1 GiB | rebased (OAuth bearer multipart hunk dropped: upstream backend-json-fetch.ts) | no own tests; upload/transport suites: only the 4 upstream 16 MiB-cap asserts differ from base |
| desktop-messaging-auto-open | open platform sections when scope has no recents | rebased (classic only; redesign merges messaging rows into agent lists) | messaging-auto-open + layout/sidebar store suites 85 passed |
| desktop-streaming-heat | stream commits 10/s, no glow, unfocused loops sleep | rebased | renderer-loop-pause + delta-flush + stream-flush 9 passed |

## Major issues to expect (ranked)

1. **One-way state migration, everyone at once.** The first start of 1.0.2
   migrates every agent's state.db from schema 32 to 35 (measured: the largest,
   davhau-bot, 129 MB / 38k messages, in 2.1 s, integrity ok, counts
   unchanged). A 0.23 hermes on a 35 db refuses session deletes ("Downgrading
   is unsupported"). Rollback = revert + file-level restore from the ZFS
   snapshot (switch plan), losing whatever happened in between. All 24 som
   agents share one package, so other owners' agents switch in the same
   deploy.
2. **"Unattended turns cannot ship code" does NOT break our jobs, and does
   not protect other owners' agents either.** Measured on the smoke gateway:
   the fleet's core `approvals.mode = off` returns before the new guard, so
   cron jobs and `hermes chat -Q` jobs push to main as before. With
   `mode: smart` + `cron_mode: deny`, a cron push to main is refused
   ("BLOCKED: Command writes to a remote repository (git push to main/master
   ...)"). A systemd-started `hermes chat -Q` (our agent-job.nix) counts as
   person-asked and pushes even under `single_query_mode: deny`. The guard
   also does not see `jj git push -b main` (it only parses git/gh). For
   infra the override is explicit anyway (`approvals.*_mode = approve`). If
   Dave wants the guard for OTHER owners' agents, that means leaving
   `approvals.mode = off` for them: a separate decision (it would also start
   prompting/denying other dangerous commands they run today).
3. **Dashboard chats stay "legacy".** 1.0 moves Desktop/Web chats into the
   gateway by default; we pin `dashboard.sessions: legacy` because the
   on-demand dashboards, their restart drain/auto-continue, idle exit and
   SSO assume in-process chats. Upstream's subagent auto-resume only runs in
   the gateway, so our rewritten resume patch adds a dashboard scheduler
   (smoke-tested: a dashboard restart mid-subagent continued the child on
   the patched build; on bare 1.0.2 the child was lost). Moving to
   gateway-run chats later removes that patch.
4. **Restart durability depends on `durability-v1`.** 1.0's gateway
   shutdown kills every background process, gives a subagent up after its
   second restart, and never continues a chat turn a restart cut short.
   `durability-v1` (on top of this branch, one patch
   `hermes-restart-durability-v1.patch` + config) restores and extends what
   0.23 had: background jobs survive, resumed subagents survive any number of
   restarts while they progress, an interrupted chat turn continues once, a
   one-shot client exits 75 on a gateway drop and agent jobs retry/follow.
   This covers the dashboards too: with `dashboard.sessions: legacy` a
   Desktop/Web chat's background job runs in the dashboard process, which
   v1 never made restart-safe (only the supervised gateway); the
   durability patch makes such a dashboard a restart-safe host (own
   scope and `processes-dashboard.json`, re-adopted at its next start, the
   chat reopened for the completion notice).
   Restart-safe background jobs (gateway and dashboard alike) run in a
   scope WITHOUT a MemoryMax, as on 0.23: upstream v1 caps every worker
   scope at min(the service's cgroup limit, RAM/2, 4 GiB), which would
   OOM-kill the large builds and test runs these jobs exist for; the
   agent user's own slice (`user@<uid>.service`) still bounds them. Setting
   `TERMINAL_LOCAL_MEMORY_MAX_MB` in an agent's environment gives them
   exactly that cap. Other (non restart-safe) workers keep upstream's cap.
   Switch both together, or long background jobs die at the switch and at
   every later restart. The gateway's TimeoutStopSec grows to 180 s (90 s
   drain): a som deploy waits longer for busy agents.
5. **Desktop app is the redesigned 1.0 app.** New layout, nav rail, Inbox
   (the classic layout is a switch away). All 10 of our desktop patches are
   ported (none upstream), the app builds and its patch tests pass. Probed
   headless with the files our launcher writes (connections.py; token auth
   instead of OIDC): chat through the app works 1.0 app -> 1.0 dashboard,
   1.0 app -> 0.23 dashboard (the laptop-before-som window) and 0.23 app ->
   1.0 dashboard. Found and fixed: the 1.0 app imports
   `~/.config/Hermes/connections.json` only ONCE into
   `~/.hermes/gateway-connections.json` and reads only that afterwards, so
   agents added to or removed from the Nix list after the first launch never
   reached the app; connections.py now merges the managed entries into that
   store too (under the app's own lock). Not a clash, but visible: both 0.23
   and 1.0 apps start a local `hermes gateway run` in the laptop user's own
   `~/.hermes` for the "This device" entry (the roster dials it); it is the
   laptop's, separate from som's agents, and was already there on 0.23. Not
   exercised: a live OIDC sign-in in Dave's own app.
6. **Other owners notice**: renamed slash commands (`/reload mcp`,
   `/reload skills`, `/loop` instead of `/heartbeat`), no subagent step cap,
   cron jobs created from Desktop/Web chats deliver to the Inbox, Telegram
   long replies as a `.md` file. Their cron jobs (38 jobs across 8 agents,
   copies tested) load unchanged.
7. **Third-party apps**: hermes-one (fathah/hermes-desktop 0.7.8) and the
   phone apps (Hermes Mobile v3.5.3, Hermes Relay android-v1.19.0) are not
   hermes builds; they talk to the dashboards over HTTP. Hermes Mobile v4.6.0
   "handles canonical hermes 1.0 approval events": with `approvals.mode =
   off` our agents send no approval events, so v3.5.3 keeps working; bump
   separately. t3code drives omp, not hermes: unaffected.
8. **Unattended agent jobs and the time of day (test artifact, not 1.0).**
   The infra-space check's cve-watch subtest timed out on 1.0 (180 s vs
   45 s): the VM runs on the host clock, and that run hit the 20 minutes
   before the nixpkgs-bump timer, where agent-job.nix deliberately waits
   for the bump. A 1.0 `hermes chat -Q` job against a throwaway gateway
   takes 13 s. The test now holds the bump timer for that subtest.
9. **No runtime plugin installs.** 1.0 would install the catalog's default
   plugins (the Hermes Mobile connector) into every home on start; we set
   `security.allow_lazy_installs = false`. Nothing we run uses the six
   messaging platforms or the two memory providers that left core; webhook
   senders with the old `X-Webhook-Signature`: none of ours.

## Switch plan

Exact runbook, run from the infra agent (infra-space on som). Every step is
gated: a step that does not show the expected result stops the switch.
Bookmarks: `hermes-v1` (the port) with `durability-v1` on top, both rebased
onto main bde68798 (2026-12-12 11:55).

What runs where (measured 2026-12-12):

| machine | hermes state that migrates | on ZFS |
|---|---|---|
| som | every agent `/var/lib/hermes/<agent>` (25), containers `/var/lib/nixos-containers/*` (infra-space, hermes-voice, slots' agents), `/var/lib/hermes-desktop-spaces`, homes, slots | yes (`zroot`) |
| amy | desktop app (`/home/grmpf/.config/Hermes`, `/home/grmpf/.hermes` "This device" gateway); containers infra-space, hermes-infra, hermes-voice, geninf-space under `/var/lib/containers` | yes (`zroot`) |
| vit | desktop app of user `v` (`/home/v/.config/Hermes`, `~/.hermes`), `/var/lib/hermes` (41 MB) | no (ext4 on LUKS): copy aside |
| nas | container `roman` (container slot); no hermes of its own | yes (`rpool`, not the state's dataset) |
| joy | desktop app (offline at prep time) | check first |

### 0. Hold the timers (before anything lands)

The nightly `auto-deploy` (04:30 +07, `Persistent=true`: it catches up a
missed run) deploys main@origin to EVERY machine incl. som: once step 1
lands it would switch som before the snapshot. `inputs-bump` (Thu ~03:44 +07)
could move hermes-agent in parallel. Both timers exist only in som's
infra-space (amy's infra-space has them inactive). Run inside infra-space
on som (the infra agent's own container; as root via ssh from anywhere):

    ssh som.d nixos-container run infra-space -- systemctl stop auto-deploy.timer inputs-bump.timer
    ssh som.d nixos-container run infra-space -- systemctl is-active auto-deploy.timer inputs-bump.timer   # inactive inactive

Also make sure no agent job is running that may deploy or merge (they
all wait for the deploy lock, but a nixpkgs bump landing between step 1
and step 5 would ride along in the som deploy):

    ssh som.d nixos-container run infra-space -- systemctl list-units --no-legend --state=active 'nixpkgs-bump.service' 'inputs-bump.service' 'auto-deploy.service' 'cve-watch.service' 'security-audit.service' 'job-doctor.service'   # empty

The nixpkgs bump runs 01:37 +07 (up to 16 h): start the switch outside it,
or also stop `nixpkgs-bump.timer` for the day.

### 1. Land on main (one merge, one deploy for both)

From a fresh workspace on main (never the main checkout):

    cd /home/infra/hyperconfig && jj git fetch
    jj log -r 'main@origin..durability-v1' --no-graph -T 'commit_id.short() ++ " " ++ description.first_line() ++ "\n"'   # exactly 2: hermes-v1, durability-v1
    # main moved since 2026-12-12? rebase first, re-run repo-map + hygiene + the
    # checks of anything that touched hyperhermes/, infra-space/, spaces/:
    jj rebase -b durability-v1 -d main@origin
    jj bookmark set main -r durability-v1 && jj git push -b main

Check: `git -C /home/infra/hyperconfig log --oneline -3 origin/main` shows
the two commits on top.

### 2. ZFS snapshots of the laptops, then deploy them (amy, then joy)

    D=$(date +%Y%m%d-%H%M); echo $D    # keep it: every rollback command needs it
    ssh amy.d zfs snapshot -r zroot/root@pre-hermes-v1-$D
    ssh amy.d zfs list -H -t snapshot -o name | grep -c pre-hermes-v1-$D   # 10 (2026-12-12): zroot/root + 9 children (nix, nobackup/*)

(`-r` is right on amy: its pool is 35 % used; the root holds the app, the
`.hermes` gateway and the containers' state.) joy (only when online and
on an unmetered link; skip otherwise, it catches up at its next deploy):

    ssh -o ConnectTimeout=10 joy.d bash -c "'findmnt -no FSTYPE /; zfs list -H -o name 2>/dev/null | head -3'"
    # zfs: ssh joy.d zfs snapshot -r <root dataset>@pre-hermes-v1-$D
    # else: ssh joy.d bash -c "'tar -C /home -czf /root/pre-hermes-v1-$D.tgz --ignore-failed-read joy/.config/Hermes joy/.hermes'"

vit (ext4, no snapshots; 45 MB of hermes state):

    ssh vit.d bash -c "'tar -czf /root/pre-hermes-v1-$D.tgz --ignore-failed-read /var/lib/hermes /home/v/.config/Hermes /home/v/.hermes && ls -la /root/pre-hermes-v1-$D.tgz'"

Deploy (the fleet's script; it builds main, one log per machine). First a
dry run of every machine: main also carries a nixpkgs bump, so a server
whose kernel changed gets a reboot instead of a live switch (som too:
scheduled on som, 180 s after its status line); know that before step 4:

    S=/var/lib/hermes/infra/home/skills/infra-space/fleet-change-delegation/scripts/deploy-parallel.sh
    DEPLOY_DRY_RUN=1 bash $S $TMPDIR/deploy-hv1-dry amy joy vit nas som   # background + notify
    cat $TMPDIR/deploy-hv1-dry/status   # "<m> decide: ..." (live switch / reboot / restart-pending)

    bash $S $TMPDIR/deploy-hv1-laptops amy joy      # background + notify
    cat $TMPDIR/deploy-hv1-laptops/status           # amy exit=0 (joy exit=0 or offline)

Verify on amy (Dave's entry points): the Hermes desktop app opens, shows
the redesigned 1.0 layout, lists som's agents and sends one message to an
agent on som (still 0.23 until step 4: 1.0 app -> 0.23 dashboard was probed
OK, issue 5); `ssh amy.d systemctl --failed` has no new hermes unit. If
the app misbehaves against 0.23, go straight to step 4.

### 3. vit, nas (and the rest of main's machines)

    bash $S $TMPDIR/deploy-hv1-servers vit nas bam edi sgp    # background + notify
    cat $TMPDIR/deploy-hv1-servers/status   # every line exit=0 / REBOOTED; REBOOT-FAILED stops here

nas: no hermes of its own; the `roman` container slot gets the new
package at its next start. vit: hermes-infra/hermes-voice containers and
the desktop app; `ssh vit.d systemctl --failed`.

### 4. som (last, alone): snapshot, then deploy

Pool check (2026-12-12 11:20: `zroot` 1.81T, 260G free, 85 %; `zroot/root` 173G
available). Abort if `zroot/root` has under 100G available.

    ssh som.d zfs list -H -o avail zroot/root

Snapshot by name, not `-r zroot/root` (that would pin `zroot/root/nix` and
the `nobackup/*` scratch, 413G of churn, on an 85 % pool):

    ssh som.d bash -c "'zfs snapshot zroot/root@pre-hermes-v1-$D zroot/root/nobackup/spaces/geninf-space@pre-hermes-v1-$D && zfs snapshot -r zroot/root/home@pre-hermes-v1-$D && zfs snapshot -r zroot/root/slots@pre-hermes-v1-$D'"
    ssh som.d zfs list -H -t snapshot -o name | grep -c pre-hermes-v1-$D   # 2 + homes + slots (2026-12-12: 2 + 28 + 8 = 38: home and slots parents included)

Datasets covered: `zroot/root` (every `/var/lib/hermes/<agent>`, the
containers under `/var/lib/nixos-containers/*` incl. infra-space and
hermes-voice, `/var/lib/hermes-desktop-spaces`), `zroot/root/home` + its 27
user homes, `zroot/root/slots` + its 7 slots,
`zroot/root/nobackup/spaces/geninf-space`. Not: `zroot/root/nix`,
`zroot/root/nobackup/{scratch,slots,bigfiles,temp,tmp}` (scratch only).

Then deploy som alone (it restarts every agent, the spaces' hermes, the
voice container and infra-space itself, so the deploying session dies
with it; the script writes som's status first):

    bash $S $TMPDIR/deploy-hv1-som som     # background + notify; read status after the restart

Verify after som is back (the infra agent's new session):

    ssh som.d bash -c "'systemctl --failed --no-legend; systemctl list-units --no-legend \"hermes-agent-*.service\" | grep -vc running'"   # no new failures; 0 not running
    ssh som.d bash -s <<'EOF'
    for f in /var/lib/hermes/*/state/.hermes/state.db; do
      python3 -c 'import sqlite3,sys; print(sys.argv[1], sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True).execute("select max(version) from schema_version").fetchone()[0])' "$f"
    done
    EOF
    # 35 for every agent that started (32 = not migrated yet)

Then, through the entry points owners use: one Telegram/Zulip message to an
agent, one dashboard chat in the desktop app on amy (1.0 -> 1.0), one
spoken request through the Voice PE (voice-gateway -> hermes-voice), and
one `hermes chat -Q` agent-job run inside infra-space (e.g. start
`job-doctor.service` by hand; it must finish `Result=success`).

### 5. Release the timers

A som switch re-arms timers: re-check, then start them only now.

    ssh som.d nixos-container run infra-space -- systemctl start auto-deploy.timer inputs-bump.timer
    ssh som.d nixos-container run infra-space -- systemctl is-active auto-deploy.timer inputs-bump.timer   # active active

Keep the snapshots a week, then (same `$D`):

    ssh som.d bash -c "'zfs list -H -t snapshot -o name | grep @pre-hermes-v1-$D | xargs -rn1 zfs destroy'"
    ssh amy.d bash -c "'zfs list -H -t snapshot -o name | grep @pre-hermes-v1-$D | xargs -rn1 zfs destroy'"
    ssh vit.d rm -f /root/pre-hermes-v1-$D.tgz

### Rollback

The state.db migration (schema 32 -> 35) is one-way in practice: a 0.23
hermes reading a 35 db refuses session deletes ("state.db was upgraded by a
newer Hermes ... Downgrading is unsupported"). So a rollback is code AND
state, in this order: never start 0.23 on migrated databases, and stop
every writer before restoring.

1. Hold the timers again (step 0). On som stop every writer (agent and
   dashboard units, the dashboards' forward sockets and pending units, which
   would start a dashboard again, each agent's background job scopes) and
   restore file-level from the snapshot. Never `zfs rollback zroot/root`:
   that rolls back the whole OS root, every other service's data and the
   nix db with it.

       ssh som.d bash -s <<'EOF'
       S=pre-hermes-v1-<D>
       systemctl stop 'hermes-*-fwd-*.socket' \
         'hermes-dashboard-pending-*.service' 'hermes-dashboard-*.service' 'hermes-agent-*.service'
       for a in /var/lib/hermes/*/; do
         u=$(stat -c %U "$a")
         systemctl --user -M "$u@" stop 'hermes-worker-*.scope' 'hermes-bg-*.scope' 2>/dev/null || true
         rsync -aHAX --delete /.zfs/snapshot/$S${a%/}/ ${a%/}/
       done
       for c in hermes-voice; do   # + any space/slot container whose hermes state must go back
         nixos-container stop $c
         rsync -aHAX --delete /.zfs/snapshot/$S/var/lib/nixos-containers/$c/ /var/lib/nixos-containers/$c/
       done
       EOF

   infra-space itself: restore its `/var/lib/hermes` the same way from a
   session outside it (`ssh som.d` from amy), container stopped. Homes and
   slots have their own datasets: `zfs rollback
   zroot/root/home/<user>@$S` only if that home holds hermes state that
   must go back (it also drops the owner's other changes since: ask them).
2. Revert on main (`jj revert -r <durability-v1 commit> -r <hermes-v1
   commit>` from a workspace on main, push), then deploy som with
   `deploy-parallel.sh ... som`: it starts 0.23 on the restored schema-32
   databases; start the stopped containers. Laptops: restore first
   (amy: stop the app, `rsync -aHAX --delete
   /.zfs/snapshot/pre-hermes-v1-<D>/home/grmpf/.hermes/ /home/grmpf/.hermes/`
   and the same for `.config/Hermes`; vit: untar
   `/root/pre-hermes-v1-<D>.tgz` with the app stopped), then deploy the
   revert to them.
3. Anything between switch and rollback (new chats, cron runs) is lost from
   the restored homes; export it first if it matters (`hermes sessions
   export`). Release the timers (step 5).

### Expected downtime

One restart per agent (gateway ~10 s to accept again; the first start
migrates state.db: measured below; dashboards are on-demand). infra-space:
one restart of the parent's own session. The voice agent: one restart of the
hermes-voice container (a spoken request in that window fails once).

### What agent owners will notice

- Slash commands renamed: `/reload-mcp` -> `/reload mcp`, `/reload-skills` ->
  `/reload skills`; `/heartbeat` folded into `/loop`; old names answer with
  the new spelling.
- Subagents have no step cap any more (was 250) and a background subagent a
  restart stopped continues by itself (auto_resume).
- Scheduled jobs created from a Desktop/Web chat now deliver to the new
  Inbox instead of posting into that chat.
- The redesigned Desktop app (new layout, nav rail, Inbox; the classic
  layout is a switch away) for those who use it; Desktop no longer bundles
  Chromium (the browser tool fetches it on first use; ours come from Nix).
- Pushes to main/merges/releases from their cron jobs keep working: the
  fleet's `approvals.mode = off` bypasses the new guard (see issue 2).
- Telegram: long replies (>8 messages) now arrive as one `.md` file.

## Status

| step | state |
|---|---|
| bump + patch port | done |
| config migration | done |
| packages build (agent, desktop) | see Test evidence |
| som / amy / joy toplevels | see Test evidence |
| hyperhermes + fleet checks | see Test evidence |
| smoke gateway on som | done (bare + patched) |
| independent review | joint review (hermes-v1 + durability-v1): request-changes; majors fixed (dashboard background jobs on durability-v1; auto-deploy hold, rollback order, snapshot scope here), minors listed under "Known minor issues"; delta review of the dashboard-host fix: request-changes (1 major, 1 medium, 3 minor), all fixed; its re-review: approve, its minors fixed (reconcile race, wait released at hand-over, gateway signal test, dashboard host requires a user systemd), two latent nits listed below |
| switch | waits for Dave's go |

## Known minor issues (joint review, not blocking)

- (delta re-review, latent) A host that set the restart-safe shutdown flag
  but then kept running would leave jobs ending afterwards unreported until
  its next restart; every current SIGTERM/SIGINT path exits.
- (delta re-review) A restart-safe job's completion queued in memory just
  before the stop, whose chat is not open, dies with the process (its
  result stays in `logs/process-results`); pre-existing upstream gap.

- agent-job follower still infers "continue picked up / done" from message
  rows: a continue silent in one long tool call for > 90 s can get a second
  resume (a steer under busy_input_mode=steer, not a second turn).
- The restart note ("Subagents you had dispatched were stopped with you")
  is added to every continue while nested records are resumable, whatever
  stopped the run; a job an earlier run's close killed can be listed
  "KILLED by the restart".
- Every agent logs a false "Stale systemd unit detected (TimeoutStopSec=90s)"
  at start (upstream asks the user manager first).
- container@infra-space / hermes-voice keep the 90 s default stop timeout,
  shorter than the guest gateway's drain (up to 150 s): a container restart
  SIGKILLs a draining gateway (its turns come back via the crash path).
- "Hermes continues it once it is back" notices are sent even when no
  continue will happen (claim spent, no adapter).
- connections.py does not re-check its lock ownership right before writing
  the app's store (only a writer stalled > 10 s could overwrite a newer app
  save).

## Test evidence

All runs on som (one build/VM test at a time, vm-gate), on the trees of the
commits named; logs under `~infra/.hermes-v1/logs/`. A check counts as
passed only when its log's last line is `exit=0` (the earlier summary files
recorded the exit status of `date`, not of the build; corrected).

| what | result (log, last line) |
|---|---|
| hermes-agent package, 37 patches (+ durability patch on durability-v1) | builds; durability patch applies with `-F0` on the 37 |
| hermes-desktop package, 10 patches, vitest in checkPhase | builds |
| som, amy, joy toplevels | build |
| hyperhermes checks, full run (37 + fleet checks; `checks.log`) | failures root-caused below; all others pass |
| agent-notify | REGRESSION in our patch (v1 store API: `db.sessions.get`, `db.lineage.tip`): fixed; `rerun3/agent-notify.log` exit=0 |
| compaction | REGRESSION (v1 per-model 429 cooldown + our aux patch blamed the main model): fixed in `hermes-aux-anthropic-env-gateway.patch` (+ unit test); the check also resets the Anthropic credential pool between its statuses; `rerun3/compaction.log` exit=0 (05:36) |
| resume | two REGRESSIONS in `hermes-subagents-resume-after-restart.patch`: (1) the dashboard's SIGTERM exited before interrupted units finalized (child reported "outcome unknown"): stop_for_shutdown waits <= 8 s; (2) that wait let a mixed unit (one child done, one waiting to resume) finalize in the exiting process, whose live poller claimed the result and started a turn the exit killed: the result then never reached the parent (claim held). Units finishing during the shutdown now go to the durable ledger only; the next start delivers them. +3 unit tests; `rerun3/resume.log` exit=0 (05:55) |
| browser | test: `tools.approval_prompt` moved to `approval.prompt`; and a PORT REGRESSION in `hermes-vault-card-fields-generic.patch`: v1's consent pre-inspection cleanup removed the Camofox vault-mark of a snapshot ref the agent named, so the fill found nothing (`@e1` -> not_found); the pre-inspection now keeps the mark (+ unit test, fails without); `rerun3/browser.log` exit=0 (06:02) |
| vault-request, stt | imports moved in v1 (`tools.interrupt`, stt module): fixed in patch / check, pass (`checks2.log`) |
| public | test: v1 sends strong ETags (weak only on gzip); compare weakly; `rerun3/public.log` exit=0 |
| core | test: the rewritten resume fake LLM lost the BG scenarios core uses; re-added; `rerun3/core.log` exit=0 |
| mcp-lazy, messages-etag, vault-payment-frames | test infra: now run in upstream's tests/ tree with the patches' test hunks (`checks/patch-tests.nix`); pass |
| infra-space (cve-watch subtest) | test artifact (host clock vs nixpkgs-bump timer, issue 8) plus a follower bug (it waited 120 s for a gateway continue without a restart; fixed on durability-v1). Results: see the durability-v1 rows |
| restart-durability-tests (durability-v1 unit tests) | `rerun4/restart-durability-tests.log` exit=0 (on 9041d87e) |
| restart-durability container check (durability-v1, cases a-d) | `rerun4/restart-durability.log` exit=0 (on 9041d87e) |
| smoke gateway on som (bare + patched 1.0.2) | state.db 32->35 (davhau-bot copy 129 MB in 2.1 s, counts unchanged), chat, cron, dashboard WS, 38 cron jobs of 8 agents load, dashboard subagent auto-resume |
| desktop app probes (headless, real app, throwaway dashboards) | chat OK: 1.0->1.0, 1.0 app->0.23 dashboard, 0.23 app->1.0 dashboard (issue 5) |

durability-v1 re-runs (`logs/rerun5/`, on the durability-v1 tree after the
joint review's dashboard background-job fix; summary lines carry each log's
last line):

| check | result |
|---|---|
| restart-durability-tests (patch unit tests incl. the dashboard host) | `rerun5/restart-durability-tests.log` exit=0 (06:18) |
| resume (incl. the re-added dashboard background-job subtest) | `rerun5/resume.log` exit=0 (06:49; the job ran in `hermes-worker-*.scope` under the user manager, outlived the dashboard restart, was re-adopted and its one completion notice reached the reopened chat) |
| infra-space (incl. cve-watch, follower fix) | `rerun5/infra-space.log` exit=0 (07:00; the first run failed on the guest-switch subtest: v1 `hermes sessions list` hides `-Q` sessions without `--all`, test fixed; cve-watch passed) |
| restart-durability (container, cases a-d) | `rerun5/restart-durability.log` exit=0 (06:42) |

durability-v1 re-runs after the delta review of the dashboard host
(`logs/rerun6/` on patch b4a0a5fd; `logs/rerun7/` on the final patch after the re-review's minors; fixes: re-adopted jobs that already ended reopen their chat,
hand-over of jobs ending during a shutdown, no MemoryMax for restart-safe jobs,
per-home checkpoints; +6 unit tests, dashboard-pending stale-guard test):

| check | result |
|---|---|
| restart-durability-tests (incl. test_restart_safe_dashboard_handover.py, dashboard-pending guard) | `rerun6/restart-durability-tests.log` exit=0 (08:51) |
| restart-durability (container, cases a-d) | `rerun6/restart-durability.log` exit=0 (08:57) |
| resume (incl. the dashboard background-job subtest) | `rerun6/resume.log` exit=0 (09:07) |
| restart-durability-tests, final patch | `rerun7/restart-durability-tests.log` exit=0 (09:55, "27 passed, 1 warning in 19.16s") |
| restart-durability, final patch | `rerun7/restart-durability.log` exit=0 (10:03, "test script finished in 204.19s") |
| resume, final patch (incl. the dashboard background-job subtest) | `rerun7/resume.log` exit=0 (10:19, "test script finished in 457.39s"; re-run after a host restart killed the first attempt) |

After the rebase onto main (2026-12-12; `logs/rebase/` on 70eb9050 =
main f3fddca7 + both commits, `logs/rebase2/` on main 21ffa851 + both
commits). A log whose only line before `exit=0` is the dirty-tree warning
built nothing: that output was already in the store, i.e. main changed none
of its inputs and the earlier pass stands.

| check | result (log, last line) |
|---|---|
| patches vs pinned source (x6p1jpwx) | 38 wheel patches `-F0` apply; 10 desktop patches applied in order with `-F0`: 0 fuzz, 0 offsets |
| hermes-agent, hermes-desktop | `rebase/` and `rebase2/` exit=0 |
| hygiene, repo-map | exit=0 ("hygiene: ok (1 known violations in the baseline)", "repo-map: up to date") |
| amy, joy, vit, nas, som toplevels | `rebase/` exit=0 each (som via vm-gate, alone) |
| restart-durability-tests, resume, restart-durability | `rebase/` exit=0 (unchanged derivations, rerun7 pass stands) |
| spaces (main changed it: afk/omp durability) | `rebase/spaces.log` exit=0 ("test script finished in 397.05s") |
| core | `rebase/core.log` exit=0 ("test script finished in 834.18s") |
| hermes-wheel-libs | `rebase/` exit=0 |
| infra-space | `rebase/infra-space.log` exit=1: memberB's backdoor shell went away 92 s in, during boot, before any subtest (BrokenPipe in `wait_for_unit`; no OOM on som); a VM flake. Re-run: see `rebase2/infra-space.log` |
| on main 21ffa851 (`rebase2/`): hygiene, repo-map, hermes-agent, hermes-desktop | exit=0 each |
| infra-space, re-run on 21ffa851 | `rebase2/infra-space.log` exit=0 (11:49) |
| amy, joy, vit, nas, som toplevels on 21ffa851 | `rebase2/` exit=0 each (11:49-11:52) |
| rebased onto main bde68798 (voice-sophon/default.nix only, som): hygiene, repo-map, som toplevel (`rebase3/`) | exit=0 each (11:52-11:54) |
