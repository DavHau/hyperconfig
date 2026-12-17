# Dave's self-hosted Agave (agave-fleet)

Dave runs his own Agave at https://agave.davhau.com and signs in as
`dave.davhau.com` (did:web:dave.davhau.com, his own PDS at
https://pds.davhau.com). The goal is a smooth handover: Agave takes over
managing the whole fleet (hyperconfig) step by step, and this Hermes'
fleet role (infra-space and its jobs) winds down. Dave stays in control
of what is installed and deployed at every step.

This replaces the first setup (space `agave-host`, input pinned to our
integration branch `davhau/self-hosted` with PRs A1-A8, W1-W2, its own
GitHub write key, a tenant key that was root on every machine). That
setup was never used and is gone: this one is built from upstream only.

## Upstream, as pinned

Agave `main` at 2ec52ecc (2026-12-16), from the public read-only mirror
https://git.geninf.io/agave/agave.git (no key needed). No releases or
tags exist upstream: the lock pins the commit and the weekly inputs bump
moves it. Sources: `SELF-HOSTING.md`, `module.nix`,
`template/modules/agave-tunnel.nix`, `internal/priv/remote.go`,
`internal/priv/remotecode.go`, `internal/priv/fleetmachines.go`,
`docs/specs/2026-10-26-editing-the-fleet-outside-agave.md` (Decisions,
Built).

What upstream gives a self-hoster now:

- **The server as a NixOS module** (`nixosModules.default`): the Go
  server, its privileged helper `agave-priv` (sudo), the agent (omp) as
  a tenant user `t-infra` in its own sandbox, LLM proxies that alone hold
  the model keys, a fence (nftables) around the tenant's traffic, ACME by
  itself or a certificate of ours, `tunnelTls` (the machines' ssh inside
  TLS on 443 beside the web UI). Also a clan service
  (`clan.modules.agave`); we use the NixOS module in a space instead
  (below: the clan service assumes clan's sshd on the machine itself).
- **Sign-in** with any atproto account; `signup = "allowlist"` and
  `admins` limit it to named DIDs; `defaultPds` for our own PDS.
- **Your own repository** (Settings > Code, merged as #889 on
  2026-11-24, #943 on 2026-12-10, #1941 on 2026-12-11): connect any git
  server over ssh by address and branch. Agave makes a deploy key in the
  tenant's home (a new one per Connect) and shows it; the owner adds it
  on GitHub. Every 2 minutes, before each message and after each turn
  Agave fetches every branch, merges the branch it was given into its
  working copy (never rebases, never force-pushes) and pushes its own
  commits to that branch. A push never deploys anything.
- **Use this repository's code**: offered while the instance has no
  computers. The fleet becomes exactly the repository's code (our
  flake.nix, clan, inputs and lock stay ours); Agave's template stays out
  and Agave installs nothing from it.
- **Computers from the repository**: every directory under `machines/`
  at HEAD becomes a computer card, offline until its tunnel connects.
  Agave reads each one's tunnel key from
  `vars/per-machine/<m>/agave-tunnel/id_ed25519.pub/value` and admits it
  for its tunnel login (restricted to the one socket forward). Our
  machines already have exactly these vars (generator `agave-tunnel`).
- **The tunnel** (`template/modules/agave-tunnel.nix`): each machine
  dials the instance and puts its own sshd on a socket inside the
  instance. Agave then shows it online and reaches it as `root@<name>`
  through that socket, with the tenant's ssh key.
- **Routines** (scheduled agent tasks, `add_routine`) and
  `confirm_action` before every deploy, reboot or other step that is
  hard to undo.

## Requirements, upstream, gaps

| Requirement | Upstream feature | Gap | Plan |
|---|---|---|---|
| Self-hosted, our primitives | NixOS module | uids 90000/90001 don't exist in a space's own user namespace (64k ids) | config: `mkForce` 59000/59001 (agave-fleet.nix) |
| Pinned upstream, unpatched | public mirror, flake input | none | input `git+https://git.geninf.io/agave/agave.git`, locked rev; no patch |
| Dave signs in, nobody else | atproto, `signup = "allowlist"`, `admins` | none | his did:web on his PDS (unchanged, `machines/som/atproto-pds.nix`) |
| Agave sees hyperconfig | Settings > Code + Use this repository's code | none | Dave connects it once (Dave's steps) |
| Agave sees every machine online | computers from `machines/`, tunnel keys from vars | none | upstream tunnel module on every machine (`modules/nixos/agave-tunnel.nix`) |
| Agave cannot write `main` (Hermes deploys `main` every night) | deploy key, one branch | a write deploy key can push to every branch | phase a: read-only key (Agave pushes nothing). Phase b: write key on branch `agave` plus a GitHub ruleset that refuses deploy keys everywhere but `agave` (Dave) |
| Nothing deploys without Dave | "a push never deploys"; `confirm_action` before deploys | Agave's tenant could deploy any machine whose root trusts its key | no machine trusts it before phase c (`hyper.infraSpace.fleetAccess.extraKeyFiles` stays empty) |
| Secrets only via clan vars | upstream keeps its tenant age key and deploy key in its home | deploy key is Agave's own, not a clan var | accepted: it is revocable on GitHub alone and reaches only the repo. Tenant ssh key and model key are clan vars (agave-fleet.nix) |
| Agave reads/writes our clan vars | `keys/*.age` recipients, `clan vars fix` (template fleets) | our clan takes recipients from `age-recipients.nix`, not `keys/` | phase c: add the tenant's age key there (Dave's go), like infra-space's |
| Deploy targets | `root@<name>` through the tunnel socket | som's `targetHost` is `root@som.d`, sgp's/nas'/cm-pi's are their own; Agave's ssh config matches `<name>` only | phase c: `deploy` through its tunnel by machine name; check `clan machines update <m>` resolves via the tunnel alias (one test) before turning on |
| Laptops never rebooted unattended | none (Agave asks before a reboot) | none in phase a/b (no root) | phase c: same `hyper.selfHeal.unattendedReboot = false` rule, plus AGENTS.md lines Agave reads |
| vit and som never reboot together (Tang pair) | none | Agave doesn't know the pair | phase c: AGENTS.md rule; Hermes' auto-deploy keeps the reboot guard until (d) |
| Nightly jobs (bump, deploy, security) | Routines | Routines run the agent; no lock, no build host limits | phase c/d, one job at a time, each proven next to Hermes' run before Hermes' is turned off |
| Commit shows the machine runs (Behind) | none (our A4 PR not merged) | Agave can't show "behind main" | not needed for (a)/(b); revisit upstream |

No patch is needed for phases a and b. Our old PRs: A1 (`nixosModules.fleet`)
is merged; A2/A3/A5 (repo mode by options) are superseded by Settings >
Code; A4 (Behind), A6, W1, W2, A7, A8 are not upstream and not needed now.

## The design

```
 browser ──443──> som public IPv4 ──SNI agave.davhau.com──> agave-fleet guest :443 (Agave ends TLS)
 every machine: agave-tunnel (ssh in TLS, ALPN agave-tunnel) ──443──> same route ──> guest sshd (t-infra-tun)
 agave-fleet ── outbound ──> Mullvad (git fetch from GitHub, TeamClaude, PDS, ACME)
 agave-fleet ── nix builds/fetches ──> som's nix-daemon
```

- **Where**: a named space `agave-fleet` on som (`hyper.spaces`,
  `modules/nixos/spaces/agave-fleet.nix`, registry index 4, ssh port
  2228, uids 1235/1236): our standard container with its own user
  namespace, confinement (no mesh, no LAN, no service of som but DNS),
  Mullvad egress, persisted snapshotted home, credentials as systemd
  credentials. Same front as before: som's SNI passthrough
  (`services.hyperhermes.slots.sniBackends`) for agave.davhau.com and
  `*.agave.davhau.com`, A records at the public IPv4. A space rather
  than a plain `containers.*` or the clan service: it is the one
  container shape whose isolation (userns, confine, untrusted nix
  client) is tested and reviewed, and Dave can ssh in (`agave-fleet-som`).
- **Agave**: upstream module, settings only. No marketplace, VM host,
  registry, use reports, installer, dongle updates or scans.
- **Keys** (clan vars of som, no prompts): `space-agave-fleet-hostkey`
  (its sshd; every tunnel pins it), `space-agave-fleet-teamclaude` (its
  TeamClaude client key; root-only credential, read by its LLM proxy),
  `space-agave-fleet-tenant-ssh` (the tenant's ssh identity, installed
  before Agave's setup, which keeps it; admitted by no machine yet).
- **Tunnels**: every machine but the installer runs upstream's tunnel
  module (`modules/nixos/agave-tunnel.nix`, with the quiet backoff we
  had). It only gives Agave a socket to each sshd; root logs in with no
  key Agave holds.
- **The repository**: GitHub DavHau/hyperconfig, through Agave's own
  deploy key (Dave adds it). Phase a read-only on `main`; phase b
  read-write on branch `agave`.

## Phases

### a. Agave up beside Hermes, read-only view (this change)

- Entry: som's three vars generated and committed FIRST (`clan vars
  generate som`: space-agave-fleet-{hostkey,teamclaude,tenant-ssh}); a
  machine evaluated before the host key's public value is in the repo
  gets no tunnel. Then every machine deployed, som last.
- Cleanup of the old setup at that deploy (orchestrator): on every
  machine `grep -c "agave-host tenant" /etc/ssh/authorized_keys.d/root`
  is 0 (laptops when they come online); on som `teamclaude-keys revoke
  agave-host` (static client keys stay live after their declaration
  goes), shred the old tenant and GitHub private keys left in
  /var/lib/nixos-containers/agave-host (root-on-fleet credentials, not
  Dave's data), delete the old vars `per-machine/som/space-agave-host-*`
  in the secrets store.
- Dave: (1) open https://agave.davhau.com/auth/login, sign in as
  `dave.davhau.com`; (2) Settings > Code: address
  `git@github.com:DavHau/hyperconfig.git`, branch `main`, Connect; add
  the shown key at GitHub > hyperconfig > Settings > Deploy keys, title
  "agave-fleet", **without** write access; Check; then "Use this
  repository's code".
- Expected: the Computers list shows som, vit, bam, nas, edi, sgp,
  cm-pi, amy, joy, installer; all but the installer come online within
  minutes of that (their tunnels retry with up to 5 min pause). Asking
  the agent "what runs on bam?" answers from the code.
- What it can't do: push (read-only key; its sync reports the failed
  push), log in to any machine as root.
- Rollback: Disconnect in Settings > Code and remove the deploy key; or
  `hyper.spaces.agave-fleet.enable = false` on som and drop the
  `agave-tunnel` importer instance.

### b. Agave proposes, Dave confirms, Hermes deploys

- Entry: (a) works for a week; Dave decides.
- Dave: (1) GitHub > hyperconfig > Settings > Rules > Rulesets > New
  branch ruleset "only agave for deploy keys": target all branches,
  exclude `agave`; rules Restrict creations, Restrict updates, Restrict
  deletions; bypass list: Repository admin (always). Plus a tag ruleset
  with the same rules. (2) Settings > Code: Disconnect, Connect with
  branch `agave`, add the new key **with** write access. (3) Test once:
  ask Agave to push to `main` (must be refused by GitHub).
- Then: Agave commits every change it makes to `agave`; Dave (or
  Hermes on his word) reviews and merges into `main`; Hermes deploys
  as today.
- Rollback: Disconnect and delete the key.

### c. Agave deploys, the nightly jobs move over

- Entry: (b) for some weeks, Dave's go per step.
- Steps, each its own reviewed change: the tenant's key admitted for
  root through the tunnels (`hyper.infraSpace.fleetAccess.extraKeyFiles`
  with `from="127.0.0.1,::1"`, outside the initrd); its age key as one
  more recipient in `age-recipients.nix` and `clan vars fix`; deploy
  target per machine through the tunnel alias; an `AGENTS.md` with the
  fleet rules (laptops never rebooted, vit/som never together, som last,
  secrets only through clan vars); then one job at a time as an Agave
  routine next to Hermes' (deploy, nixpkgs bump, inputs bump, security,
  job-doctor, weekly reviews), compared for a week, then Hermes' off.
- Rollback per step: revert that change.

### d. Hermes' fleet role off

- Entry: every job of (c) runs on Agave for a month without Hermes
  stepping in.
- infra-space's nightly jobs and fleet keys go (its age recipient, its
  root key on every machine), Hermes stays for Dave's other agents.
- Rollback: the reverted commits bring infra-space's jobs back.

## Status

| Step | Status |
|---|---|
| Research, gap table, design | done (2026-12-17) |
| agave-fleet space, tunnels on the upstream module, input on the mirror | landed, waits for deploy and vars |
| Old agave-host space, its keys, integration-branch input, old doc | removed in the repo; live cleanup at the deploy (Phases, a); home on som kept, Dave decides |
| Dave signs in and connects the repo read-only | waits for deploy |
| Phase b | waits for Dave |

## Where it lives

- input `agave`: `flake.nix`.
- the space: `modules/nixos/spaces/agave-fleet.nix`, registry
  `modules/nixos/spaces/registry.nix`.
- the tunnel: `modules/nixos/agave-tunnel.nix` (importer instance
  `agave-tunnel` in `modules/flake-parts/nixosConfigurations.nix`).
- the PDS: `machines/som/atproto-pds.nix`, `modules/nixos/atproto-pds`.
- test: `checks.x86_64-linux.spaces` (Agave answers HTTPS and the
  tunnel's ssh through the SNI front, keys root-only, the tenant key
  from the clan var).
