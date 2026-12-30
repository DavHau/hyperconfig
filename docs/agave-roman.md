# Roman's self-hosted Agave (agave-roman)

Dave (2026-12-27): Roman's hosted Agave (`roman.hosted.agave.technology`)
moves to an instance of its own on som, sharing its code with Dave's
(docs/agave.md): "optimally maintain a common module so both agaves ...
share most code and anything we change or add applies for both". Roman
keeps every skill, access and permission he has. Afterwards a key rotation
shuts the old instance off from everything.

https://agave-roman.davhau.com, apps at `*.agave-roman.davhau.com`.

## One module, two entries

`modules/nixos/spaces/agave/`:

| file | holds |
|---|---|
| `instances.nix` | the data: one entry per instance |
| `default.nix` | host side: keys, front, egress, DNS, backup, health |
| `guest.nix` | guest side: upstream's `services.agave`, tenant users and keys |
| `state.nix`, `import.sh`, `rekey.sh` | export, import, key change |
| `patches/` | our patches on upstream, for every instance |
| `test-script.nix` | its part of `checks.spaces` |

| | shared | Dave's (`agave-fleet`) | Roman's (`agave-roman`) |
|---|---|---|---|
| package, patches, container, SNI front, ACME, tunnels inside TLS, Mullvad egress, Claude through TeamClaude, tenant users, key installation, health alert, backup | yes | | |
| address | | agave.davhau.com | agave-roman.davhau.com |
| members | | allowlist: Dave | invite; first member Roman |
| PDS | | pds.davhau.com | pds.agave.technology |
| marketplace, hosted computers, invites, installer, dongles | | off | on, as before the move |
| models | | Claude | Claude and the inference endpoint |
| repository | | GitHub, hyperconfig | only in the instance |
| `fleetRole`: deploys this fleet, its GitHub keys, secrets store, force-push gate, root on its machines, recipient of its vars | | yes | never |
| shared keys of Dave's harnesses for the login user | | yes | no |

An instance without `fleetRole` is refused at evaluation if its container
is handed a directory of som or any credential but its own `space-<name>-*` vars and, with
`inference`, the inference token. That token is the one every hermes agent
on som uses: it is root's in the guest, only the LLM proxy reads it.

Not carried over: geninf's feedback button (their bot's key).

## Keys

All generated here, none taken from the hosted instance. Vars of som,
without prompts:

| var | what | admitted at |
|---|---|---|
| `space-agave-roman-hostkey` | the instance's ssh host key | pinned by the tunnels of Roman's computers |
| `space-agave-roman-tenant-ssh` | the tenant's ssh key | root on Roman's computers, site routers, Home Assistant Pis |
| `space-agave-roman-tenant-age` | the tenant's age identity | his fleet's secrets |
| `space-agave-roman-key-nas` | `~/.ssh/id_nas` | user `roman` in his slot on nas |
| `space-agave-roman-teamclaude` | TeamClaude client key | TeamClaude on som |

At every start the vars overwrite what the tenant's home holds.

### Rotating one

`clan vars generate som --generator <var> --regenerate`, deploy som (the
container restarts). Then, per key:

- **teamclaude**: nothing else.
- **key-nas**: deploy nas (the slot admits the new public half). Deploy nas
  and som together: in between `ssh nas` fails.
- **tenant-ssh**: the module keeps the replaced key in `~/.ssh/previous`
  and the tenant's ssh tries it second, so the agent still reaches the
  computers. Agave's setup writes the new public half into the fleet's
  `clan.nix`. Then deploy each of Roman's computers from Agave, `nix run
  .#site-routers-apply`, `nix run .#home-assistant-apply`.
- **tenant-age**: the replaced identity stays in
  `~/.config/sops/age/keys.txt`, where clan finds it. The setup writes the
  new recipient into `clan.nix`, and the secrets of connections, model
  sources and devices are re-encrypted by themselves
  (`agave-tenant-rekey`). In `~/fleet`: `clan vars fix <computer>` for each
  computer.
- **after either**: check that `clan.nix` has the new public key. If the
  file was edited in the same place, the setup keeps the edit and only
  leaves a notice.
- **tenant-ssh or tenant-age, last step**: `agave-keys drop-previous` as
  the tenant. It refuses while the new identity does not open everything,
  and after an ssh change until `--ssh-deployed` says that every computer
  admits the new key (it can't see that itself; wrong, it locks the tenant
  out of that computer). `agave-keys status` shows what is in place.
- **hostkey**: every tunnel pins it, so a computer that has not got the new
  pin can't connect any more, and its deploy runs over that tunnel. Give
  the computers a second tunnel entry with the new pin first (as for the
  move, below), rotate, then remove the old entry.
- **inference token**: shared by the fleet, `modules/nixos/provider-keys.nix`.

Giving the instance up: remove its entry and `teamclaude-keys revoke
agave-roman` on som (the gateway keeps a live key whose declaration is
gone).

### What the old instance knew

Re-encrypting does not protect a value its old reader already had. The
import brings these along because the fleet needs them to work; the last
phase of the move replaces them, and only then is the old instance shut
off:

- each computer's tunnel key: whoever has it can take that computer's place
  at the new instance. New var per computer, and the old line removed from
  `/var/lib/agave-priv/tunnel-keys`;
- each computer's age key: `clan vars fix` re-encrypts the same key, it
  makes no new one;
- the values of all vars, connections and model sources, and the Wi-Fi
  passwords in the database;
- the old public keys and recipients in `keys/`. After removing them:
  `clan vars fix` per computer and `agave-rekey to <new recipient>`, since a
  file open to both keys is not touched by itself. It leaves exactly the
  recipients named: a file in `secrets/devices` that a computer opens too
  needs that computer's key named as well (`agave-keys drop-previous` does
  the same with the tenant's alone);
- tokens in the home that are no private keys (`~/.omp`, git credentials):
  neither dropped nor printed, look through the home for them;
- a key elsewhere in the home than `~/.ssh` and `~/.config`: the import
  keeps it and prints its path.

## Tunnels: the old and the new instance side by side

Roman's computers are in his own fleet, so nothing about them is here. Each
needs: server `agave-roman.davhau.com`, port 443 (ssh inside TLS, ALPN
`agave-tunnel`), login `t-infra-tun`, the public half of
`space-agave-roman-hostkey` as pin.

Upstream's module has one `agave.tunnel.server`, so one tunnel per
computer. A second one is a second systemd unit with the same key and the
same socket name but the other server and pin: the socket is on the
server's side, so the two don't touch each other. Both instances then show
the computer online and can log in, as far as each one's tenant key is
admitted there.

## Import

The container runs from the first deploy, Agave does not: its setup and
server wait for the marker `/var/lib/agave-import/imported`, so no empty
fleet or database appears first. `agave-import` in the guest, as root,
takes a tar on stdin with `var/lib/agave`, `var/lib/agave-priv`,
`var/lib/agave-recipes` and `home/t-infra`:

```
<tar of the old state> | ssh som.d systemd-run -M agave-roman --pipe --wait --collect -q \
  /run/current-system/sw/bin/agave-import
```

- It checks everything in a staging directory first; a refused import
  changes nothing.
- It refuses a database newer than this server, a damaged one, links where
  keys and root's files belong, and a fleet with a secret the new age
  identity does not open (it lists the files).
- It drops the private keys in the copied `~/.ssh` and `~/.config`, and the
  sign-ins and signing keys in the database: members sign in again and
  allow notifications again, install sticks are made anew.
- A second import needs `--replace`. The state before it stays in
  `/var/lib/agave-import/previous` (one generation).
- Cut off half way, Agave stays off; repeat it with `--replace`. Back to
  the state before an import: stop `agave`, `agave-setup` and
  `agave-tenant-keys` in the guest. For each tree that is in `previous`:
  move the one in place aside, then the one from `previous` there (a tree
  not in `previous` was never touched). Delete `moving`, `touch imported`,
  start `agave-tenant-keys`, `agave-setup` and `agave`.

The order that follows from it: first the old instance commits the new
public keys to `keys/` beside its own and re-encrypts everything to both,
then the export. After the import the setup writes the new address, pin and
keys into `clan.nix`; the old ones stay admitted through `keys/` until the
rotation removes them.

## Upstream version

A server opens only database schemas up to its own. The hosted tier
updates every day, so right before the final copy the lock here must be at
least the hosted instance's commit (`/etc/agave/commit.json` there).

## Egress

Mullvad, as Dave's: the address changes, so nothing may admit the instance
by address. The one place that did, his account in the slot on nas, is
reached through the slot's own tunnel instead (`ssh nas` jumps through the
computer `roman` to its loopback; `instances.nix` `tenantFiles`).

## Backup

Nightly with som's (`clan.core.state."agave-<name>"`), for both instances:
an `agave-export` made inside the guest, at most 20 GB. The keys that are
clan vars and the certificates are not in it; sessions, signing keys and
Wi-Fi passwords in the database are, so it is a secret. Restore: the tar
into `agave-import --replace`.

## Watch workshop

His agents build faces, apps and firmware for his Pebble Time 2 with
`pebble-workshop` inside the container, try them on an emulated watch and put
them on the real one, without a deploy here (`modules/nixos/spaces/README.md`,
"A Pebble watch"). His project is `~/fleet/pebble` in his own repository. The
skill `pebble-watch` is a link in `~/.omp/agent/skills` and follows this
repository; a directory of that name there is his and stays.

## His phone

`mdmctl` manages his phone, and no other, through an MDM server of his own in
this container; som has its TLS front and signs the agent
(`docs/headwind-mdm.md`, "Who can manage papa-pixel10a"); skill
`phone-management`, linked as `pebble-watch` is.

## adb on his phone

`phoneadb` reaches adb on his phone through the app "Phone adb"
(`modules/nixos/phone-adb`, `machines/som/phone-adb.nix`), once he has paired
it: for `t-infra` only, no other space and not the infra agent's `phoneadb`.
Root on som can use it, too (`phoneadb-roman`), as the README there says. Every
member of his Agave talks to the same agent: that only he decides about his phone
is a rule of the skill, not a technical limit.
Skill `phone-adb`, linked as `pebble-watch` is. His agent installs the app with
`mdmctl`, so only once that uses the server the phone reports to (stage 3).

## Accepted limits

- Both instances and Dave's other services share the site `davhau.com`. A
  page made in Roman's instance can set a cookie for all of `davhau.com`:
  it can sign Dave out of a service or break a page in his browser, not
  read a session or act as him (Agave checks the origin of every write). A
  domain of its own would end that.
- Let's Encrypt allows 50 certificates a week for `davhau.com`, and every
  published app takes one.
- No disk quota: the container can fill som's pool, as every space can. Only
  `/var/lib/pebble-firmware` has one (12 GB).

## Status

| Step | State |
|---|---|
| shared module, both instances, tests | done 2026-12-27 |
| vars generated, landed, deployed (Agave waits for the import) | open |
| new public keys admitted at nas, routers, Home Assistant | prepared, with the move's runbook |
| Roman's computers: new keys, second tunnel | open |
| rehearsal import, access test | open |
| final import, new address for Roman | open |
| rotation: old keys removed, values replaced, old instance stopped | open |
