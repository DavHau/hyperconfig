# som's hermes agents

Agents run natively on som via hyperhermes (`services.hyperhermes.agents.<name>`).

| file | holds |
|---|---|
| `machines/som/hermes-agents.nix` | per-agent entry: description, `sshKeys`, skillDirs, model; flags mapped from the data file; host-wide hermes settings; noLan allows; deny-ACL assertion |
| `machines/som/hermes-agents-data.nix` | plain data read by som AND vit, EVERY agent: `uid` + `profile` (trusted/guest/untrusted; the profile table and exceptions are its header) or, without a profile, all 10 flags (teamclaude openrouter mail wallet rea vault gpu lan slot publish); per-agent overrides on top |
| `machines/som/hermes-dashboards.nix` | agent -> pocket-id account, or a list of owning accounts (`accounts`), `domain` davhau.fyi, front door |
| `machines/som/hermes-inference.nix` | models/providers (p0 Qwen, auxiliary vision/titles) |
| `machines/som/container-slots.nix` | `slotIds.<name>` (never reuse; 18 retired; also for slot-less agents), `slotNames` (>11 chars); slots for the data file's `slot` agents |
| `modules/flake-parts/nixosConfigurations.nix` | pocket-id users (oidc instance, `roles.server.machines.edi.settings.users`), `groups = [ "hermes" ]`; clients derived via `hyperhermes.lib.sso.oidcClients` |
| `modules/nixos/vault-ids.nix` | uid ladder (header), `hyper.vaultIds.deniedUsers` for no-vault agents |
| `modules/nixos/hermes-agents-gpu-host.nix` | vit: one account per data-file agent, same uid |
| `modules/nixos/entity-storage/` | home datasets, derived from `services.hyperhermes.agents` (explicit entry only for a quota override) |
| `hyperhermes/modules/*` | core, dashboards, publish, slots, mail, teamclaude, browser; `hyperhermes/lib/sso.nix`, `lib/clan.nix` (generators) |

## Add an agent (pick a profile: trusted = vault-ro + vit account, guest = no vault/vit, untrusted = no slot/publish/mail/wallet/REA/OpenRouter)

This list is complete (6 files); to answer "which files", don't re-derive
it, open only the one entry you copy from.

1. uid: next free in the `vault-ids.nix` header ladder (never reuse);
   into `hermes-agents-data.nix` with its `profile` (and only the
   exceptions Dave decided as overrides, e.g. `lan = true`).
2. `hermes-agents.nix`: the entry.
3. `hermes-dashboards.nix`: account mapping.
4. `nixosConfigurations.nix`: pocket-id user (only for a new person).
5. `container-slots.nix`: `slotIds.<name>` (every agent, also slot-less ones).
6. `vault-ids.nix`: ladder comment; no-vault agent (guest, untrusted)
   into `deniedUsers` (som asserts it; the clients apply it) + by hand on bam:
   `setfacl -m u:<uid>:--- /vault`.

If som's eval fails with "the dashboard port of <n> ... collides", the
name's hash hits another agent's port: add `<n> = "#1";` to
`portHashSalt` in `hyperhermes/lib/core.nix` (moves only that agent).

Then generate only its generators (`hermes-agent-ssh-<n>`,
`teamclaude-hermes-<n>`, `oidc-client-hermes-<n>`, `mailgate-imap-<n>`, with a slot
`slot-backup-<n>`):
list with `nix eval --json .#nixosConfigurations.som.config.clan.core.vars.generators --apply 'g: builtins.filter (n: builtins.match ".*<n>.*" n != null) (builtins.attrNames g)'`.
Deploy nas first (its slot's backup repo), then som + edi (pocket-id client) +
vit (data-file agents). Welcome
message: `nix run .#hermes-onboard -- som <name>` (tools/hermes-onboard).

## Facts

- Per-agent default model: `agents.<n>.initialModel` (seed-once, overrides
  the host-wide p0 Qwen of `hermes-inference.nix`; e.g. janine:
  `anthropic`/`claude-opus-5-6`, earlier seeds listed in `supersedes` move to it once); thinking level: `settings.agent.reasoning_effort`.
- LAN: every profile has `lan = false` -> `hyper.ztEuLanGuard.noLan` on
  som and vit (only dave-hermes overrides it). A needed LAN destination is
  a narrow `hyper.ztEuLanGuard.noLan.allow.<agent>` (address + TCP ports)
  next to its use (voice: voice-gateway; roman: roman-*.nix; stefan's own
  login: stefan-pq.nix); sshd forwarding only via
  `noLan.sshLocalForwards` (som: loopback for Hermes Desktop's SSH mode).
  Without the guard, mullvad-egress's kill switch passes RFC1918/ULA.

- Host-wide `services.hyperhermes.settings` reach every agent on som.
- `teamclaude` client keys: `hyper.teamclaudeGateway.clientKeys` in
  hermes-agents.nix -> `modules/nixos/teamclaude-gateway/`.
- Forge API logins (`tea`) for an agent:
  `hyper.hermesForges.<agent>.<host> = { user; tokenFile; }`
  (`modules/nixos/hermes-agent-forges.nix`, sharing the spaces'
  `modules/nixos/spaces/forge-cli.nix`; unit
  `hermes-agent-forges-<agent>`, config in
  `/run/hermes-agent-forges/<agent>/tea/`); example and Zulip front-end:
  `machines/som/davhau-bot.nix`.
- infra-space's own hermes is NOT here: `modules/nixos/infra-space/hermes.nix`
  (container, lockedConfig, skills via `nixSkills`).
