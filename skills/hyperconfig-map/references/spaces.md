# Spaces and infra-space (NixOS containers for agents)

## Named spaces: `modules/nixos/spaces/`

| file | holds |
|---|---|
| `registry.nix` | per space: `machine`, `index` (veth subnet 10.235.0.<4i>/30), `sshPort`, `uid`, `proxyUid` (ids also in the vault-ids.nix ladder) |
| `default.nix` | `hyper.spaces.<name>` options, host wiring, `credentials` (-> `/run/<name>/secrets/<cred>` in the guest), p0/TeamClaude keys; header = full design |
| `host.nix` | host side per space: veth, NAT, `confine`, sshd socket proxy, restart vs switch-in-place |
| `guest.nix`, `guest-base.nix` | the guest system (base shared with infra-space) |
| `agave/` | the self-hosted Agave instances, data in `instances.nix` (agave-fleet = Dave's, agave-roman = Roman's); a new one = an entry there plus the registry. `fleetRole` (agave-fleet alone) adds `agave-fleet-deploy.nix` |
| `<space>.nix` (geninf-space) | the space's own generators (`space-<name>-*`), credentials (`systemCredentials`: the guest's root only), repos cloned, forges |
| `forges.nix` | `space.forges.<host>` -> tea logins; `<name>-forge-cli.service` writes tea's config from the credential to `/run/<name>/tea/tea/config.yml` (tmpfs); skill `forge-prs-skill/` |
| `afk.nix` | afk in a guest: pinned settings (no web), keys from secretsDir |
| `client.nix`, `public.nix` | Dave's desktops: launchers, ssh aliases `<space>-<machine>`, pinned host keys, herdr machines, for every copy of every space AND infra-space |
| `public.nix` | registry + mesh addresses (no other machine's config) |
| `publish.nix`, `publish-guest.nix`, `publish-skill/` | web apps on the window 8000-8099 at https://<port>.<space>.davhau.fyi (som's nginx + the agents' serve login; guest `space-publish`, env, skill); owners in `registry.nix` -> pocket-id group `space-<name>` (nixosConfigurations.nix) |
| `test.nix` | `checks.x86_64-linux.spaces` (VM test; names machines: grep it on moves) |

No space is a fleet admin but agave-fleet (Dave's Agave, docs/agave.md):
root on every machine through its tunnel (`agave-tunnel.nix`,
`agave-root-access.nix`). agave-roman (docs/agave-roman.md: keys, import,
rotation) holds nothing of this fleet.

Token path, e.g. geninf-space: prompted generator `space-geninf-space-token-geninf`
(geninf-space.nix) -> `hyper.spaces.geninf-space.credentials.token-geninf` -> nspawn
credential -> `/run/geninf-space/secrets/token-geninf` -> forge-cli service ->
tea config on tmpfs.

Recipes:
- New space: registry entry (next index/port/uids, ladder in vault-ids.nix),
  `<name>.nix` with generators, import in `default.nix`'s list, generate
  `space-<name>-hostkey` before landing.
- Move: registry `machine`, `clan vars cp <old> <new> <gen>/<file>`, tar
  `/var/lib/spaces/<name>`, grep test.nix for the old machine.
- Rename: never regenerate keys; move values to the new generator names.
- Guest-only change: switches in place; credential/bind/nspawn change:
  restarts the container.

## infra-space: `modules/nixos/infra-space/`

Fleet-admin container on `members.nix` (som, amy; sshPort 2223).
`default.nix` host side, `guest.nix` guest (clan wrapper, secrets store
`~/clan-secrets`), `hermes.nix` its hermes (toolsets, `nixSkills`:
infra-space + nixpkgs-bump + hyperconfig-map; skills disabled list),
`hermes-skill/SKILL.md` the orchestrator skill, `nixpkgs-bump.nix` +
`nixpkgs-bump/` (SKILL.md, guard.sh, busy.sh), `dashboard.nix` (som),
`fleet-access.nix` (its root key on every machine), `age-recipients.nix`,
`gcroots.nix`, `test.nix`
(`checks...infra-space`).
