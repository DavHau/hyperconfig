# Dave's self-hosted Agave (agave-fleet)

Dave runs his own Agave at https://agave.davhau.com and signs in as
`dave.davhau.com` (did:web:dave.davhau.com, his own PDS at
https://pds.davhau.com). Agave itself only knows atproto sign-in; the
PDS's login page then offers "Pocket ID" (OIDC SSO to id.davhau.com, his
passkey). The PDS account has no password at all (Dave: "I don't want a
password ... better authenticate through pocketid";
`machines/som/atproto-pds.nix`). Since 2026-12-17 (Dave: "a fully functional
setup with agave deploying directly to my machines ... make sure the
repo is properly synced between agave and this hermes so I can keep
using both") Agave manages and deploys the whole fleet, side by side
with this Hermes' infra agent. Both change hyperconfig and both deploy;
the rules below keep them from undoing each other.

This replaces the first setup (space `agave-host`, input pinned to our
integration branch `davhau/self-hosted` with PRs A1-A8, W1-W2, its own
GitHub write key, a tenant key that was root on every machine). That
setup was never used and is gone: this one is built from upstream, with
one small patch of ours ("Upstream, as pinned").

It is one of two entries of the shared module `modules/nixos/spaces/agave`
(the other: Roman's, docs/agave-roman.md, which also has the module's
parts, key rotation, import and backup). Only the fleet role below is this
instance's alone.

## Sign-in security and recovery

- The PDS's SSO is browser-bound (patched tranquil,
  `modules/nixos/atproto-pds/tranquil-sso-browser-binding.patch`): an
  SSO sign-in started in one browser cannot be finished or approved in
  another, so a link someone else started gets them nothing. The
  pocket-id client `atproto-pds` asks for the passkey on every sign-in
  (`requiresReauthentication`), even with a live id.davhau.com session
  (pocket-id skips it only within a minute of a passkey sign-in there).
- Agave keeps working while id.davhau.com is down: its refresh token
  stays valid. Only a NEW sign-in needs Pocket ID.
- **Pocket ID down for good, or Dave's pocket-id user recreated (new
  id), and a new sign-in is needed** (root on the fleet, i.e. this
  infra agent):
  1. Recreated user: read the new id at id.davhau.com (admin, Users) or
     on edi via the admin API, set it as `ssoSubject` in
     `machines/som/atproto-pds.nix`, land, deploy som. Done.
  2. Pocket ID unusable: in `machines/som/atproto-pds.nix` drop
     `passwordless = true;` (keep `ssoSubject`), land, deploy som (the
     accounts unit gives the account the random var
     `atproto-pds-dave-password`).
  3. `clan-secret-prompt som atproto-pds-dave-password password` (Dave
     types a password of his choice), deploy som: the unit writes it and
     revokes the old sessions and grants (Agave signs in again).
  4. Once Pocket ID is back: restore `passwordless = true;` and deploy.
  A one-off without a deploy: on som, `runuser -u tranquil-pds -- psql
  -d tranquil-pds` and fix `external_identities.provider_user_id` (the
  next deploy's accounts run pins it back to the config).

## A computer that keeps dropping out

The conversation hears of an outage after 5 min; the card shows each one.
First the computer's own `journalctl -u agave-tunnel`: a restart, sleep or
an ssh that leaves by itself is local. Then compare the machines, whose
tunnels (but sgp's) all cross the internet to sgp's public IPv4 and from
there som's WireGuard link: gaps on all of them at once are som's side (a
deploy, a load peak), gaps on one alone point at its path to sgp.
yggdrasil's own connection between the two (`journalctl -u yggdrasil`,
"Disconnected") is a second witness that shares neither Agave nor ssh.

nas's drops of 24, 25 and 27 December 2026: 247 gaps over 45 s in four
blocks of 1.5 to 7 hours, bam and edi one each; nas-sgp's yggdrasil link
down 143 times in the same blocks, nas-edi's 2; nas's LAN and its pings to
1.1.1.1 and 8.8.8.8 without loss, no deploy or link event at the start.
Most likely the route between nas's provider and sgp's; which hop can't be
told from the two ends.

## Two deployers

**One truth: GitHub's `main`.** Both agents commit to
github.com:DavHau/hyperconfig `main` and nothing else.
- Hermes: jj workspaces, rebase onto main, fast-forward push (as
  always). The nightly bumps push there too.
- Agave: its working copy syncs with `main` every 2 minutes and before
  each message (upstream: fetch, merge, push, never force, never
  rebase), also while a card waits for Dave (our patch, below). Its
  deploy pushes its own commits first (fast-forward).
- **Who deploys what.** Hermes' nightly `auto-deploy` (04:30) and its
  interactive deploys ship main, whoever wrote it, to every machine.
  Agave deploys its own commits (and whatever Dave asks it to); it does
  not offer deploys of commits it merely merged in from others
  (`skills/fleet-deploy`, "After a merge"; upstream's merge notice says
  to, our patch defers it to the repository's rules). Before any offer
  it asks `agave-fleet-behind` which machines lack the commit (their
  guard's high-water mark). A deploy of a machine that already runs
  that main or a newer one is a no-op before any lock, build or write
  (`auto-deploy`'s `UP-TO-DATE` / `SKIPPED-NEWER`, exit 10), so a stale
  confirm card changes nothing.
- Why not a branch `agave` that Dave merges: Dave wants Agave to deploy
  directly, and a deploy may only ship what is on main (below); a
  second branch would only add merges he must make by hand.
- Dave's force-pushes: Agave's working copy would otherwise merge the
  rewritten main and push the dropped commits back. Every GitHub ssh
  connection of Agave's tenant passes `agave-fleet-gate`: when main no
  longer contains what it saw last, the gate closes (no sync fetches or
  pushes), `agave-fleet-follow-main` moves the working copy onto the new
  main with Agave's own commits on top (old state at
  `refs/agave/before-force-push`), and the gate opens again. A conflict
  keeps it closed with a note the agent reads. Hermes' workspaces rebase
  onto the new main as they always did.

**The deploy guard lives on each machine** (`fleet-deploy-guard`,
`modules/nixos/fleet-deploy-guard`, every machine via common.nix), so it
holds whichever tool deploys:
1. A deploy claims the machine before writing anything to it (vars,
   profile, boot entry): the revision must be on GitHub's main (a
   treeless fetch of the public repo) and descend from the last revision
   claimed there; after a force-push of main, only main's new tip. A
   lease keeps the other deployer off the machine while one deploys.
2. The pre-switch check refuses any system but the running one or the
   one the latest claim named. A stale tree, a bare `clan machines
   update`, an older main: never activated.
3. Escapes for a person who means it: `fleet-deploy-guard allow
   <toplevel> <why>` (one hour), or `NIXOS_NO_CHECK=1`.

**One deploy tool, the same rules.** Agave's `clan machines update`
(what its `agave-recipes deploy` runs) is `agave-fleet-deploy`: push,
then Hermes' own `auto-deploy` (`modules/nixos/infra-space/auto-deploy`,
built for Agave with its checkout, remote and the tunnels' host names).
So both deploy main the same way: build, copy, verify the closure,
claim, vars, switch; servers whose kernel/initrd/modules/params change
get a clean reboot only when their disk unlocks on its own; laptops
(amy, joy) are switched, or get main as their next start when a live
switch is refused (`auto-deploy apply <m> boot`), never rebooted; the Tang pair vit <-> som
is never down together (the rebooting deployer holds the peer's lease
for 3 h, so the other one can't reboot it meanwhile); som last and
detached. Hermes deploys through `deploy-parallel.sh` (claims each
machine first) and the nightly `auto-deploy`.

What each agent sees when the other was faster: `already has a newer
main` / `SKIPPED-NEWER` = fine, nothing to do; `BUSY` = the other one is
deploying that machine right now, it waits up to an hour.

**Root.** Agave's tenant key (som's var `space-agave-fleet-tenant-ssh`)
is root on every machine with the tunnel, as `from="127.0.0.1,::1"`
(`modules/nixos/agave-root-access.nix`): only through its tunnel, never
in an initrd (no disk unlock). Every localhost sshd login is key-only,
so Agave's container can't password-log in anywhere (Roman's LAN
password login on nas is unchanged).

**Secrets.** Agave's age identity is som's var
`space-agave-fleet-tenant-age` (a classic X25519 key: age refuses to mix
post-quantum and classic recipients); its public half is a recipient in
`modules/nixos/infra-space/age-recipients.nix`, every machine's key was
re-encrypted with `clan vars fix`. Agave checks out the encrypted store
(DavHau/hyperconfig-secrets) at `~/clan-secrets` with the shared deploy
key `infra-space-secrets-github`, kept level with GitHub by the same
`clan-secrets-sync` as infra-space; its `clan` runs every write between
a pull and a push under the store's lock.

**GitHub access without a new key.** Upstream's Settings > Code makes a
new deploy key per Connect for the owner to add on GitHub; the fleet has
no credential that can add one (no API token, only deploy keys). So
Agave uses the existing write deploy key of DavHau/hyperconfig (shared
var `infra-space-github`, Hermes' own): `agave-fleet-remote-key` puts it
where Agave's sync reads it (`~/.ssh/fleet-remote`) and puts it back
whenever a Connect writes a new one. Nothing for Dave to click.

**Agave's knowledge.** `.omp/skills` links to the repo's `skills/`:
`fleet-deploy` (the rules above, for the agent) and `hyperconfig-map`.
`AGENTS.md` points at both.

### Secrets store conflict

Both agents and Dave write the store. A conflicting var (written on two
sides at once) stops `clan` with "refusing to run on a secrets store out
of sync": in `~/clan-secrets`, `git status`, keep GitHub's side for the
file (`git checkout --theirs`), regenerate the var, push. Same runbook
as infra-space's (its skill, "Secrets store conflict").

## Upstream, as pinned

Agave `main` at b3c56771 (2026-12-27), from the public read-only mirror
https://git.geninf.io/agave/agave.git (no key needed). No releases or
tags exist upstream: the lock pins the commit and the weekly inputs bump
moves it. Never lock an older commit: a server refuses a database newer
than itself. Patched in one place (`modules/nixos/spaces/agave/patches`,
the server package of every instance; check `agave-patches` runs upstream's
Go suite on it): the repository sync no longer waits for a turn that
only waits on a member's card (one unanswered confirm card stopped the
sync from 2026-12-18 03:40 for two days), the merged-commits notice
defers deploy offers to the repository's rules, and what Agave asks a
computer over ssh runs in `/bin/sh` whatever root's login shell is (fish on
amy, som and vit: no facts and no usage from them before), and a computer's
outage reaches the conversation only after 5 min (its card at once). A bump that conflicts
with the patch fails the build: re-cut or drop it (upstream may have
fixed it). Sources: `SELF-HOSTING.md`, `module.nix`,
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

| Requirement | Upstream feature | Gap | How we close it |
|---|---|---|---|
| Self-hosted, our primitives | NixOS module | uids 90000/90001 don't exist in a space's own user namespace (64k ids) | config: `mkForce` 59000/59001 (agave/guest.nix) |
| Pinned upstream, minimal patches | public mirror, flake input | a pending card held the repository sync | input `git+https://git.geninf.io/agave/agave.git`, locked rev; one patch (agave/patches) |
| Dave signs in, nobody else | atproto, `signup = "allowlist"`, `admins` | none | his did:web on his PDS (`machines/som/atproto-pds.nix`) |
| Agave works on hyperconfig | Settings > Code + Use this repository's code | needs a deploy key Dave would add on GitHub | the existing write deploy key (var infra-space-github), put in place by agave-fleet-remote-key |
| Agave sees every machine online | computers from `machines/`, tunnel keys from vars | none | upstream tunnel module on every machine (`modules/nixos/agave-tunnel.nix`) |
| Agave is root on every machine | `ssh root@<name>` through the tunnel socket | no machine trusted its key | `agave-root-access.nix`: tenant key, `from="127.0.0.1,::1"` |
| Agave decrypts the vars | `keys/*.age` recipients (template fleets) | our clan takes recipients from `age-recipients.nix` and an external store | its age var as a recipient, `clan vars fix`; store checkout + clan wrapper (agave-fleet-deploy.nix) |
| Deploys follow the fleet's rules | `agave-recipes deploy` = bare `clan machines update`, reboots on its own when inhibited | no reboot-needed rule, no laptop/Tang/som-last rules, no coordination with Hermes | `clan` wrapper: `machines update` = push + Hermes' `auto-deploy`; the on-machine guard |
| Neither agent rolls back the other | none | none upstream | `fleet-deploy-guard` (claims, high-water mark, lease, pre-switch check) |
| Force-pushes of main by Dave | merge sync, never force | merging a rewritten main brings dropped commits back | `agave-fleet-gate` + `agave-fleet-follow-main` |
| Agave's agent knows the rules | skills from `.omp/skills` | none | `.omp/skills -> skills/`, `skills/fleet-deploy` |
| Evaluating som in the agent's sandbox | 4 GB per sandbox unit | som's eval needs ~7 GB | drop-in: agave-agent.service MemoryMax=16G |

## The design

```
 browser ──443──> som public IPv4 ──SNI agave.davhau.com──> agave-fleet guest :443 (Agave ends TLS)
 every machine: agave-tunnel (ssh in TLS, ALPN agave-tunnel) ──443──> same route ──> guest sshd (t-infra-tun)
 agave-fleet ── outbound ──> Mullvad (git fetch from GitHub, TeamClaude, PDS, ACME)
 agave-fleet ── nix builds/fetches ──> som's nix-daemon
```

- **Where**: a named space `agave-fleet` on som (`hyper.spaces`,
  `modules/nixos/spaces/agave`, registry index 4, ssh port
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
  before Agave's setup, which keeps it; root on every machine through
  the tunnels), `space-agave-fleet-tenant-age` (its age identity, a vars
  recipient).
- **Tunnels**: every machine but the installer runs upstream's tunnel
  module (`modules/nixos/agave-tunnel.nix`, with the quiet backoff we
  had). It gives Agave a socket to each sshd, where root admits Agave's
  tenant key (from localhost only). Its ssh reads no ssh_config: our
  desktops' multiplexing defaults (`modules/nixos/ssh.nix`) sent it to the
  background, and the tunnel was cut every 5 min (check `agave-tunnel`).
- **The repository**: GitHub DavHau/hyperconfig `main`, read-write,
  with the fleet's existing deploy key ("Two deployers").

## History

The first plan (phases a-d: read-only, then a branch `agave` Dave
merges, then deploys, then Hermes' fleet role off) was replaced on
2026-12-17 by the two-deployer design above on Dave's word. Hermes' fleet
role stays for now; moving its nightly jobs to Agave routines is open.

## Status

| Step | Status |
|---|---|
| agave-fleet space, tunnels, upstream input | live since 2026-12-17 |
| Dave's sign-in (owner session) | done 2026-12-17 (by infra) |
| Deploy guard on every machine, Hermes' tools claim | landed, waits for deploy |
| Agave root via tunnels, age recipient, secrets checkout, deploy tool, force-push gate | landed, waits for deploy |
| Repo connected in Agave (Settings > Code, branch main) | after the deploy (post-deploy script) |
| Hermes' nightly jobs as Agave routines | open |

## Where it lives

- input `agave`: `flake.nix`.
- the space: `modules/nixos/spaces/agave` (`instances.nix`), registry
  `modules/nixos/spaces/registry.nix`.
- the tunnel: `modules/nixos/agave-tunnel.nix` (importer instance
  `agave-tunnel` in `modules/flake-parts/nixosConfigurations.nix`).
- the PDS: `machines/som/atproto-pds.nix`, `modules/nixos/atproto-pds`.
- deploys: `modules/nixos/spaces/agave-fleet-deploy.nix` (+ `-deploy.sh`,
  `-gate.sh`, `-follow-main.sh`), the guard
  `modules/nixos/fleet-deploy-guard`, root `modules/nixos/agave-root-access.nix`,
  Agave's skill `skills/fleet-deploy`, which machines lack a commit
  `agave-fleet-behind` (`-behind.sh`).
- upstream patches: `modules/nixos/spaces/agave/patches`.
- health alert `agave-instance-down` (every instance answers on its name):
  probe in `modules/nixos/spaces/agave/default.nix`, every 2 min.
- sync probe's host side: `modules/nixos/spaces/agave-fleet-sync-metrics.nix`.
- sync alert: probe `modules/nixos/spaces/agave-fleet-sync-metrics.sh`
  (in the guest, as the tenant; som's `agave-fleet-sync-metrics` timer,
  every 5 min), rule `agave-fleet-sync-stale` in
  `modules/nixos/monitoring-alerts.nix` (critical: main has a commit the
  working copy lacked for an hour, the force-push gate closed for an
  hour, or the probe stale for 30 min).
- tests: `checks.x86_64-linux.spaces` (Agave answers HTTPS and the
  tunnel's ssh through the SNI front, keys root-only, the tenant key
  from the clan var), `fleet-deploy-guard` (claims, leases, older
  revisions, force-push), `agave-fleet-access` (VM: root from the tunnel
  only, localhost key-only with Roman's LAN password intact, the guard as
  a real pre-switch check), `agave-fleet-sync` (force-push gate,
  follow-main, the deploy's push-first step, the no-op deploy of a
  machine that has main, `agave-fleet-behind`, the sync probe),
  `agave-patches` (upstream's Go suite on the patched server: sync while a
  card waits, not while the agent works; every remote command through
  fish; short outages stay out of the conversation).
