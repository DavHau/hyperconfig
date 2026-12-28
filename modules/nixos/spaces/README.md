# Named agent spaces

`hyper.spaces.<name>`: a NixOS container per job, built like infra-space
(`../infra-space`) but, agave-fleet aside, with none of its fleet rights. Three:
`geninf-space` on som and amy (a container on each, separate homes, the
same shared keys), and the self-hosted Agaves on som, both from `./agave`:
`agave-fleet`, Dave's, which deploys this fleet (docs/agave.md,
`./agave-fleet-deploy.nix`), and `agave-roman`, Roman's, which has nothing
of this fleet (docs/agave-roman.md). Design and isolation: `./default.nix` (host side
`./host.nix`, shared with infra-space; guest `./guest.nix` on
`./guest-base.nix`, also infra-space's base).

| space        | ssh                        | user         | veth             | TPM | own keys (shared clan vars) |
|--------------|----------------------------|--------------|------------------|-----|-----------------------------|
| geninf-space | `[som's/amy's ygg address]:2224` | geninf-space | 10.235.0.4/30, fd23:5ace:0:1::/64 | yes | root-ssh, root-ssh-agave, git-geninf, git-clan-lol, zero-age, token-geninf, token-clan-lol |
| agave-fleet  | `[som's ygg address]:2228` | agave-fleet | 10.235.0.16/30, fd23:5ace:0:4::/64 | no | teamclaude-key, tenant-ssh, tenant-age, the fleet's two GitHub keys, for Agave's units only (`systemCredentials`) |
| agave-roman  | `[som's ygg address]:2229` | agave-roman | 10.235.0.20/30, fd23:5ace:0:5::/64 | no | teamclaude-key, tenant-ssh, tenant-age, key-nas, for Agave's units only |

Homes persist per machine at `/var/lib/spaces/<name>/home` (not
synced). Its web apps are published from som only. amy's copy is the
herdr machine / ssh alias `geninf-space-amy` (`./public.nix`). Dave's admin keys
log in. On amy (Dave's desktop), the launcher "geninf-space space" and
the herdr machine `geninf-space` (`./client.nix`) appear once the host
key is generated; entries of retired spaces leave Dave's herdr at the
next switch (`./herdr-space-machines.py`).

The copies of a space on different machines reach each other: from
inside geninf-space on som `ssh geninf-space-amy`, on amy `ssh
geninf-space-som` (alias `<space>-<machine>` per sibling, the sibling's
host key pinned). They log in as the space's user with the space's
shared `space-<name>-root-ssh` key, which every copy authorizes; the
host lets the guest through to exactly the siblings' ssh forwards
(`[<ygg address>]:<sshPort>`, `siblingForwards` in `./host.nix`), the
rest of the mesh stays refused. Generic for every space with more than
one machine and a shared root-ssh var (`./default.nix`).

geninf-space clones every repository of the generational-infrastructure
org on git.geninf.io that davhau-gi-bot sees (listed from the API every
15 min, new ones included; `space.orgCheckouts`, `./guest.nix`).

## Web apps: https://<port>.<space>.davhau.fyi/

Anything the space's user listens on at `0.0.0.0:<port>` (or the
guest's veth address), port 8000-8099, is
`https://<port>.<space>.davhau.fyi/`, e.g.
https://8095.geninf-space.davhau.fyi/, with no command per port. Dave
opens the link and signs in with pocket-id (once per port host, later
silently); only the space's `owners` (`./registry.nix`, default dave;
option `hyper.spaces.<name>.publish.accounts`) get through, anyone else
gets 403.

- An app that binds 127.0.0.1 only: give it `--host 0.0.0.0` /
  `--bind 0.0.0.0` / `HOST=0.0.0.0` (most dev servers), or run
  `space-publish <port>` beside it (socat from the veth address to
  127.0.0.1, until Ctrl-C; prints the URL). `space-publish` alone lists
  what listens in the window.
- The agents learn it from the `space-publish` skill
  (`./publish-skill/SKILL.md`), `$SPACE_PUBLIC_URL_TEMPLATE` and
  `$SPACE_PUBLISH_PORTS` in every session, and the motd.
- Path: som's nginx (`./publish.nix`, one vhost per space, the hermes
  agents' serve-port login `oauth2-proxy-serve` and its pocket-id client
  `hermes-serve`, which got the callback pattern and the group
  `space-<name>`; wildcard cert and DNS `*.<space>.davhau.fyi`) ->
  `http://10.235.0.<4i+2>:<port>`. The host's output gate lets only
  nginx's uid (and root) into the guest's window; the guest admits only
  the host's veth address. Ports outside the window are not published.
- Fallback without the browser login: ssh port forwarding from Dave's
  machine, e.g. `ssh -L 8095:127.0.0.1:8095 geninf-space-som`, then
  http://127.0.0.1:8095/ (the guest's sshd allows TCP forwarding,
  sshd's default).

## USB ports: `usbPorts`

geninf-space gets one physical socket per machine (both of its ports,
`./geninf-space.nix`). Everything plugged in there goes into the guest
(`./usb-ports.nix` has the details):

- **Network:** an adapter on the port is the guest's, with no filter.
  This host's firewall never sees that traffic, and the guest's root can
  add any address or route over it. Listing a port grants the guest
  unfiltered network through whatever is plugged in. The guest's DHCP on
  it gets an address only; a hostile netmask can't take its internet
  (prefix routes shorter than /16 are ignored). An adapter that drops
  back to the host is renamed `spusb<N>`, kept down and unmanaged.
- **Keyboards and mice:** the host's kernel ignores them (no typing on
  the console, no Ctrl-Alt-Del, SysRq or power key); the guest reads
  their raw reports through hidraw.
- **Disks:** the host doesn't probe them (no automount, no LVM or md
  activation); the guest has raw write access.
- A container restart, including a reboot or poweroff from inside the
  guest, hands everything over again.

## A Pebble watch: `pebbleWorkshop`

`hyper.spaces.<name>.pebbleWorkshop.enable` gives a space the command
`pebble-workshop` (`../pebble-workshop`, the package infra-space uses too):
faces, apps and firmware are built and tried on an emulated watch inside the
guest and put on its owner's watch through the guest's own `pebblectl`. No
deploy of this host is part of that. On for agave-roman.

- The project, his faces and notes are his files (`~/fleet/pebble`,
  `pebble-workshop init`). The package, its example and the skill come from
  here and follow every deploy; none of them overwrites a file of his.
- Limits: `cpus` for the whole container, its `memoryMax` with 2 GB of swap,
  and `quota` (12G) for `/var/lib/pebble-firmware`, a dataset of its own
  without backup. Its home and the store have none.
  Compiling runs in the guest, not on this host's nix-daemon.
- About 340 MB in this host's store. A firmware build fetches another 4.6 GB
  of compiler, only when he makes one.

## History

The gi-infra and agave spaces ran on amy until 2026-11-10 and moved to
som with their keys: each var copied with `clan vars cp amy som
<generator>/<file>` (the keys are registered at the forges and in the
other clans, so they were not regenerated; the comments still say
`@amy`), the homes copied over.

On 2026-11-11 they were merged into geninf-space: gi-infra's registry
slot (index 1, port 2224, uids 1205/1206) and its keys, renamed
`space-gi-infra-*` -> `space-geninf-space-*` by moving the store
directories (per-machine secrets are encrypted to the machine's key, not
to the generator's name; public values unchanged), agave's root key
kept as `space-geninf-space-root-ssh-agave` (agave-infra's `adminKeys`
lists it as davhau-agave-space). agave's slot (index 2, port 2225,
uids 1207/1208) is retired, never reused. davhau-agave-bot and its key
and token are gone; davhau-gi-bot covers every org repository. Both
homes were merged into geninf-space's (the second copy of a repository
as `<repo>.from-agave`, agave's dotfiles as `*.from-agave`, afk session
paths rewritten to /home/geninf-space).

agave-host (index 3, port 2226, uids 1220/1221; Dave's first self-hosted
Agave, on our patched integration branch) was replaced by agave-fleet in
2026-12 (docs/agave.md) and is retired too, its keys deleted; its home
on som, /var/lib/spaces/agave-host, stays until Dave says it can go.

Moving a space again works the same way: point ./registry.nix at the
new machine, enable it there, `clan vars cp` every `space-<name>-*`
var while the old machine still declares them, copy
`/var/lib/spaces/<name>` with the container stopped, then disable it
on the old machine.

## Keys: where each public value goes

`clan vars get som <generator>/id_ed25519.pub`:
- `space-geninf-space-root-ssh`: gi-infra repository, `clan.nix`
  `orgAdminKeys` (root on every gi machine) and, for the clan-lol
  machines, `clan-lol/modules/admins.nix`; also its age recipients.
- `space-geninf-space-root-ssh-agave`: agave-infra, `clan.nix`
  `adminKeys` (as `davhau-agave-space`, there already). agave-infra
  appends plain ssh-ed25519 admin keys to its age recipients, so it
  decrypts agave-infra's vars:
  `AGE_KEYFILE=/run/geninf-space/secrets/root-ssh-agave clan vars ...` in
  ~/agave-infra (AGE_KEYFILE defaults to root-ssh). To retire it, add
  root-ssh to agave-infra's `adminKeys` instead
  (`davhau-geninf-space = "<root-ssh's public key>";`), `clan vars fix`
  and deploy there, then drop the credential here.
- `space-geninf-space-git-geninf`: davhau-gi-bot on git.geninf.io (team
  bots-write, every repository of the org).
- `space-geninf-space-git-clan-lol`: davhau-clan-bot on git.clan.lol.
- `space-geninf-space-zero-age`: zero/project-zero, `clan.nix` `agents`
  (as `davhau-geninf-space`), then `clan vars fix` there (re-encrypts
  the store to it) by someone who decrypts already (Dave's
  davhau-sbox key on amy). Used only as age identity:
  `AGE_KEYFILE=/run/geninf-space/secrets/zero-age` in
  ~/project-zero/.env.

agave-fleet has no key to register anywhere: its host key is pinned by
every machine's tunnel and its tenant key admitted for root
(`../agave-root-access.nix`), both from the repo. Where agave-roman's go:
docs/agave-roman.md, "Keys".

agave-infra's machines' host keys are pinned from its `openssh` vars
(`./geninf-space.nix`); update them there when a machine is added.

## Pull requests

`tea` in the space has a login per forge (`tea logins list`):
davhau-gi-bot on git.geninf.io and davhau-clan-bot on git.clan.lol, with
the tokens of the prompted vars `space-geninf-space-token-*` (`clan vars
generate som --generator <name>` to set or rotate one; the space
restarts). The config with the tokens is written to the guest's /run at
boot, never to the home (`./forges.nix`). The agents' how-to is the
`forge-prs` skill (`./forge-prs-skill/SKILL.md`). After a deploy, in the
space: `space-forge-check` (each token authenticates as its bot; the
repositories it can push to).

CI logs on https://ci.geninf.io (nixbot): `nbo` in geninf-space with
davhau-gi-bot's nixbot token (`bnix_...`, made at
https://ci.geninf.io/settings after the Gitea login; Gitea tokens are not
accepted), the prompted shared var `space-geninf-space-token-ci`,
credential `token-ci`. Off until set (`hyper.geninfSpace.ciToken`,
`./geninf-space.nix`): set the option's default to true, then `clan vars
generate som --generator space-geninf-space-token-ci` (one shared value
for som and amy), commit, deploy both; the space restarts.

## Adding a space

An entry in `./registry.nix` (next free index, port, uid pair; never a
retired one; ids in `../vault-ids.nix`), a module like
`./geninf-space.nix` imported by `./default.nix`,
`hyper.spaces.<name>.enable` on its machine, then `clan vars generate
<machine>` (no prompts but the tokens).
