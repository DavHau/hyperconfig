# Roman's NixOS container slot on nas

Dave (2026-12-06): Roman gets a NixOS container slot on nas for his stuff,
where he can install freely; his ssh lands in that container instead of his
plain Linux account. Everything migrated, switch prepared to be fast.

Code: `machines/nas/roman-slot/` (one switch, `live` in `data.nix`), the
guest's own config in `machines/nas/roman-slot/guest/` (seeded into the
slot's `/etc/nixos`, Roman's from then on).

## Design

| What | Before | After (live = true) |
|---|---|---|
| Roman's shell | account `roman` on nas | container slot `roman` (hyperhermes container-slots, lan mode, id 1), Roman is `roman` (wheel) there |
| Addresses | nas 192.168.20.2, zt-eu fde6:...:b48d:1817 | slot 192.168.20.12 (static), fd99:a769:4eae::5107:1 (casa ULA, routed over zt-eu by the casa router) |
| Home | `/pool11/enc/data/home/roman` (dir in pool11/enc/data) | `/home/roman` in the slot; on nas `/var/lib/nixos-containers/roman/home/roman`, dataset `pool11/enc/slots/roman` (encrypted, refquota 2T, sanoid template enc). The old path is a symlink to it inside the slot. |
| Public ssh (nas.bruch-bu.de:22, casa Fritzbox forwards to 192.168.20.2) | nas sshd | nas DNATs tcp/22 for 192.168.20.2 from non-private sources to the slot; the slot routes v4 via nas so replies are translated back |
| Hermes agent on som (`ssh nas`) | roman@nas zt-eu, pinned nas key, PQ kex | roman@slot ULA, pinned slot key (`roman-slot-ssh-host` var), PQ kex; same key, `from=` som's zt-eu address |
| Agave instance 18 | `ssh -F ~/.ssh/nas_config nas` -> nas.bruch-bu.de | unchanged command and address (DNAT); its known_hosts needs the slot key added; same key, `from="2.31.31.53"` |
| Laptop computer-a / KDE sshfs | password login | password login in the slot (same password: the `nas-user-password-roman` hash goes in as a credential) |
| filebrowser (daten.roman.bruch-bu.de) | on nas as uid roman, in his home | runs in the slot as roman on his home (same db file), port 8501 open to nas only; nginx, TLS and the basic auth stay on nas and proxy to it |
| roman's nas account | login | locked: no password, no keys, nologin, `DenyUsers roman` |

Why these choices:
- **Data stays inside the slot's root dataset**, not a share: the slot's
  root tree is idmapped (container-slots `privateUsers`), the guest's
  uid 1002/gid 100 is the same as on nas, so the files keep their on-disk
  owner and `rsync --numeric-ids` needs no chown. His home was a plain
  directory in `pool11/enc/data` (21 T, shared), so a `zfs rename` was not
  possible: copy (pre-seed while live, final delta at cutover).
- **Encrypted**: the dataset is below `pool11/enc`; encGuard gates
  `container@roman` on it being mounted (the host's filebrowser is
  masked when live), and automount
  starts the slot (`autoStart = false`, `wantedBy automount`).
- **Root in the slot is not root on nas**: user namespace at uid base
  0x60010000, so its processes are unprivileged on nas. Its files are
  stored with guest ids (idmapped), so a setuid-root file made in the slot
  is setuid-root on disk: `/var/lib/nixos-containers` stays 0700 root and
  nothing on nas serves the slot's tree to a host user (the file browser
  runs inside the slot; `roman-slot back` strips setuid, xattrs, ACLs). The slot is a LAN peer at casa (lan mode), like a second box on the
  LAN; it gets no new public exposure beyond the tcp/22 that already went
  to roman@nas (and its sshd is PQ-only, keys or Roman's password as
  before).
- **Host key** is a clan var made before the cutover, so all clients can
  pin it ahead of time (container-slots got a generic `hostKeyFile`).
- **The cutover switches nas's NIC into a bridge** (container-slots lan
  mode): never live. The cutover generation is booted (`switch-to-configuration
  boot` + reboot, ~1 min boot + automount).

## Status

| Step | State |
|---|---|
| design, module behind `live = false`, tool `roman-slot`, guest config | on main |
| `container-slots.hostKeyFile` (generic) | on main |
| cutover commit (`live = true`, som `ssh nas` to the slot, skill line) | bookmark `roman-nas-slot-cutover` |
| VM test of the live config | not done (see runbook verify) |
| pre-seed, cutover | waiting for the parent (runbook) |

## Runbook (parent; root on nas, root's shell is fish: use `bash -c`)

0. Deploy main to nas (no effect but the `roman-slot` tool and the var;
   proven: no new unit, mount or network change). Generate the var first and commit it
   (`vars/per-machine/nas/roman-slot-ssh-host` does not exist yet; the
   cutover commit's som side reads its public key):
   `clan vars generate nas --generator roman-slot-ssh-host`, push both repos.
1. Pre-seed (live, nothing visible to Roman; 397 G at disk speed in the
   same pool, ~1-2 h first time; block cloning may make it faster):
   `systemd-run --unit=roman-slot-preseed --collect roman-slot preseed`,
   watch `journalctl -u roman-slot-preseed`. Repeat right before the
   cutover (minutes).
2. Pin the new key on the clients ahead of time (both keys valid):
   - Agave instance 18 (t-infra): append
     `nas.bruch-bu.de <slot key>` to `~/.ssh/nas_known_hosts`
     (`scripts/agave-member-run.sh 18 --instance-only t-infra`).
   - Roman's laptop computer-a: append the slot key for the names he uses
     (`daten.roman.bruch-bu.de`, `nas.bruch-bu.de`) to his
     `~/.ssh/known_hosts` (`agave-member-run.sh 18 computer-a`).
3. Cutover (downtime ~3-5 min): land the bookmark's commit on main, build
   nas's toplevel, copy it, `switch-to-configuration boot`, then
   `roman-slot preseed` once more (live, old generation), reboot nas,
   wait for automount, `roman-slot cutover` (stops filebrowser, final
   rsync, starts the slot), deploy som (its `ssh nas` alias + skill).
4. Verify: from som as roman `ssh nas 'id; hostname; ls ~ | head -3'`
   (expects roman@roman); from Agave `ssh -F ~/.ssh/nas_config nas id`;
   `https://daten.roman.bruch-bu.de` past the login; on nas `ssh
   roman@localhost` refused, `systemctl --failed` empty,
   `zfs list pool11/enc/slots/roman`.
5. Rollback (~5 min): `roman-slot back` (stops the slot, kills and
   refuses on any of Roman's processes on the host, copies what changed
   back into the old home), then make the pre-cutover generation
   the boot default and reboot nas:
   `/nix/var/nix/profiles/system-<N>-link/bin/switch-to-configuration boot`
   (N = the generation before the cutover, `ls -l /nix/var/nix/profiles`).
   Revert the cutover commit on main, deploy som. The cutover never
   touches the old home, so this is lossless.
6. After a week without problems: delete the old copy
   (`/pool11/enc/data/home/roman`, read-only plan first, Dave's go).

## For Roman

- New sshfs/Dolphin path: `sftp://roman@daten.roman.bruch-bu.de/home/roman`
  (the old `/pool11/enc/data/home/roman` keeps working as a link).
- He is root of his own NixOS: `sudo -i`, edit `/etc/nixos`,
  `nixos-rebuild switch --flake /etc/nixos#roman`.
