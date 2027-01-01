# Storage layout on som, amy and vit

Dave (2026-12-05): worktrees and workspaces are scratch: never in
snapshots or backups, deleted after 15 idle days, and few datasets with
one common rule set for everything scratch-like. This doc is the
analysis, the target and the migration status.

## One rule set for scratch

Scratch = anything under `<pool>/root/nobackup`: `com.sun:auto-snapshot=false`
(inherited), not in any borg job, aged out daily after **15 days** of no
change (newest ctime in the whole entry; whole top-level entries only;
`modules/nixos/entity-storage/age-out-lib.sh`, shared by both jobs):

| Job | Covers | Module |
| --- | --- | --- |
| `scratch-age-out` | every managed user's `~/scratch` | entity-storage (`scratchMaxAgeDays`, 15) |
| `afk-worktree-age-out` | every user's `~/.omp/wt`, `~/.omp/profiles/*/wt` (hosts, desktops, inside every space guest) | afk-worktree-age-out (`hyper.afk.worktreeMaxAgeDays`, 15) |
| `systemd-tmpfiles-clean` | every user's own `/var/tmp` (per file, not per entry; root's files there: 30 days) | per-user-tmp (the same `scratchMaxAgeDays`) |
| `scratch-dirs-age-out` | plain directories on any filesystem (`hyper.entityStorage.scratchDirs`, globs; vit) | entity-storage (`scratchMaxAgeDays`, 15; also counts reads: newest file atime) |

Not aged out by design: a space home as a whole (it also holds the
agent's config and sessions); only its worktrees age out.

`/var/tmp` (som) is `nobackup/var-tmp`, one dataset for all users, each in
a private instance of it (`modules/nixos/per-user-tmp`). It was part of the
snapshotted root filesystem until December 2026, when one user's 223 GB there
took half of what the pool had free and stayed in the snapshots after the
delete. A limit per user exists (`hyper.perUserTmp.quota`) and is off:
Dave's decision.

## som, before (2026-12-05)

Pool zroot 1.81T. 162 datasets, ~1376 snapshots.

| Class | Count | Snapshots | Backup | Quota | Created by |
| --- | --- | --- | --- | --- | --- |
| `zroot/root` (/, /var/lib: hermes state, containers, **space homes**) | 1 | yes (frequent..monthly), 278-300G in snapshots | partly (hermes state, homes via borg) | none | disko |
| in it: infra-space's agent (`/var/lib/infra-space/home`, its HERMES_HOME in the container) | - | yes | since 2027-01 per slot-backup, from one snapshot; what is left out and the restore: `modules/nixos/infra-space/backup.nix` | none | - |
| `zroot/root/nix` | 1 | no | no | none | disko |
| `zroot/root/home/<u>` | 27 | yes (inherited) | borg | refquota 20-40G | entity-storage |
| `nobackup/scratch/<u>` (~/scratch) | 27 | no | no | quota 200G (subtree) | entity-storage |
| `nobackup/scratch/<u>/{cache,containers,sbox-state}` | 81 | no | no | in the user's quota | entity-storage |
| `zroot/root/slots/<slot>` | 7 | yes | per slot | refquota | container-slots-storage (hyperhermes) |
| `nobackup/slots/<slot>` | 7 | no | no | quota | container-slots-storage |
| `nobackup/nix-builds` (nix' build directories, no fsync: `modules/nixos/nix-build-scratch`) | 1 | no | no | - | the module, at a switch |
| `nobackup/tmp` (/tmp), `nobackup/{bigfiles,temp}` (empty, Dave's desktop leftovers), parents, `zroot/reserved` | 11 | no | no | - | disko |

The big item: `/var/lib/spaces/geninf-space/home` lived in `zroot/root`,
658G, of it 635G omp task-isolation worktrees (`~/.omp/profiles/afk/wt`,
131 trees, ~5G each, FICLONE clones of `~/agave-dongle`). Snapshotted
every 15 min, so every deleted tree stays in snapshots up to a month.

## amy, before

10 datasets, 40 snapshots. `zroot/root` (960G, Dave's home incl.
`~/.omp/profiles/afk/wt`, 131 trees), `nobackup/{bigfiles,cache,sbox-state,steam,temp}`
(fixed mounts in grmpf's home). geninf-space's home on amy is 1G.
borg (`modules/backup-exclude.nix`) backed up `~/.omp/*/wt`.

## Target

| Class | Rule | Why its own dataset |
| --- | --- | --- |
| `nobackup/spaces/<space>` (the space's whole home) | scratch | omp's worktrees are FICLONE clones of the repos in the home; ZFS never clones across datasets (EXDEV, re-tested 2026-12-06 on som: `cp --reflink=always` fails, `copy_file_range` writes full bytes), so repos and worktrees must share a dataset. One per space: different guests, different uid ranges. |
| `nobackup/scratch/<u>` (~/scratch, plus `~/.cache`, `~/.local/share/containers`, `~/.local/state/sbox` as bind mounts of hidden dirs in it) | scratch | per-user quota: the agents are untrusted and isolated from each other; podman's subuid-owned files escape userquota, so only a dataset quota bounds a user. 0700 per user. |
| `home/<u>` | snapshots + borg | refquota per user (same isolation reason) |
| slots | unchanged | per-slot quota and isolation, owned by hyperhermes |

Dataset count on som: 162 -> 83 (81 scratch children folded into
binds, +2: the spaces parent and geninf-space). Snapshotted worktree data: none (the omp
worktrees of the desktops stay on amy's root next to the repos they
clone, are aged out after 15 days and excluded from borg).

Not moved now: `/var/lib/infra-space/home` (infra-space's own home,
which hosts the agent doing the migration; 7G, no worktree hoard) and
the hermes agents' `/var/lib/hermes/*` state (backed up on purpose), and
the self-hosted Agaves' homes (`scratchHome = false` in
`modules/nixos/spaces/agave`: service data, not a workspace).

## Steps and status

| Step | Status |
| --- | --- |
| afk worktree age-out (14 d) in every guest | landed 48b701a0; first run 2026-12-06 00:56 in geninf-space deleted 109 trees (531G apparent), 22 kept |
| ~/scratch age-out (30 d) | landed 9a27948f |
| 15 days everywhere, space homes on `nobackup/spaces/<name>` (`hyper.spacesHomeDataset`), `space-home-migrate`, borg excludes omp wt | change "storage: spaces' homes on scratch datasets" |
| fold the 81 scratch children into binds (`entity-storage-migrate --fold`) | change "entity-storage: fold scratch children into binds" |
| migrate som geninf-space, amy geninf-space | in progress |
| destroy old snapshots to free the space now | Dave's decision D57, not done |

## Migration runbook (som)

1. Record sessions (`herdr workspace list`, omp pids, session ids).
2. `space-home-migrate <space> presync` (guest running).
3. Stop `container@<space>`; `space-home-migrate <space> switch`
   (final rsync, tally verify, rename aside, mount).
4. Deploy (the home mount step mounts the dataset at every start).
5. Start the container, resume the sessions, verify.
6. `space-home-migrate <space> finalize` after a day.
7. `entity-storage-migrate --fold-all`, later `--finalize-fold`.

## The pool is filling

The alert "Pool filling: who" names a dataset, or an owner in the root
filesystem or `/var/tmp` (`modules/nixos/zfs-growth`). By what it names:

- `zroot/root/nix`: builds. The free-space GC runs by itself
  (`journalctl -u fast-nix-gc-pressure`); what it can't free is rooted, in
  use, or (above 50 GB free) younger than 3 h. `nix-test-images-clean`
  deletes finished VM tests' disk images an hour after they were built.
- `files of <owner> in zroot/root` (the root filesystem): data outside
  every quota, mostly service state in `/var/lib` of that user (until the
  first boot with the new dataset also `/var/tmp`), and it is snapshotted: deleting it frees nothing until the last snapshot holding it
  is gone.
- `files of <owner> in zroot/root/nobackup/var-tmp`: that user's
  `/var/tmp` (`/var/tmp/.inst/<owner>` for root). No snapshots: deleting
  frees at once.
- a scratch, home, slot or space dataset: its owner's jobs. Block clones
  count in full there: compare with what the pool really lost.

`used` of a snapshot counts block clones (`cp --reflink`, omp worktrees)
in full, so `zfs destroy -nv` can promise more than comes back. How much
more can't be read from the counters; after a destroy, `zpool get freeing`
shows what is still being given back.

`zfs set refreservation=none zroot/reserved` gives 30G at once, if it is
set (`zfs get refreservation zroot/reserved`); set it again afterwards.

## vit (ext4, no ZFS, no backup)

vit's root is LUKS + ext4 (938G): no datasets, no snapshots, in no borg job,
so nothing there is backed up. It is a worker. Its users get som's economy
all the same (Dave, 2026-12-16: one system, not two): entity storage with
`backend = "ext4"` (`modules/nixos/entity-storage/ext4.nix`), each home split
into two project quotas, tagged in place, nothing moves.

| Kind | What | Limit |
| --- | --- | --- |
| permanent | the home, except the paths below | tight: 2G; adam 3G, stefan 4G, dave-hermes 10G |
| scratch | `~/scratch`, `~/jobs`, `~/.cache`, `~/.venv`, `~/.local/share/{uv,containers,docker}`, `~/.local/state/sbox`, `~/.cargo/{registry,git}`, `~/.rustup`, `~/.npm`, `~/.nv`, and per user `scratchPaths` | looser: 10G; daniel 25G, janine 40G, adam 120G, dave-hermes 170G |
| services | the homes of `dub-worker` and `speech` in `/var/lib` | 35G, 10G |

All limits together plus a reserve for the store, the system, the check queue
and root's own directories must fit on the disk: `capacity` in
`machines/vit/storage.nix`, an evaluation fails otherwise. Root passes every
quota, so its directories have none: `/var/lib/wakeword`, `dub-bench/runs`
and dub-bench's models are scratch, the rest of dub-bench (6G) stays.

### What goes by itself

`scratch-dirs-age-out`, daily, entries of the declared directories after 15
days without a write or a read; never one a process uses, nothing in the first
hour after boot:

- `scratchDirs`: job directories, work directories, `~/scratch/tmp` (TMPDIR).
- `caches`: the same, for what can be downloaded or built again. While less
  than 105 GB are free (`scratch-dirs-pressure`, hourly) they go after 3 days
  already, before the store GC (90 GB) and the check queue (40 GiB) run short.
  A Hugging Face hub goes model by model, with its files in the shared store.
- `engineStores`: a docker or podman store as a whole, only without a
  container, a volume or a secret in it.

What went, and how to get it back: `/var/lib/scratch-removed/<user>.tsv`.

Three ways the clean-up missed 270G until 2026-12-29, and what changed:

- Root's directories in `/var/lib` were in nobody's list: listed now.
- It judges whole entries, so one fresh file kept a 60G tree, and two of
  root's files inside kept another for good: big trees and caches are listed
  one level deeper, and foreign files no longer keep an entry.
- Reads count as use, our own scans' too, and nothing can tell them apart
  later: run a scan that opens files under `read-quietly` (`du` and `find` open none).

### The limits' switch

The quota feature is turned on in the initrd, at the first boot at which every
boot entry can mount the root with it. The store GC takes old `nixos-*`
entries; one made by hand never goes, and one of those kept the limits off
from the start. Entries whose kernel is gone no longer count, the others are
in `/var/lib/entity-storage-ext4/blocked`, and "Storage limits not active"
warns after 3 days. From then on every generation needs the quota modules in
its initrd. Then `entity-storage-ext4` (hourly) tags and sets the limits,
never below what is in use: who is over keeps that plus a tenth of the limit
until it shrinks.

### Who is told

- The user's own agent, at 80 % of a limit, by `hermes-upkeep` on som, which
  asks vit as that agent.
- "Disk growing: who" (digest): a directory that at its pace fills the disk
  within a week (`modules/nixos/zfs-growth/plain-rule.nix`).

Also: omp worktrees (`afk-worktree-age-out`), cargo build dirs
(`disk-hygiene`'s cargo-build-gc), store GC (fast-nix-gc, 7 days, 2
rollback generations), `/var/tmp` (systemd's 30 days).
