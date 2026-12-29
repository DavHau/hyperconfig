# Roman's NixOS container slot on nas

Dave (2026-12-06): Roman gets a NixOS container slot on nas for his stuff,
where he can install freely; his ssh lands in that container instead of his
plain Linux account. Everything migrated, switch prepared to be fast.
Dave (2026-12-07): one unified way of handling container slots on every
machine: nas declares it exactly like som's slots.

Code: `machines/nas/container-slots.nix` (slot data only; the switch is
`live` in `machines/nas/container-slots-data.nix`), the guest's own config
in `machines/nas/slots/roman/` (seeded into the slot's `/etc/nixos` and as
its first system only; since 2026-12-07 Roman's Agave owns the system:
"Agave owns the slot's system" below). Every mechanism is a generic
option of hyperhermes `container-slots` / `container-slots-storage`, usable
on any machine (header of `hyperhermes/modules/container-slots.nix`).

## Design

| What | Before | After (live = true) | Generic option |
|---|---|---|---|
| Roman's shell | account `roman` on nas | slot `roman` (lan mode, id 1), Roman is `roman` (wheel) there | `slots.roman` |
| Addresses | nas 192.168.20.2 | slot 192.168.20.12 (static in the guest), fd99:a769:4eae::5107:1 | `ipv4Address` |
| Home | `/pool11/enc/data/home/roman` | `/home/roman` in the slot, dataset `pool11/enc/slots/roman` (refquota 2T, sanoid `enc`, recursive on `pool11/enc/slots`); scratch `pool11/enc/slots-scratch/roman` (not snapshotted). Old path is a link inside the slot. | `storage` (`rootParent`, `scratchParent`), `storage.imports` |
| Encrypted pool | - | the slot never starts on a plain directory (`required`, implied by imports), starts with `automount.service`; automount fails unless the root is mounted (encGuard.mounts) | `storage.required`, `startedBy` |
| Public ssh (casa Fritzbox forwards :22 to nas) | nas sshd | DNAT of tcp/22 for nas from non-private sources on br0 to the slot; the slot routes v4 via nas | `forwardPorts` |
| Hermes agent on som (`ssh nas`) | roman@nas zt-eu | roman@slot ULA, pinned slot key (`roman-slot-ssh-host` var), same key + `from=` | `hostKeyFile`, `managedFiles` |
| Agave instance 18 | `ssh -F ~/.ssh/nas_config nas` | unchanged command (DNAT); known_hosts needs the slot key | |
| Laptop / KDE sshfs | password | password in the slot (hash as credential) | `credentials` |
| filebrowser (daten.roman.bruch-bu.de) | on nas as roman | in the slot as roman, behind the slot's own nginx with its login; port 8501 rejected for everybody on nas and the LAN (output and forward reject incl. bridged frames: br_netfilter + pinned sysctls) | `hostOnlyPorts` with no users |
| roman's nas account | login | locked: no password/keys, nologin, `DenyUsers roman`, linger off | (nas glue) |

Why these choices:
- **Data inside the slot's root dataset**, not a share: the root is
  idmapped, guest uid 1002/gid 100 = nas's, so files keep their on-disk
  owner. His home was a directory in the shared `pool11/enc/data`, so no
  `zfs rename`: copy (pre-copy while live, final delta at cutover).
- **Root in the slot is not root on nas**: user namespace (uid base
  0x60010000). A setuid-root file made in the slot is setuid-root on disk:
  `/var/lib/nixos-containers` is 0700 root (module-wide tmpfiles rule) and
  nothing on nas serves the slot's tree to a host user (the file browser
  runs inside); `--back` strips setuid, xattrs, ACLs, devices.
- **Import safety** (`slot-storage-import`): copies from a fresh snapshot
  of the source dataset (nothing can change it, links in it refused), only
  with the slot stopped, refuses any symlink on the guest path (top-down),
  kills and refuses while the owner uid has host processes (--final,
  --back), and the slot is held (no start) until `--final`.
- **The cutover switches nas's NIC into a bridge**: never live; the
  cutover generation is booted.

## Status

| Step | State |
|---|---|
| generic options (forwardPorts, hostOnlyPorts, ipv4Address, startedBy, initialSystem/Config, storage.required, storage.imports + `slot-storage-import`) | on main |
| nas slot declared like som's, `live = false` (nas unchanged but the removed `roman-slot` tool) | on main |
| cutover commit (`live = true`, som `ssh nas` to the slot, skill line) | bookmark `roman-nas-slot-cutover` |
| pre-copy by the old `roman-slot preseed` (2026-12-07) into `pool11/enc/slots/roman/home/roman` | reused: same dataset, same path; the next copy is a delta |
| cutover | waiting for the parent (runbook) |

## Runbook (parent; root on nas, root's shell is fish: use `bash -c`)

0. Var `roman-slot-ssh-host` exists (generated with the first version).
   Deploy main to nas (removes the old tool, nothing else).
1. Pre-copy (live, nothing visible to Roman). The tool comes with the
   live generation, so before the cutover run it from the built cutover
   toplevel `$T` (`nix build` of the bookmark's nas toplevel, copied to
   nas):
   `systemd-run --unit=slot-import-roman --collect -E SLOT_STORAGE_CONF=$T/etc/container-slots/storage.json $T/sw/bin/slot-storage-import roman`
   (`journalctl -u slot-import-roman`). It creates/mounts the root dataset
   and rsyncs from a snapshot (delta on top of the earlier pre-copy).
   Once: `zfs inherit com.sun:auto-snapshot pool11/enc/slots/roman` (the
   old tool set it, so zfstools snapshots it besides sanoid).
2. Pin the new key on the clients ahead of time (both keys valid):
   Agave instance 18: append `nas.bruch-bu.de <slot key>` to
   `~/.ssh/nas_known_hosts` (`scripts/agave-member-run.sh 18 --instance-only t-infra`);
   Roman's laptop computer-a: the slot key for `daten.roman.bruch-bu.de`
   and `nas.bruch-bu.de` in `~/.ssh/known_hosts` (`agave-member-run.sh 18 computer-a`).
3. Cutover (~3-5 min down): land the bookmark on main, copy nas's
   toplevel, `switch-to-configuration boot`, step 1 once more, reboot nas,
   wait for automount, then `slot-storage-import roman --final` (kills
   Roman's host processes, last delta, starts the slot, waits for its
   sshd); deploy som (its `ssh nas` alias + skill).
4. Verify: from som as roman `ssh nas 'id; hostname; ls ~ | head -3'`
   (roman@roman); from Agave `ssh -F ~/.ssh/nas_config nas id`;
   `https://daten.roman.bruch-bu.de` past the login; on nas `ssh
   roman@localhost` refused, `curl -m3 http://192.168.20.12:8501` as root
   refused, `systemctl --failed` empty, `slot-storage-import roman --status`.
5. Rollback (~5 min, lossless: the cutover never touches the old home):
   `slot-storage-import roman --back` (stops and holds the slot, copies
   what changed back as Roman's plain files), then boot the pre-cutover
   generation: `/nix/var/nix/profiles/system-<N>-link/bin/switch-to-configuration boot`
   and reboot. Revert the cutover commit on main, deploy som.
6. After a week without problems: delete the old copy
   (`/pool11/enc/data/home/roman`, read-only plan first, Dave's go).

## Reaching the slot (2026-12-07)

| Path | How | Code |
|---|---|---|
| Name | `roman.bruch-bu.de`: A = casa's public v4, AAAA = router-waldkirch's WAN v6; porkbun-records on nas every 5 min from what nas sees as its public v4/v6, so a new Telekom prefix is in DNS within minutes | `machines/nas/slot-web.nix` |
| v6 from the internet | casa's LAN is NAT6'd ULA behind router-waldkirch, and the FRITZ!Box 7530 in front (192.168.178.1, no credentials of ours, UPnP pinholes off) passes inbound v6 only to the router's own WAN address. The router DNATs tcp 22/80/443 of that address (matched by interface id, any prefix) to the slot's ULA `fd99:a769:4eae::5107:1`; nothing else of the LAN is reachable | `home-networks/sites.nix` `ipv6Forwards`, `nix run .#site-routers-apply -- router-waldkirch` |
| `*.roman.bruch-bu.de` | every `<x>.roman.bruch-bu.de`, `daten` included, is the slot: DNS `*.roman` CNAME `roman.bruch-bu.de` (A/AAAA follow it). Never declare a record for one name below `roman`: it takes that name and all below it out of the wildcard (RFC 4592; `daten.roman` was NXDOMAIN 2026-12-07..09 for the same reason one level up) | `slot-web.nix` |
| v4 https (2026-12-29) | an SNI router owns nas's 443. `roman.bruch-bu.de` and `*.roman.bruch-bu.de` go to the slot's 443 unopened: Roman holds all of their certificates, nas none. Everything else goes to nas's own vhosts with the client's address (PROXY header on a unix socket) | `hyperhermes/lib/sni-router.nix`, `slot-web.nix` |
| v4 http | the same names on port 80 go on to the slot's :80 with the Host header, so HTTP-01 works there over both families. A name nas doesn't know gets 404 (no certificate on 443): the zone's wildcard sends every unused name to nas, and the slot must not be able to get certificates for those | `slot-web.nix` |
| v4 ssh | FRITZ!Box -> router -> nas:22 -> DNAT into the slot (unchanged) | `forwardPorts` |
| LAN | the slot's own 192.168.20.12 / ULA; the public name hairpins on the router (v6, masqueraded) | |

The slot's own static v6 is the ULA (`::5107:1`); a public v6 of its own
is not possible here while the FRITZ!Box does not delegate a routable
prefix past router-waldkirch (GL nat6 mode). A static public address would
need the FRITZ!Box's IPv6 settings (its admin login) or the GL in relay
mode, both a change of casa's whole network.

The slot's web server must listen on 80 and 443, hold a certificate for
each of its names and open both ports in its own firewall; nas reaches it
over the LAN. Whether it does, seen from outside (any machine with python3):
`machines/nas/slot-web-ready.py -4 --login daten.roman.bruch-bu.de
roman.bruch-bu.de daten.roman.bruch-bu.de <more names>`, and again with `-6`.

### Client addresses

IPv6 visitors reach the slot with their own address. For IPv4 the slot sees
nas (192.168.20.2) as the peer; until 2026-12-29 nas also sent the address
in `X-Forwarded-For`, which it can't add to traffic it doesn't open. So a
limit or a ban per address in the slot must not count 192.168.20.2, or one
visitor locks out all IPv4 visitors.

Not built, because nothing in the slot needs the address today:

- **Transparent** (no change in the slot): nginx on nas connects to the slot
  from the visitor's address (`proxy_bind $proxy_protocol_addr transparent`,
  on the router's second hop), and a policy route on nas takes the replies back in. Possible because the slot's
  IPv4 default route is nas. It costs nginx CAP_NET_RAW, only works for
  public addresses (the slot sends private ones to the router), and IPv4 https
  breaks when the slot's default route changes, which is Roman's to change.
  The way to go if he needs the addresses.
- **PROXY protocol** towards the slot: breaks his server until he turns it on
  there (nginx: `listen ... proxy_protocol`, on a port of its own, as IPv6
  visitors come without the header). Only on his request, off by default.

### A wildcard certificate (not set up)

One certificate for `*.roman.bruch-bu.de` needs DNS-01, and the zone's API
key can change all of `bruch-bu.de`, so it never goes into the slot. The
smallest delegation is one fixed record on our side,
`_acme-challenge.roman.bruch-bu.de CNAME <a name in a zone of Roman's>`
(`hyper.porkbunRecords` in `slot-web.nix`): Let's Encrypt follows it, his
ACME client writes the TXT record in his own zone (or in an acme-dns service
of his), and he can prove `roman.bruch-bu.de` and the wildcard, nothing else.
He needs a zone with an API for that. One certificate per name by HTTP-01
needs nothing from us.

Review notes (accepted): his content now lives under `bruch-bu.de`, so
code in the slot can set cookies for every `*.bruch-bu.de` service;
password logins for `roman` were already open on public v4 :22 and now on
v6 too (sshd's per-source penalties apply; source addresses are kept on
both paths). On nas `nixos-container` (the CLI) still means
`/var/lib/containers`: never `nixos-container destroy roman`.

Fixed alongside: nas's stateVersion (21.11) made nixpkgs run containers
from `/var/lib/containers/<slot>`, so the slot booted on an empty tree
instead of its dataset after the cutover reboot; container-slots now pins
the root on such hosts.

## Agave owns the slot's system (2026-12-07)

Dave: the slot is a computer `roman` of Roman's hosted Agave (instance
18, `roman.hosted.agave.technology`), deployed by Agave like his laptop.

- **Config source**: Roman's fleet in the instance, `~/fleet`
  (`machines/roman/configuration.nix`, seeded unchanged from
  `machines/nas/slots/roman/configuration.nix`; fleet commit `c0bb6d2`).
  A new machine kind there: marker `machines/<name>/container-slot.nix`
  imports `modules/container-slot.nix` (nspawn guest, sshd on the host's
  `/var/lib/container-slot/authorized_keys` and host key, no desktop /
  NetworkManager / boot splash / disko). Same change proposed upstream
  in the agave template (PR, see the report of that change).
- **hyperconfig is no longer the source.** `machines/nas/slots/roman/` and
  `initialSystem`/`initialConfig` only seed a slot that has no system
  profile yet (`seed` and the prep step in hyperhermes
  `container-slots.nix` check `[ ! -e .../profiles/system ]`); no nas
  deploy rewrites the slot's system or `/etc/nixos`. Edit the system in
  Roman's fleet, not here. The slot's `/etc/nixos` is a stale copy.
- **Deploy**: `agave-recipes deploy --machine roman` in the instance (what
  Agave's agent runs after Roman confirms) = `clan machines update roman`
  over the tunnel socket: sources copied in (content-addressed), the
  system built inside the slot by nas's nix-daemon (the slot is an
  untrusted daemon user: substitutes and builds, imports nothing
  unsigned), `nix-env --set` + `switch-to-configuration` in the slot. No
  signing key needed. Tested 2026-12-07: generation 2 (first deploy over
  a temporary root login via nas's public :22, removed after), then a
  second deploy over the tunnel alone (identical system, no new
  generation).
- **Tunnel**: `agave-tunnel.service` in the slot, key = clan var
  `agave-tunnel/id_ed25519` of machine `roman` in the fleet (generated
  by `clan vars generate roman` in the instance, deployed to
  `/run/secrets` by clan); authorized with `agave-priv authorize roman`.
  It dials `roman.hosted.agave.technology:443` (TLS, ALPN agave-tunnel)
  from the slot; nas needs nothing for it.
- **What nas still owns** (unchanged, hyperconfig): network, limits,
  storage and snapshots (`pool11/enc/slots/roman`, `@pre-agave` taken
  before the first Agave deploy), Roman's agent keys
  (`managedFiles`), his password hash (`credentials`), the root keys of
  nas's admins and the host key (both read-only files in the slot), the
  port forward and the passing on of `roman.bruch-bu.de` and names below it.
- **DNS in the slot**: nas hands in a resolv.conf at every start
  (container-slots `dns`); the guest must keep
  `networking.useHostResolvConf = true` so stage 2 feeds it to
  resolvconf. clan's recommended defaults set it false: from Agave's
  first deploy (2026-12-07 10:31 UTC, effective at the slot's restart
  21:53 UTC) to 2026-12-09 the slot had no nameserver and its tunnel was
  down. Fixed in the fleet's `modules/container-slot.nix` (and agave PR
  #1583).
- **Rollback** of a bad Agave deploy: from nas,
  `systemd-run -M roman --pipe --wait /nix/var/nix/profiles/system-<N>-link/bin/switch-to-configuration switch`
  after `nix-env -p /nix/var/nix/profiles/system --rollback` inside the
  slot; worst case `zfs rollback` of the slot's dataset (stops the slot,
  loses his newer files: last resort, Dave's go).

## For Roman

- New sshfs/Dolphin path: `sftp://roman@daten.roman.bruch-bu.de/home/roman`
  (the old `/pool11/enc/data/home/roman` keeps working as a link).
- The slot's system is now managed by his Agave (computer `roman`): he
  asks Agave for changes. A `nixos-rebuild` inside the slot still works
  but the next Agave update replaces it.
- His domain: `roman.bruch-bu.de` and every `<x>.roman.bruch-bu.de`. His
  Agave adds a name with its certificate by itself (skill `web-names` in his
  fleet); nothing on nas or in DNS changes for it. The certificates are his:
  one per name, renewed in the slot.
- What still needs us: names outside `*.roman.bruch-bu.de`, a DNS record of
  its own, ports other than 22/80/443.

## His devices on zt-eu (2026-12-11)

Dave: Roman may add arbitrary devices of his to zt-eu himself, as full
members (same reach as any member, home LANs included). edi runs
`modules/nixos/zt-member-api` (:9980 on zt-eu, reachable from this slot's
192.168.20.12 only, bearer token = shared clan var `zt-member-api-roman`,
in the slot as system credential `zt-member-api-token`). His Agave's
connector `zerotier` (fleet `connectors/zerotier/`) calls it with `ssh
roman`. Members it adds are named `roman-<label>` in the controller and
survive edi deploys (clan's autoaccept never deauthorizes); they are not
in `allowedIds`.
