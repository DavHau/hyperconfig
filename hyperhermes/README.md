# hyperhermes

NixOS modules that run [hermes-agent](https://github.com/NousResearch/hermes-agent)
for several agents on one host: each agent in its own login account, with
its web dashboard, published ports, an optional container slot, web tools
and more behind one nginx and one OpenID Connect login. Options live under
`services.hyperhermes.*`; every secret is a runtime file path, never a
store path.

## Modules

`nixosModules.default` imports every feature module, each off until enabled.

| module | what it does |
|---|---|
| `core` | agent registry (`agents.<name>`: uid, keys, `secretEnv` (into the home's `.env` and every named profile's, new profiles included; the home's blocks fill in only what a profile doesn't set itself, so a profile's own `ANTHROPIC_TOKEN`, provider key or `ANTHROPIC_BASE_URL` wins), settings, `lockedConfig` for a root-owned, Nix-only configuration), the patched hermes package, gateway and dashboard units, owner-checked forwards, firewall, the vault broker (each agent's hermes vault out of its own uid's reach, values only to its gateway and dashboard for a fill; `agents.<name>.vaultBroker.enable`); opt-in `hardening.enable` (no namespaces, setuid, io_uring or syscalls outside `@system-service` for the agent units, the agent account's user manager and their tools; rootless podman/docker, bwrap and sudo stop working there, slots and nix builds do not) |
| `exposure` | nginx routing by host name below `domain`; `mode = "local"` (HTTP on `127.0.0.1:8473`, `hermes.localhost`) or `"public"` (HTTPS, ACME DNS-01, `dnsRecords`) |
| `sso` | OIDC sign-in: the issuer, client secrets, which account owns which agent; local mode runs dex with password users |
| `dashboards` | each agent's hermes dashboard at `<agent>.<domain>`, group-checked, plus an optional front door |
| `publish` | 100 ports per agent at `<port>.<agent>.<domain>`, 50 private ones behind their own login and 50 public (`extraPortWindows` adds more, e.g. an older layout's); moves the ephemeral port range to 49152-65535; `agents.<name>.publish.enable = false` leaves an agent out |
| `slots` | a NixOS container per agent (`agents.<name>.slot`), reachable at `slot.<agent>.<domain>` |
| `container-slots` | the generic container-slot machinery `slots` builds on (`services.container-slots`); `storage` gives slots a backed-up ZFS root and an unsnapshotted scratch dataset (`slot-storage-migrate` moves an existing slot) |
| `slot` | for the system inside a slot, not the host (also exported by hyperconfig's flake): everything a slot guest needs (`boot.isNspawnContainer`, sshd with the host-provided keys and host key), tool cache defaults and `containerSlot.cacheUsers` (~/.cache on /scratch) |
| `browser` | Camofox browser, web extract, SearXNG, captcha and OCR clients; `agents.<name>.browser.enable = false` leaves an agent out (its web settings are per agent, so override them per agent) |
| `mail` | receive-only, sanitized mail per agent, read through a read-only IMAP CLI (public mode only) |
| `wallet` | one shared phoenixd Lightning wallet for agents with `wallet.enable` |
| `vault-request` | the `vault_request` tool and skill: an agent asks its owner for a missing card, login or address with a one-time link, `<dashboard>/vault/<id>` (30 min, single use), behind the dashboard's sign-in; the values go from the page straight into the agent's encrypted hermes vault, never through the chat; on for every agent with a dashboard unless `lockedConfig` (`agents.<name>.vaultRequest.enable = false` leaves one out) |
| `rea` | REA reverse engineering for agents with `rea.enable`: its MCP server, the `rea` CLI with Ghidra and the other analysis tools, its skill |
| `zulip` | Zulip as an agent's chat front-end and tools (`agents.<name>.zulip.enable`, see [Zulip](#zulip)) |
| `teamclaude` | an agent's Anthropic traffic through a TeamClaude gateway |
| `claude-auth` | Claude Pro/Max OAuth for the agents (vendored hermes-claude-auth) |
| `desktop` | the hermes-desktop app (each agent's hosted dashboard, OAuth) on a workstation |
| `clan` | fills the secret paths from [clan](https://clan.lol) vars (not in `default`) |
| `local-container` | the whole local deployment in one NixOS container on a workstation (not in `default`) |

`lib` exports `sso.oidcClients` (the OIDC client list), `clan.*` (generator
names), `mkAgentSkill`, the per-agent constants (`stateDir`, ports, unit
names) and the Python venv helpers.

Every feature applies to every agent unless it is opt-in (`mail`, `slots`,
`wallet`, `rea`, `teamclaude` per agent) or the agent opts out (`publish`,
`browser`, `vaultRequest`). `claude-auth` is host-wide; an agent on `teamclaude` needs it.
A feature's root-held port (`forwards.<name>`) names the agents that get it
with `enabledFor`. `plugins.enabled` in an agent's config.yaml is the union
of the host's and the agent's lists, like `skills.external_dirs`.

## Local quickstart

```nix
# flake inputs: hyperhermes.url = "github:…/hyperhermes";
{
  imports = [ inputs.hyperhermes.nixosModules.local-container ];
  services.hyperhermes.localContainer = {
    enable = true;
    config.services.hyperhermes.agents.alice = {
      uid = 1001;
      slot = { enable = true; id = 1; };
    };
  };
}
```

`nixosConfigurations.example` is this setup (`example/`). After the switch:

- password of the account `alice` (generated at the container's first boot):
  `sudo nixos-container run hyperhermes -- cat /var/lib/hyperhermes-local/dex/alice.password`
- dashboard: <http://alice.hermes.localhost:8473>, sign in as `alice@hermes.localhost`
- a port the agent serves on `127.0.0.1:33100`: <http://33100.alice.hermes.localhost:8473>
- the slot's port 80: <http://slot.alice.hermes.localhost:8473>; the agent drives
  its slot with the `slot` command (skill `container-slot`)

The container holds every secret below `/var/lib/hyperhermes-local`
(OIDC client secrets, dex passwords and their hashes, the published ports'
cookie secret, each agent's ssh key); delete a file (for a dex account its
`.password` or `.hash`) and restart `hyperhermes-local-secrets` to rotate
it. The agent's model provider is configured in hermes itself, or handed
in as a runtime file through `agents.<name>.secretEnv`. The host gets NAT
for the container's veth, which turns on IPv4 forwarding host-wide
(`networking.nat`); the container's web front accepts only the host's
veth address, so a LAN peer routing to the container's subnet through
the host gets no answer. The slots' IPv6 addresses are private there
(`slots.publicIPv6 = false`). Slots nest containers, so the host's
`/nix/store` must support idmapped mounts (ext4, btrfs, xfs, zfs).

## Public deployment

A host sets, besides its agents:

- `exposure = { enable = true; mode = "public"; domain = "agents.example.org"; publicIPv4 = …; publicIPv6 = …; acme = { dnsProvider = "porkbun"; credentialFiles = { … }; }; }`
  — `domain` is agent-controlled: never the deployment's own site.
- `sso = { enable = true; issuer = "https://id.example.com"; accounts.<agent> = "<account>"; clients.<id>.secretFile = …; }`;
  the issuer declares exactly the clients `inputs.hyperhermes.lib.sso.oidcClients { … }`
  returns (also readable as `sso.oidcClients`), with each agent's group
  `hermes-<agent>` given to its owner. `sso.authorizationEndpoint` defaults
  to pocket-id's `/authorize`.
- `dashboards.enable`, `publish = { enable = true; cookieSecretFile = …; }`, and
  any other feature.
- DNS: publish `exposure.dnsRecords` (a list of `{ name, type, value }`) in the zone.

## Clan

Import `nixosModules.clan` next to clan-core's NixOS module and the secret
paths fill themselves from these vars generators (names are the stored
secrets; `lib.clan` has the per-agent ones):

| generator | for |
|---|---|
| `hermes-agent-ssh-<agent>` | the agent's ssh key (`sshKeyFile`, slot deploy key) |
| `hermes-oauth2-proxy` | the front door's cookie secret |
| `hermes-serve-oauth2-proxy` | the published ports' cookie secret |
| `oidc-client-hermes-<agent>`, `oidc-client-hermes-serve` | restart units only; declared by whatever runs the clan's issuer |
| `mailgate`, `mailgate-imap-<agent>`, `mailgate-oauth2-proxy` | mail |
| `phoenixd-seed`, `phoenixd-api` | wallet |
| `teamclaude-hermes-<agent>` | TeamClaude client key (agents with `teamclaude.enable`) |

## Checks

`nix flake check`: VM tests `core`, `hardening`, `local-sso`, `public`, `publish`,
`browser`, `wallet`, `mail`, `vault-request`, `vault-broker`, `slots`, `slots-local`, `container-slots-storage`,
`local-deployment`, `zulip` (a bot agent against a fake Zulip);
evaluation-only `client-features` and `clan-eval`; offline `vision` (image
routing, vision backend and vision tools per main model, on the patched
package; a consumer passes its own `settings` and package to it),
`vault-payment-frames` (the vault's card-frame fill and its isolation from
page code, on the patched package) and `zulip-plugin` (the Zulip plugin's
tests and hyperhermes' on a fake Zulip).

## Zulip

An agent with `zulip.enable` is a Zulip bot: an allowlisted user
@-mentions it in a stream topic or DMs it, it reads that topic's or DM's
recent messages as context and answers with exactly one message in the
same place; no progress, interim or busy messages. It can also read,
search and post on Zulip with the `zulip_*` tools (from every surface of
the agent) and has a `zulip` skill.

```nix
services.hyperhermes.agents.<name>.zulip = {
  enable = true;
  site = "https://zulip.example.org";
  email = "agent-bot@zulip.example.org";
  apiKeyFile = "/run/secrets/zulip-api-key";  # runtime path, never the store
  allowedUsers = [ 8 ];      # Zulip user ids, permanent
  historyMessages = 40;      # context per mention (default)
  subscribe = "public";      # join every public stream, also new ones (default "none")
  privateStreams = "on-mention";  # default; or "all", "none"
  strangerReply = null;      # fixed reply to strangers who address the bot (default: silent)
  homeChannel = null;        # cron target; default a DM with the first allowed user
};
```

- Users added at runtime through the bot (`zulip_allowlist`, only for a
  user the allowed requester @-mentions in that request) persist in the
  agent's state (`$HERMES_HOME/zulip/allowlist.json`). Everyone else is
  ignored before any work; the gateway's authorization reads the same list.
  With `strangerReply` set, a stranger who @-mentions or DMs the bot gets
  that fixed text (no LLM call; one per sender and conversation per hour,
  20 per hour in all, persisted; never to bots).
- Private streams (`privateStreams`): with `on-mention` the agent reads a
  topic of a private stream (history, tools, replies) only after an
  allowlisted user @-mentioned it there; the unlocked topics persist in
  `$HERMES_HOME/zulip/private-topics.json`. `all` gates nothing, `none`
  never reads or answers private streams. This is a policy inside the
  agent, not a hard boundary: the API key itself can read every stream
  the bot is subscribed to.
- Some of the one-reply settings are global in hermes and hold for the
  agent's other platforms too (`display.busy_input_mode = queue`, busy
  acks, memory and background notices off, no "still working" heartbeat);
  `modules/zulip/default.nix` lists them.
- Zulip side: a generic bot (Personal settings > Bots) and its API key.
  Stream @-mentions reach only subscribed bots: `subscribe = "public"`
  covers public streams, also ones created later; add the bot to private
  streams by hand.
- Not compatible with `lockedConfig`.

## hermes patches

`core`'s package is upstream hermes v0.23.0 with these wheel patches
(`modules/core/patches`; each file's header has symptom, cause and fix):

- `hermes-dashboard-oidc-allowed-groups`: the dashboard's OIDC login admits
  everyone the issuer vouches for; the patch checks the ID token's `groups`
  claim against `allowed_groups` at sign-in, refresh and every request. Needed
  because dex (and any issuer without per-client groups) would let every
  account into every dashboard. Upstream: NousResearch/hermes-agent#55648.
- `hermes-gateway-restart-foreign-unit`: `hermes gateway restart`/`stop`
  broke a gateway supervised by a unit not named `hermes-gateway*`
  (here `hermes-agent-<agent>`).
- `hermes-gateway-no-home-shutdown-broadcast`: no shutdown notice to every
  home channel on each restart.
- `hermes-vault-generate-password`: `browser_vault action=create_login`
  generates, saves and fills a password for a new account (local feature).
- `hermes-hosted-ocr-url`: scanned-PDF OCR against a self-hosted endpoint
  (`browser.ocr.baseUrl`) instead of Firecrawl.
- `hermes-anthropic-env-base-url`: a config.yaml `model.base_url` of
  `https://api.anthropic.com` (what the model picker writes) yields to
  `ANTHROPIC_BASE_URL`, so a TeamClaude agent's profiles keep using the
  gateway; another configured endpoint still wins.
- `hermes-vision-every-model`: an explicit `auxiliary.vision` backend
  describes images only for main models that cannot see them (upstream it
  takes native images away from every model); the tool-availability
  caches are per main model, so one session's text-only model no longer
  drops `vision_analyze`/`browser_vision` from another session's tool list.
- `hermes-vault-payment-consent-needs-card`: a vault card fill asks for
  consent only once the checkout shows a card number field (on the page or,
  with the next patch, in a processor's card frame); before, a frame-only
  checkout prompted and then failed, on every retry. Upstream:
  NousResearch/hermes-agent#126889 (open), as is.
- `hermes-vault-payment-iframe-fill`: `browser_vault` fills card number,
  expiry and CVC into hosted card fields (Stripe Elements, Braintree Hosted
  Fields, Adyen Secured Fields): only into a frame whose own document is on a
  known processor origin and whose only ancestor is the card's bound
  checkout origin, re-checked in the write's own script. Upstream:
  NousResearch/hermes-agent#136981 (open), as is (CDP browsers only).
- `hermes-vault-payment-iframe-page-backend`: the same over a plugin page
  backend (Camofox has no CDP: `child_frames`/`evaluate_in_frame`, served by
  `pkgs/hermes-camofox-plugin/vault-frames.patch` and camofox-browser's
  `vault-frames` plugin), Square's and Adyen's regional card-frame origins,
  and redaction of the grouped card number. Not upstream yet (proposed on
  #136981 / #140788). Checks: `vault-payment-frames` (offline), `browser`
  (a real Camofox, a two-origin test checkout, a test card).
- `hermes-vault-fill-isolated-world`: every vault fill script (password,
  one-time code, card; page and card frame) ran in the page's own
  JavaScript world, sloppy, so page code that replaced a built-in it calls
  (`Array.from`, `JSON.stringify`) read the values through `fn.caller`, e.g.
  after a checkout script moved the card frame to its own site between the
  vault's check and the write. Now: CDP isolated world for every write and
  frame read, a value-free check before the values are sent, strict
  scripts that call nothing before their origin check; the consent names
  the processor frame origin(s); redaction covers the combined expiry and
  14/19-digit layouts. On Camofox the vault-frames plugin carries every
  secret script (`/vault-evaluate` for the page) and runs it only in
  Camoufox's Xray sandbox (refused for a browser launched with main-world
  evaluation). To report upstream on #136981 and for the top-level
  template. Checks: `vault-payment-frames` (hooked node document, the
  navigation race), `browser` (hooked login page and card frame in a real
  Camofox, the frame hijacked after the check).
- `hermes-vault-payment-any-site`: Dave's rule. A saved card or address
  fills on any website (upstream: only on the exact origin it was saved
  for, so one card had to be saved per shop); every fill asks the user,
  once and never remembered, naming the page origin, the processor frame
  origin(s), the origin it was saved for when different (a hint) and the
  total the page shows (digits and a currency mark only, unverified).
  Declined: nothing is resolved or written. The confirmed origin is what
  the two-phase isolated-world write re-asserts. Logins and one-time
  codes stay exact-origin bound (phishing guard). `browser_vault list`
  shows cards/addresses as usable on any site. Not upstream (policy).
  Checks: `vault-payment-frames`, `browser`, `vault-request` (cards and
  addresses are requested without a site).
- `hermes-vault-card-fields-generic`: card fills on unlabelled and unusual
  checkouts (a Trip.com number field was a bare `<input type=tel>`: the
  vault refused with "Do not retry"). Card fields are scored from
  autocomplete, name/id/class/data-* attributes, label/aria/placeholder,
  nearby visible text in many languages and the field's shape (tel/numeric,
  maxlength, digit-group or MM/YY placeholders, brand icons), grouped by
  container (an unlabelled number next to an expiry and a CVC; split 4x4
  boxes), in the page, open shadow roots and ANY https card frame embedded
  directly in it (one document per token; unknown processors named as such
  in the consent). When nothing qualifies the refusal lists the inputs seen
  and unselected card payment options, and the agent may call again with
  `fields` (CSS selectors, snapshot refs via the Camofox plugin's
  `vault-mark`, or `{selector, frame}`), each checked before consent to be
  one visible text input there that looks like a card field (no search,
  notes, contact, address or coupon box, nothing transparent or tiny) and
  is a field the vault did not find itself (a fallback, never an
  override); the consent lists each named field with its page text.
  Expiry, CVC and name go only to the number's document (or the page), an
  unknown frame gets its own warning naming what it receives, and a total
  that changed after consent stops the fill. enter_code finds code boxes
  the same way when the strict rules find none. Writes keep the
  isolated-world two-phase path, the mask and redaction. Not upstream. Checks: `vault-payment-frames`
  (`test_vault_card_fields_generic.py`), `browser` (`vault.py generic`:
  site.py's `/pay-*` pages with controlled inputs).
- `hermes-vault-broker-client`: the vault through the host's vault broker
  (`modules/core/vault-broker.nix`, `docs/hermes-vault-broker.md` in
  hyperconfig), so the agent's own uid cannot read it (upstream: key and
  ciphertext in `<HERMES_HOME>/vault/`, readable by every command the agent
  runs). With root's marker `/run/hermes-vault/<user>.on`, VaultStore's
  calls go to `/run/hermes-vault/<user>.sock`; a server of the caller's own
  uid is refused, an unreachable broker fails closed. The broker hands
  values only to the main process of the agent's gateway or dashboard;
  `modules/core/vault-migrate.py` moves legacy vault files in (backed up to
  root's `/root/hermes-vault-backup`). Not upstream (needs the host's
  broker). Checks: `vault-broker`, `vault-payment-frames` (client tests),
  `vault-request`, `browser`.
- `hermes-busy-message-yields-command`: a message sent while a foreground
  terminal command runs (with an image too, over the messaging gateway or
  the classic CLI) moves the command to the background, still running,
  instead of killing it; upstream only a text-only redirect yields. An
  explicit stop still kills.

Camofox left hermes core in v0.23.0 for the official `camofox` plugin; the
browser feature runs it from `pkgs/hermes-camofox-plugin`, which adds
`browser_downloads` and `browser_solve_captcha` (patches of core up to
v0.22.5) and attaches `browser_vision`'s screenshot for a vision-capable
main model (`native-vision.patch`). The vault reaches the Camofox tab
upstream now.

Rolling back below v0.23.0: on its first start, v0.23.0's one-time
left-core migration (`hermes_cli/left_core_migration.py`) appends `browser`
to `agent.disabled_toolsets` in the config.yaml of each Camofox home and of
its profiles. The browser module's managed list hides that while v0.23.0
runs, but v0.22.5's configuration has no such managed key, so v0.22.5 reads
it and loses every browser tool. After a rollback, on the host, as root,
remove it and restart the agents:

```sh
nix shell nixpkgs#yq-go -c bash -c '
for d in /var/lib/hermes/*/state; do
  [ -d "$d/camofox" ] || continue   # browser agents only
  for f in "$d"/.hermes/config.yaml "$d"/.hermes/profiles/*/config.yaml; do
    [ -f "$f" ] || continue
    # in place, so the file keeps its owner and mode
    yq "del(.agent.disabled_toolsets[] | select(. == \"browser\"))" "$f" > "$f.new" \
      && cat "$f.new" > "$f" && rm "$f.new"
  done
  systemctl restart "hermes-agent-$(basename "$(dirname "$d")")"
done'
```
