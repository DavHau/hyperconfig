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

### Order

Hold the nightly `auto-deploy` (04:30 +07 daily, with catch-up: it deploys
main@origin to EVERY machine incl. som, so once step 1 lands it would switch
som hours before the snapshot, without Dave's go) and the weekly
`inputs-bump` (it must not move hermes-agent in parallel; Thursdays ~03:43
+07) until the switch is done. Both timers run inside the infra-space
container on som. From infra-space, BEFORE step 1:
`systemctl stop auto-deploy.timer inputs-bump.timer`; check both are
inactive (`systemctl is-active auto-deploy.timer inputs-bump.timer`) after
every som deploy (a som switch re-arms them) and stop them again;
`systemctl start auto-deploy.timer inputs-bump.timer` only after step 4.
Alternatively take the som snapshot before landing. The nightly nixpkgs bump does not touch the hermes-agent input. All som agents share one package and one deploy,
so "batches" on som are not possible from config without a per-agent package
pin; the order below is by machine.

1. Land `hermes-v1` + `durability-v1` on main (one deploy for both: one
   restart of everyone's agents, not two).
2. Laptops first (amy, then joy when online and on an unmetered link): the
   desktop apps only; they talk to som's dashboards, which still run 0.23
   until step 4 (1.0 app -> 0.23 dashboard chat was probed OK; check on amy
   right after the switch; if it misbehaves, step 4 follows at once).
3. vit, nas, other machines: nothing hermes-specific changes there beyond
   the shared modules (vit: hermes-microvm off; nas: container slots).
4. som last, in its own run (it restarts every agent, the spaces' hermes,
   the voice container and infra-space; infra-space restarts the parent's own
   session). Right before: the ZFS snapshot below.

### ZFS snapshots (right before the som switch, and before each laptop)

Measured 2026-12-12: som `zroot` 1.81T, 395G free (78 %), `zroot/root`
307G available; amy `zroot` 1.16T free. `zfs-auto-snap` (frequent/hourly)
already snapshots `zroot/root` on som; the named snapshot is the one the
rollback uses and that no rotation deletes.

All agent state on som sits on `zroot/root` itself (`/var/lib/hermes/<agent>`,
the containers under `/var/lib/nixos-containers/*` incl. infra-space and
hermes-voice, `/var/lib/hermes-desktop-spaces`), plus the users' homes
(`zroot/root/home/*`), the container slots (`zroot/root/slots/*`) and the
geninf space's home (`zroot/root/nobackup/spaces/geninf-space`):

    D=$(date +%Y%m%d-%H%M)
    ssh som.d bash -c "'zfs snapshot zroot/root@pre-hermes-v1-$D zroot/root/nobackup/spaces/geninf-space@pre-hermes-v1-$D && zfs snapshot -r zroot/root/home@pre-hermes-v1-$D && zfs snapshot -r zroot/root/slots@pre-hermes-v1-$D'"

Not `-r zroot/root`: that also snapshots `zroot/root/nix` and the
`nobackup/*` scratch datasets (disko keeps them out of auto-snapshots on
purpose); on a pool 78 % full a week of nightly bumps plus GC would pin tens
of GB, and the rollback needs no store snapshot (the old closure stays in
the system profile). Space cost otherwise: only what changes afterwards.
Destroy them once the switch has held for a week (`zfs list -t snapshot -o
name | grep pre-hermes-v1-$D | xargs -n1 zfs destroy`). Check right after
taking them: `ssh som.d zfs list -t snapshot -o name | grep
pre-hermes-v1-$D` (root, geninf-space, every home and slot) and `zpool
list zroot` (free space unchanged).

amy (desktop app state under /home/grmpf, on zroot/root):

    ssh amy.d zfs snapshot -r zroot/root@pre-hermes-v1-$(date +%Y%m%d-%H%M)

joy: same command when it is online (`ssh joy.d zfs list` first: if joy is
not ZFS, copy `~/.config/Hermes` and `~/.hermes` of its user aside instead).

### Rollback

The state.db migration (schema 32 -> 35) is one-way in practice: a 0.23
hermes reading a 35 db refuses session deletes ("state.db was upgraded by a
newer Hermes ... Downgrading is unsupported"). So a rollback is code AND
state:

Order matters: never start 0.23 on the migrated (schema 35) databases, and
stop everything that can write into the agents' homes before restoring.

1. Stop every writer on som (agent and dashboard units, the dashboards'
   forward sockets and pending units, which would start a dashboard again,
   and each agent's background job scopes in its user manager); restore the
   state from the snapshot file-level (never `zfs rollback zroot/root`: that
   rolls back the whole OS root, every other service's data and the nix db
   with it):

       ssh som.d bash -s <<'EOF'
       S=pre-hermes-v1-<D>
       systemctl stop 'hermes-*-fwd-*.socket' \
         'hermes-dashboard-pending-*.service' 'hermes-dashboard-*.service' 'hermes-agent-*.service'
       for a in /var/lib/hermes/*/; do
         u=$(stat -c %U "$a")
         systemctl --user -M "$u@" stop 'hermes-worker-*.scope' 'hermes-bg-*.scope' 2>/dev/null || true
         rsync -aHAX --delete /.zfs/snapshot/$S${a%/}/ ${a%/}/
       done
       EOF

   Containers (infra-space, hermes-voice, other spaces): stop the container,
   rsync `/var/lib/nixos-containers/<c>/var/lib/hermes` (and the guest
   homes' `.hermes`) from `/.zfs/snapshot/$S/...`; leave it stopped until
   step 2. Homes and slots have their own datasets: `zfs rollback
   zroot/root/home/<user>@$S` only if that user's home holds hermes state
   that must go back (it also drops their other changes since the snapshot:
   ask the owner).
2. Then revert the merge on main (`jj revert` / `git revert` of the
   hermes-v1 and durability-v1 commits) and deploy som: it starts 0.23 on
   the restored schema-32 databases (and the stopped containers). Laptops:
   deploy the revert too, and restore `~/.hermes` of the app user from its
   snapshot first (the "This device" gateway migrated its own state.db).
3. Anything that happened between switch and rollback (new chats, cron runs)
   is lost from the restored homes; export it first if it matters
   (`hermes sessions export`).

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
| independent review | joint review (hermes-v1 + durability-v1): request-changes; majors fixed (dashboard background jobs on durability-v1; auto-deploy hold, rollback order, snapshot scope here), minors listed under "Known minor issues" |
| switch | waits for Dave's go |

## Known minor issues (joint review, not blocking)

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

Results of the durability-v1 re-runs (infra-space, restart-durability,
resume with the dashboard background-job subtest) are in that branch's copy
of this table.
