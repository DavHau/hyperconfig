# Hermes vault out of the agent's reach

Status: implemented (hyperhermes `modules/core/vault-broker.nix`,
`patches/hermes-vault-broker-client.patch`, check `vault-broker`).
Design reviewed by a security reviewer (approve with changes; all blocking
findings applied, see "Review" below). Part of the vault rework, after
"cards on any site" (`hermes-vault-payment-any-site.patch`).

## Problem

hermes keeps the vault at `<HERMES_HOME>/vault/` (`vault.json.enc`,
Fernet, key in `vault.key` beside it), all owned by the agent's uid. The
terminal tool, `execute_code` and every process the agent starts run as
that uid, so the model could decrypt every card and password with a
five-line script (dave-hermes offered exactly that). The vault only kept
values out of the model's context by convention.

## Facts the design rests on (som, hermes v0.23.0)

- The gateway (`hermes-agent-<u>`) and the dashboard
  (`hermes-dashboard-<u>`, which runs chat sessions in-process) are the
  processes that fill: `browser_vault` resolves the secret in-process and
  writes it over CDP or the Camofox plugin's page backend. Both units'
  MainPID is the hermes python itself (the wrappers exec); NotifyAccess is
  none, so no child can move MainPID. dave-hermes runs one gateway for all
  its profiles (`gateway.multiplex_profiles`). Delegate subagents are
  threads of the gateway.
- Terminal commands, `execute_code`, kernels, MCP servers, cron workers
  (an external worker under a systemd-managed gateway), managed workers
  and `dashboard.turn_isolation`'s compute host are other processes.
- `kernel.yama.ptrace_scope` is 1 and the units are children of pid 1: no
  agent process can ptrace or read the memory of its gateway.
- Core dumps: the units ran with LimitCORE=infinity and systemd-coredump
  gives the owner a read ACL on its processes' cores.
- Writers of the vault: `browser_vault create_login/save_login`,
  `hermes vault add/rm`, the desktop app's vault methods, the
  vault-request page (agent uid).
- Two agents on som had a legacy vault: dave-hermes and thaigersprint.

## Design (as built)

- `hermes-vault-<u>.socket`: `/run/hermes-vault/<u>.sock`, root's socket
  (0666) in root's 0755 directory: the agent can neither replace nor chmod
  it. The broker checks the caller on every request (SO_PEERCRED).
- `hermes-vault-<u>.service` (`vault-broker.py`): `DynamicUser`,
  `StateDirectory=hermes-vault/<u>` under `/var/lib/private` (0700 root:
  the agent cannot traverse it), hermes' own `VaultStore` per home (the
  agent's home, `profiles/<name>`), strict sandboxing (no network, AF_UNIX
  only, ProtectSystem=strict, ProtectHome, ProtectProc, LimitCORE=0).
  Socket activated. One JSON line per connection; 10 s per request, at
  most 4 open requests per process and 32 in all (a deliberate flood from
  many processes of the agent can still delay its own fills: visible, and
  nothing leaks).
  - only the agent's uid; any other uid is refused;
  - `list_items`, `get_meta`, `has_items`, `add_item`, `remove_item`: any
    process of the agent;
  - `resolve_secret`: only when the peer is the current MainPID of
    `hermes-agent-<u>` or `hermes-dashboard-<u>` (systemd asked per
    request), pinned with SO_PEERPIDFD so a recycled pid cannot pass. A
    terminal command, script, kernel or worker is refused and logged.
  - every resolve, add and remove is logged (item id, kind, label, unit;
    never a value); resolves capped per hour (60 logins, 30
    cards+addresses); 1000 items per home, 8 KiB per item, 32 extra
    homes, 16 concurrent connections, 10 s per request;
  - no key, export or decrypt operation exists; `import` (the
    migration's merge) is root's only.
- Client (`hermes-vault-broker-client.patch`): `VaultStore` uses the
  broker exactly when root's marker `/run/hermes-vault/<u>.on` exists (no
  environment switch: the agent's `.env` is loaded with override and could
  point the gateway at a socket of its own). One connection per request,
  close-on-exec; a server running as the caller's own uid is refused; an
  unreachable broker, or an account the host cannot name, fails closed (no fallback that would mint a new
  agent-readable key). `hermes vault key` reports the broker,
  `key migrate` refuses, profile clones copy no key.
- `LimitCORE=0` on the gateway and dashboard units (hard limit).

## Migration

`hermes-vault-migrate-<u>.service`, a sandboxed root oneshot the gateway,
dashboard and vault-request page want and are ordered after, so it runs
before every (re)start of each of them, auto-restarts included (nothing to
do when no legacy files exist). Bounded: 60 s for the unit, 10 s for the
lock; a failure never keeps the agent's units down.

1. every path opened with O_NOFOLLOW component by component; each file
   (the lock too) a regular file of the agent's uid with one link, 256 KiB
   at most; links, FIFOs and hard links the agent planted are refused
   (logged, left alone); the legacy `.vault.lock` is taken, or the home is
   skipped if a process of the agent holds it;
2. backup as read to `/root/hermes-vault-backup/<u>/<home>/<time>/`
   (0700/0600 root, with its sha256; the same content is not backed up
   twice; per home the first and the 4 newest are kept: the agent can
   replant and restart at will, but never push out the real one).
   Retention: until Dave confirms the migrated items work, then delete
   them (they hold plaintext-equivalent data);
3. decrypt with the legacy key, root-only `import` into the broker
   (records whose ids the broker lacks, same shape and quotas as an add;
   ids kept, so handles stay valid; on an id collision the broker's record
   wins and the legacy one survives only in the backup);
4. only if the broker holds every legacy id: remove `vault.json.enc`, then
   `vault.key` (that order), through the directory handle and only if
   still the files that were read.

Any doubt leaves the legacy files untouched, the agent starts on the
broker without those items, the next start retries. A keychain-mode vault
(`vault.keyref`) is skipped: root cannot reach the owner's Secret Service.

Before the first deploy, both legacy vaults on som were also backed up by
hand (root 0600, `/root/hermes-vault-backup/<u>/pre-broker-*`).

## What it closes, what stays

Closed: reading the key or ciphertext from the agent's uid (files, cores);
resolving a value from a terminal command, script, kernel, MCP server or
worker; skills that "decrypt the vault".

Residual, by design:
- Code inside the gateway can resolve. An agent without `lockedConfig`
  (every agent with the browser: lockedConfig cannot be combined with it)
  can put a plugin into its `plugins/` (or `hooks/`, `patches/`, a native
  FTS extension) and `reload-plugins` on its own gateway socket, with no
  restart. The broker stops the five-line script and the key theft, not a
  determined agent; its per-resolve log and hourly caps make a harvest
  slow and visible.
- The browser runs as the agent's uid (Camofox key in its `.env`): after a
  fill the agent can read the filled field back (also a field the agent named
  itself with `fields`: hermes-vault-card-fields-generic.patch; its values are
  registered for redaction like detected ones, and the fill's own diff puts
  it under the vault mask). Exact-substring redaction does not stop a
  transformed read-back (`btoa(el.value)`), and the page's own scripts see
  every value they are given (true of any form fill). So the boundary is
  the consent: a named field must be a visible card-like input the vault
  did not find itself (never a search, notes or contact box), the prompt
  lists each named field with its page text, and expiry/CVC/name go only
  to the card number's document. The named-field checks are heuristics
  over a DOM the agent can edit (browser_console): they catch accidents and
  page text, not a determined agent; only the origin/frame binding is a
  boundary against it. A login fill needs no
  human consent, so every saved password stays readable one at a time this
  way; a card only after Dave confirmed that fill. What the browser tools
  hand the model by themselves no longer shows filled values: the vault
  mask (below) covers them in every screenshot and snapshot.

## Vault mask (screenshots and snapshots)

A `browser_vision` screenshot after a card fill showed the card in plain
text, and the image went to the provider and into the session. Now
camofox-browser's vault-frames plugin records the controls each vault script
changed (diff of the frame's form controls before and after the script, in
the same isolated world; per page, the processor's nested cross-origin frame
included), plus the values written (in the server's memory only, the tab's last
64). Every screenshot and accessibility
snapshot / page structure the server returns passes the core's capture guards
(`pkgs/camofox-browser/capture-guard.patch`): filled controls, and any control
anywhere on the page holding a filled value (re-created, regrouped), get
`-webkit-text-security: disc` and a transparent colour for the capture and their
boxes painted over in the PNG; so are controls holding a filled value (3+
characters) and elements whose own text or attributes (or, for a small element,
its whole text: a number in group spans) mirror a filled card number or a filled
value of 8+ characters (a card preview), which get the transparent colour too. The
image scale comes from a fixed probe of the viewport, not from page-styled boxes;
a transformed or zoomed root is refused. In text every filled value becomes `••••`
(a card number whatever its grouping, also split over snapshot lines). Fail closed: a control that cannot be read,
a fill whose diff failed or that is still running, a field that moved or lost its
style during the capture, refuses the capture (409 `capture_refused`,
`browser_vision` says why); a page that keeps failing is refused until it
navigates. The captcha solver photographs only through the guarded viewport
screenshot (a widget too big for it is a failed solve). Vault fills are refused in
a traced browser session. Residual: the mask covers accidental exposure; a page
hostile to its own user can still draw a value into a canvas or image, or mirror a
value under 8 characters (a CVC) as text outside a form control. Check: `browser` (`checkout.py`: OCR
and pixels of `browser_vision`'s image with an OCR control, masked snapshots, a
mirrored card preview, whole and in group spans, on a root narrower than the
viewport, re-created fields, back/forward, a page stripping the mask refused; the
real values still reach the processor on submit).
- Consent is enforced in the gateway, not the broker.
- Root reads everything (backups included).
- The OLD key and ciphertext were readable by the agent in som's ZFS
  snapshots (`/.zfs/snapshot/...`) until 2026-12-27, when `/.zfs` was
  turned off on som's root dataset. Items saved before the migration (dave-hermes: two cards;
  thaigersprint's items) must be treated as exposed: replace the cards,
  rotate saved passwords, or accept it. New items are safe.
- Fills from processes other than the gateway/dashboard main process are
  refused: cron jobs (external worker), managed workers,
  `dashboard.turn_isolation`, `hermes chat`/TUI started in a shell. None
  use the vault on som today.
- `hermes backup`/import and profile rename/delete no longer carry the
  vault (it left HERMES_HOME); a renamed profile loses access to its items
  (they stay in the broker under the old name).

## The owner's view: page and root CLI

The agent can't read its vault, so before this its owner couldn't either,
short of a terminal on the host. Two ways in now:

- **Owner vault page** (hyperhermes `modules/vault-request/owner.nix`,
  `owner.py`): `https://<front door>/vault/<agent>/`;
  `https://<dashboard>/vault` (and `/vault/`) answers 302 there, and the
  agents give that address (`vault_request action=where`, the
  vault-request skill). It lists every item of every home of the agent
  (label, kind, site, login name, created; a card's brand and last 4 only),
  reveals a login's name and password on an explicit POST (in that
  response only, no-store, with a copy button) and deletes items after a
  confirmation.
  - Why the front door and not the dashboard's host: the dashboard is the
    agent's own process, and its `/api/auth/me` (the request page's auth
    subrequest) is answered by code the agent controls. A page that hands
    out passwords trusts only the front door's oauth2-proxy (root:nginx
    socket, `__Host-hermes` cookie never sent to an agent host); nginx
    passes the vouched account in `X-Hermes-Account` (always overwritten),
    and the page admits only `sso.accounts.<agent>`.
  - Isolation from the agent: the page runs as `hermes-vault-owner-<a>`,
    a `DynamicUser` (never the agent's uid), socket root:nginx 0660. The
    broker answers `owner_list`/`owner_reveal`/`owner_remove` only for
    that unit's MainPID (`BROKER_OWNER_UNIT`, pinned by SO_PEERPIDFD as
    fills are), refuses them outright for the agent's uid and root, and
    never returns a card number, CVC, expiry or address field through them.
  - Audit: every reveal and delete is one line in the broker's journal
    (`owner-reveal|owner-delete <id> kind= store= account= via=page`, no
    value; `journalctl -u hermes-vault-<agent> | grep '^owner-'`). Every
    agent-chosen field the broker logs is reduced to `[A-Za-z0-9._@+/-]`,
    so a label can't forge such a line; the agent can't delete lines, but
    can flood the journal into rotation (retention isn't guaranteed).
    Refused owner ops are logged (`REFUSED owner_*`, uid, pid). Reveals:
    30 an hour per agent.
  - CSRF: Fetch Metadata gate at nginx, the page's own same-origin check,
    an HMAC form token per account (2 h). Values never in a URL or log;
    nginx buffers the response in memory (`proxy_max_temp_file_size 0`).
  - Hosts without a front door get no page; `where` then says there is
    none, and the agent must not name one.
- **Root CLI** `hermes-vault <agent> [--profile P] list|show <label-or-id>`
  (`modules/core/vault-cli.py`, on every host with a broker): hermes'
  `VaultStore(direct=True)` on the broker's store with the broker's
  python, root only. `show` prints a login's name and password, a secret
  the agent itself made, of a card its brand and last 4; a `show` of a
  value writes the same audit line
  (`via=cli`, `journalctl -t hermes-vault-<agent> _UID=0`: any uid can log
  under a tag, so trust the kernel's `_UID`; the page's lines are
  `journalctl -u hermes-vault-<agent>`). It never creates a file in the
  store (a missing store lists as empty), drops root's `HERMES_*` variables,
  and prints agent-written fields without control bytes.

## Owner pre-approval of one card fill

A card fill waits for the owner's confirmation in their app. When the
owner says "go, confirm it without me" for one purchase to someone with
root on the host, root records that go:
`hermes-vault-preapprove <agent> [--profile P] --site <domain|https://origin>
--ttl <=24h --reason TEXT (--max-total N --currency C | --any-total)
[--card ID|LABEL] [--frame https://origin] [--allow-agent-fields]`, plus
`list`, `revoke` (`modules/core/vault-preapprove-cli.py`). A site that is a
public suffix per the Public Suffix List (incl. its PRIVATE section:
`myshopify.com`, `github.io`, where anyone gets a subdomain) is refused;
a domain covers every host under it, so prefer the checkout's exact
origin. Root works in the broker-owned directory through directory fds
only (no link followed).

- Store: `/var/lib/private/hermes-vault/<agent>/preapproval/pending/`,
  owned by the broker's dynamic user under root's 0700 parent: the agent's
  uid can't read, plant or remove one. No tool, no broker op creates one.
- Use: browser_vault's card fill asks the broker (`preapproval_consume`,
  the fill process only, like `resolve_secret`) before prompting
  (`patches/hermes-vault-owner-preapproval.patch`). The broker matches
  (`agent/vault_preapproval.py`): its own agent and home/profile, a card,
  the named card's id, https page origin equal to the approved origin or
  under the approved registrable domain, card frames known processors /
  under the site / listed, no agent-chosen fields unless allowed, page
  total (the prompt's `_page_amount`) in the currency and <= the limit
  (`$`/`¥` or no total never match a limit), not expired. The first match
  is renamed to `used/` (atomic: one fill only) and returned; the fill
  then goes on with the later `amount_changed`/`frames_changed` guards as
  before. The tool result carries `owner_preapproval: confirmed by owner
  pre-approval <id> (set by <who>: <reason>)`. No match or a broker error:
  the normal prompt.
- The total is page text the agent's own browser tools can change, so a
  limit narrows an honest fill, it does not bound a hostile agent; the
  site, the card, single use and the ttl are the real bounds (a capped or
  single-use virtual card bounds the amount at the issuer).
- Audit: create/revoke/notice `journalctl -t hermes-vault-preapprove`;
  consume, no-match (with reason) and expire `journalctl -u
  hermes-vault-<agent>`. Each use is told to the owner through a new chat
  session of the agent (`hermes-notify --new`, titled by root "Card
  pre-approval used: <host>", the message verbatim in the session's history
  whatever the model answers) by `hermes-vault-preapprove-notify` (path
  unit per agent on `outbox/`, hourly retry and expiry sweep; a notice the
  broker staged but never published is published once its record is used).
- Review (independent, request-changes, then fixed): PSL-backed site check
  (was a short heuristic), explicit `--any-total`, the total's weakness
  stated in the CLI/doc/notice, fd-only CLI writes, crash-safe outbox,
  tolerant expiry parse, no frame-list truncation, notifier sandboxing,
  a root-written notice title. Kept: the notice goes through the agent's
  session (Dave's app lists it; no model-free push path exists today).

Deploying a broker change restarts only the broker
(`stopIfChanged = false`): stopped and started, the switch would also stop
its socket and every unit requiring it (the agent's gateway and
dashboard). A change to the agents' environment (this one adds
`HERMES_VAULT_OWNER_PAGE`) still restarts every gateway and dashboard.

## Review

Generic secrets (API keys, tokens): see "Generic secrets" below; reviewed separately.
Implementation security review: request changes, then fixed: the agent
could stall the migration (and its gateway's start, and a deploy) with a
FIFO or a held lock; `import` bypassed the quotas and the agent could
replant + restart to fill root's disk; a passwd lookup failure fell back to
files; a slow client could take every broker slot; the migrate unit ran as
unsandboxed root. All fixed and tested (FIFO, held lock, file links, hard
link). Delta review: approve with nits (applied: doc wording, a new
agent's first start, the first backup kept, unique backup names; tests for
the import quota and the request deadline).

Design security review (approve with changes). Applied: LimitCORE=0 on the units;
migration as an ordered root oneshot with the legacy lock held; no symlink
following as root; ZFS snapshot exposure stated; residual rewritten; root
marker instead of an env switch, impostor check, fail closed, one
connection per request; uid check on every request with a root-owned
socket; SO_PEERPIDFD; audit log and caps; delete order; keychain skip;
both legacy vaults. Not done: PYTHONNOUSERSITE (user site is already off
in the store python), moving the venv off the gateway's PATH (no exec
through PATH in the MainPID today).

## Tests

Container check `vault-broker`:
- legacy vaults (home + a profile) migrate: same ids/labels/kinds, legacy
  files gone, backups 0600 root in 0700, new key differs, a second start
  changes nothing; planted tricks are refused with the legacy files left
  in place and the start bounded: a vault/ link to root's files, a
  vault.key link, a hard-linked ciphertext, a FIFO lock, a held lock
  (migrated once released);
- the agent's uid cannot list the state dir or read key/ciphertext, no
  card number in plain anywhere, cannot chmod the socket or remove the
  marker; from a shell it lists, adds, removes, and resolve is refused;
- the gateway unit's main process resolves (digest of the card matches),
  a child of it is refused; resolves are logged with the unit;
- another agent's uid is refused; LimitCORE=0 on the units.

Also: `vault-request` (a card saved through the page lands in the broker),
`browser` (the real fills run from a driver unit allowed via
`vaultBroker.fillUnits`), `vault-payment-frames` (the client's unit tests).

## Generic secrets (API keys, tokens)

Why: on 2026-12-19 dave-hermes's new `tax` profile had no hyperhermes skills (a profile made while
the gateway runs got the Nix settings only at the next restart), vault_request had no kind for a
token anyway ("Not for API keys"), and nothing told the agent not to improvise. It told Dave to
make a file with `read -s` and then ran its own web form on port 33520 writing
`~/.config/tax/wise-token`.

What there is now:

- **Storage**: the broker holds a second store per home, `<state>/<home>/secrets/`
  (`modules/core/vault_secrets.py`, Fernet, not hermes' VaultStore: browser_vault must never
  "fill" a token). A record is name, value, description, `hosts` (exact HTTPS hosts it may go
  to), `exec` (a command may get it), created/updated/last use. A put replaces value and uses
  together, so widening where a value may go needs the value typed again.
- **Input**, all into the broker, never the profile `.env`:
  - `secret_request` in a chat with a masked field (the dashboard's chat, Hermes Desktop,
    Hermes One, the TUI): hermes' own masked `secret` prompt (the skill-setup one). Its answer
    goes through `save_env_value_secure`, which `hermes-secret-capture-sink.patch` lets a bound
    caller take (a ContextVar sink for one exact name), so the value goes from the response frame
    to the broker. No client change.
  - everywhere else (Telegram, WhatsApp, cron): a one-time link to the vault-request page, kind
    `secret`: one password field; the page shows the name, the agent's description, the hosts and
    an exec warning.
  - `secret_request action=generate`: a password the agent sets itself on something that is not a
    website (there `browser_vault create_login` does it). Made in the gateway (default 40 letters and
    digits; `length`, `charset`), stored, never returned. Why: an agent that installed a media
    server chose a short password and wrote it into the chat, since the rules covered only the
    owner's credentials.
  - `store` on `secret_exec` and `secret_http`: a key a service issues goes from the command's stdout
    or the reply (whole, or one string by JSON pointer) into the vault; the output is not shown, only
    its length (of a successful command not even stderr). Refused: an output that contains a stored secret, in a form the masking knows (it would get
    a second name with other uses). An error reply (4xx, 5xx) stores nothing and is shown.
  - Both use `secret_create`, for the gateway's or dashboard's main process only: create-only, checked
    under the store's lock (a race or an owner's entry in between is never overwritten), and
    repeatable by its `put_id`, so a lost reply is settled by asking the broker again. `secret_check`
    refuses a taken name before the command or request runs. `secret_put` in turn never replaces a
    value the agent made: it is the only copy.
  - root: `hermes-vault <agent> [--profile P] secret-import NAME --host H [--exec] < value`.
- **Use** (the plugin, in the gateway's main process, the only process the broker resolves for):
  - `secret_http`: `{{secret:NAME}}` in a header, query or body; https only; the host must be one
    of the secret's; no redirects followed; the reply scrubbed (raw, JSON, URL and base64 forms).
  - `secret_exec`: env `{VAR: NAME}` for one command (through the agent's tool bash, so
    toolSandbox applies), only for secrets with `exec`; output scrubbed.
  - every value the process resolved is published to hermes' exact-value redaction for that
    profile and a `transform_tool_result` hook masks it in every later tool result.
- **Owner**: the owner vault page lists them (name, description, profile, hosts, last use) with
  who made each, rename and delete. The value only of one the agent generated or captured, since
  nobody else has it (`owner_secret_reveal`, in the hourly cap of the password reveals); deleting
  one warns that it is the only copy. A secret the owner gave is never shown. Root:
  `hermes-vault <agent> show <name>` under the same rule (audited, not capped). Audit lines
  `owner-secret-reveal/-rename/-delete` and `secret-put/-create/-resolve/-remove`.
- **Discoverability**: a system-prompt section (plugin `register_system_prompt_section`) in every
  session of every agent with the plugin: never ask for a credential in chat, never a file,
  command or own form; call secret_request. The `secret-request` skill (triggers: API key, token,
  password, credential, secret); vault_request refuses other kinds with a pointer.
- **Profiles**: `hermes-profile-env-<agent>` (the path unit on profiles/) now also merges the Nix
  settings into each profile's config.yaml, so a new profile has the plugins and skills at once.

Threat model:

- Closed: the value in the chat, the transcript/state.db, the LLM request, tool results, hermes'
  logs, nginx's logs, the profile `.env` or any file the agent's uid reads; another agent or
  account (broker uid check); another profile (per-home store, against the agent's scripts: the
  gateway's own process names the home, so code inside the gateway is trusted for this); a script
  or terminal command of the agent reading it (resolve is gateway/dashboard-MainPID-only, not even
  the browser-fill helper units); sending it to another host via secret_http. The audit's `via`
  (chat, link, import, agent) is the broker's own finding, not the caller's claim; generated and
  captured are told apart by the gateway, and the broker takes them from the gateway only.
- Not closed: a secret with `exec` is in a process the agent controls; code the agent writes can
  send it anywhere (scrubbing only hides it from the model, it does not stop exfiltration). That
  is why exec is opt-in per secret and, for a secret the owner gives, shown to them first. For a
  generated or captured one the agent alone chooses hosts and exec. So generate and `store`
  protect against accidents and leaks into chats, not against an agent that was taken over and
  has exec: it can read and send these values. Any process of the agent can delete an entry, with or
  without exec. `secret_exec` runs its command through the terminal tool's approval check, so it is
  no way around that where approvals are on; but with `store` it runs a command without any secret,
  so a profile that must have no shell needs the `vault-request` toolset off as well as `terminal`.
  A prompt-injected agent can also make legitimate-looking calls with it to its allowed host (e.g. a transfer on a bank API): use
  read-only tokens where the service offers them. Code running inside the gateway process
  (plugins) can resolve any secret of that agent. Resolves are capped (600/h) and logged.
