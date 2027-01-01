# Webtor's vault on bam

Dave, 2026-12-14: "webtors downloaded stuff should go to /vault on bam".
The vault (Webtor's own copies of pledged torrents, the `vault`
bucket of the container's versitygw) lived in som's `zroot/root/webtor`,
together with the database, snapshotted and backed up. One 62 GB 4K
remux filled that dataset three times on 2026-12-14 and stopped postgres.

## Why one film took 3x its size (measured on som, 2026-12-14)

- versitygw (1.7.0 in the image) completes a multipart upload by renaming
  `.sgwtmp/multipart/<sha>/<uploadId>` to `<uploadId>.<etag>.inprogress`
  and copying every part into one new file; the parts go only after the
  object is linked. A complete needs the film's size twice.
- The vault's parts are 50,000,000 B, not a multiple of the 128K/1M
  record, so ZFS cannot clone them: the copy is a real one (9 min for
  62 GB on som).
- The complete ran into the quota (403 QuotaExceeded after 9 min). The
  rename back failed too, and versitygw does not log that: the 62 GB of
  parts stayed as `.inprogress`, invisible to ListParts and Abort.
- The vault (worker.go, NoSuchUpload branch) then started the film again
  from part 1 under a new upload id, without aborting the old one. Same
  for a 6 GB film earlier (its orphan: 6 GB).
- Hourly snapshots kept the deleted parts of each attempt.
- Peak for one film of size S without the fix: S (parts) + S (assemble) +
  S per failed complete, plus whatever snapshots hold.

## Layout

| what | where | snapshots | backup | cap |
|---|---|---|---|---|
| database | som zroot/root/webtor-pg | yes | borg (clan state webtor) | 20G |
| posters, subtitles, .torrent files | som zroot/root/webtor | no (com.sun:auto-snapshot=false set by hand on 2026-12-14, not in Nix) | borg | stateQuota |
| vault films + their upload temp | bam vault/webtor | no | none (re-downloadable torrents) | 500G quota |
| download cache | som zroot/root/nobackup/webtor-data | no | no | 200G |

bam `vault/webtor`: recordsize 1M, compression off, xattr=sa,
com.sun:auto-snapshot=false, owner uid webtor (1227) 0700
(modules/nixos/webtor/vault-server.nix, `hyper.webtorVaultServer`).
Exported by the existing NFSv4.2 export of /vault (wg-vault only).

som mounts it at /var/lib/webtor-vault (modules/nixos/webtor/vault-remote.nix,
`hyper.webtor.vaultRemote`) and the container gets it as /storage/vault.
Not in webtor's home /var/lib/webtor, where it was until 2026-12-31: root
would follow a symlink that webtor put in its place.
If the container held a file on the share during the switch that moved it,
the old mount stays (the switch exits 4). Once Webtor was restarted, on som:
`systemctl stop var-lib-webtor-vault.mount` (the old path's unit; the new
one is `var-lib-webtor\x2dvault.mount`), then
`rmdir /var/lib/webtor/vault`.
Parts of 50 MiB (AWS_UPLOAD_PART_SIZE=52428800): whole 1M records, so the
assemble on bam is a block clone (bam's pool has block_cloning on): the
complete costs seconds and no second copy on the pool. The dataset's quota
still counts the clone once per copy, so while a film of size S completes
it needs S twice under the quota: quota = stored films + 2 x the largest
film + margin (500G = 181 GB stored + 2 x 80 GB + margin).

Transport: NFS over wg-vault, measured 2026-12-14 som<-bam 203-215 MB/s
sequential (dd, O_DIRECT, 3 GiB), rtt 0.5 ms. A 4K remux stream needs
~12.5 MB/s: room for ~15 at once.

Failure mode: the mount is `soft` (5 s x 3): with bam or the tunnel down
calls on the vault fail instead of hanging versitygw (which also serves
posters, thumbnails, .torrent files). A write that times out is an error
at the part's close and the part is uploaded again; nothing re-reads the
stored bytes, so the cutover checks every moved film's sha256. Webtor keeps playing torrents; a
vault store fails and is retried later; a vault stream stops (the add-on
also lists the torrent itself). Webtor starts without the share, and
detaches one that is mounted but does not answer (podman would not start on
it); while it is not mounted the mountpoint is root's 0755 and nothing can
write to som's disk there. A timer remounts every minute; the running
container sees the share again without a restart.

Orphans: bam's `webtor-vault-sweep` (daily) removes `.inprogress`
directories older than a day and upload directories with no write for
7 days. The proper fix is upstream (log the failed rename back and keep
the upload visible; the vault aborting the old upload id before it creates
a new one): see "Upstream" below.

## Torrents with pieces nobody has

2027-01-01: a pack of 52 files stored nothing, because the vault copies the
files in order and its first file lacked 7 pieces. Since then
(pkgs/webtor/vault-partial.patch, web-ui-vault-partial.patch) the vault

- sets a file aside when the seeder reports one of its pieces as on no peer
  for 5 min and its download stands still as long, or when it receives nothing
  for 20 min, and stores every
  other file; what the seeder already has whole goes first;
- tries the rest again after 30 min, then 1 h, then every 2 h; 30 min again
  after a run that stored something. Stored files are not read again;
- hashes a piece that two files share before it stores either of them. If that
  piece is missing, both wait;
- keeps what is stored when its storage is away: a file is uploaded anew only
  if the storage takes writes and twice does not have it.

Until the last file is there the torrent is not "vaulted": its status stays
`store_error` (3), and `GET /resource/<id>` of the vault has the counts in
`partial` (table `resource_partial`). Stored files are served from the vault,
the others from the swarm. The page says "41 of 52 files stored" and how many
wait because nobody offers their pieces.

- Webtor's reaper gives up transfers after 7 days. It now leaves a torrent
  alone that has at least one stored file, or while the vault does not answer
  or does not say how many it holds.
  A rollback to a version before 2027-01-01 brings the old reaper back: within
  the hour it removes every partial torrent pledged more than 7 days ago, its
  stored files too.
  One with nothing stored after 7 days still goes, pledge included.
- The cleaner below looks only at wholly stored torrents: a partial one is
  never removed for being unwatched, only by removing its pledge.
- `vault verify-existing` (run by hand) also checks wholly stored ones only.
- A pledge counts the whole torrent's size, also while it is partial.
- The library API says `failed` with a `progress` for it between two runs.

Known limits, each costs time and no stored file:

- while one slow file downloads, the others wait (as before);
- a pack whose only source is still uploading it gains about a file per run;
- below about 14 KB/s with large pieces a file looks as if it stood still;
- a restart of rest-api in the middle of a run can end that run;
- with more than 512 separate gaps the page may count too many files as waiting;
- a stored file removed from a torrent that was queued again, but not started,
  leaves its object until the vault's next clean-up.

## Films nobody watches

Dave, 2026-12-27: "anything that hasn't been watched for 30 days should be
removed automatically". Module `modules/nixos/webtor/vault-gc.nix`, option
`hyper.webtor.vaultUnwatchedDays` (30; null = off).

**Rule.** Each stored torrent has one clock. It starts when the film is
stored (for films older than the cleaner: when tracking began) and again at
each playback. At 30 days the daily run (05:30 +07) removes it.

- Played = one sitting (requests less than 30 min apart) of at least 3 min
  and 20 MB, of at least 60 MB, or of at least half of one video file
  (small episodes). Smaller ones are probes, format checks and subtitle
  lookups.
- Opening Nuvio's player on a title counts for the vault's films of that
  title, whatever the player streams from. How long it was watched is not
  known, so a short look counts too.
- Kodi (docs/nuvio-tv.md, "Kodi") counts like every other player: its films
  come through torrent-http-proxy. Its library scans do not: nuvio-addon
  answers them without asking for the film.
- A season pack is one torrent with one pledge, so any episode played keeps
  the whole pack: Webtor cannot give back part of a pledge.
- A film is left alone for 12 h after any viewer's request or large read,
  and while a dub job is queued for it or copying it.
- At most a quarter of the vault (but always up to 3 films) goes per run,
  so films that come due together leave over several days.

**Source.** torrent-http-proxy's line per request in Webtor's journal (Nuvio,
the add-ons, the browser), dubd's `played` line (dubs play from dubd's
own copy) and nuvio-addon's `opened` line. The last one covers "Local
torrent", which the TV or phone downloads by itself: when its player opens,
Nuvio asks every subtitle add-on for the title, ours too. Asking for the
list of streams does not count. webtor-vault-gc-track reads them every
10 min into
/var/lib/webtor-vault-gc/state.json: times per film, never who.

nuvio-addon looks the title up in Webtor and logs only infohashes of vault
films. Until that is done or given up (after an hour without an answer all
clocks restart) the title's IMDb id waits in
/var/lib/nuvio-addon/opened.json, mode 0600, without the account.

Gaps, a film watched like this can still go:

- played before tracking began, or by this host's own services and agents;
- downloaded and watched elsewhere later: counts once, as the download;
- from another source outside Nuvio, or in Nuvio offline or with none of
  our add-ons on that device;
- "Local torrent" in an external player: Nuvio then asks for subtitles only
  if its option to forward them is on (default off) and a subtitle language
  is set. Its own player, the default, always asks;
- "Local torrent" on a device with only that add-on, or of a film without an
  IMDb id, until Nuvio has fetched the add-on's new manifest (at its next
  start);
- on the TV, a series from a foreign catalogue whose own id is not an IMDb
  id: Nuvio does not ask us for its subtitles;
- "Local torrent" of a vault film that Webtor cannot name at that time,
  when the title's stream list lacks that torrent; or while Webtor answers
  for half an hour without the vault's part of the list;
- "Local torrent" when another add-on's file name hint has a slash or
  backslash in it: nginx refuses Nuvio's subtitle request;
- fetched only in parts more than 30 min apart, each under half of the file
  and under 60 MB (from 3 min on: under 20 MB).

The other way round, a film opened briefly every evening stays.

**Removal.** The run gives the pledge back over Webtor's API, points return
at once. Webtor's hourly reaper deletes the film 24 h later
(VAULT_RESOURCE_ABANDONED_EXPIRE_PERIOD): page, database, catalogue rows
and file. The 7-day period is for pledges that lost their funding and does
not apply, so a film is gone about 31 days after it was last played. If a
viewer opens it within that day it is pledged again (its clock restarts
only if it is really played). Until then it stays in the vault's catalogue;
so does a film removed by hand, which is not pledged again. Finished dubs and their
subtitles stay in /var/lib/dubbing, which holds a complete copy.

**Quiet units.** dubd and nuvio-addon may log nothing for days, and journald
may delete all their lines, often at a reboot. That fails no run. Before
each tracking run webtor-vault-gc-keep links the three units' own journal
files to /var/log/webtor-vault-gc-journal, so lines written before it stay
until they were read, also when journald deletes the file (at most 2 GiB
beside the journal's own limit); and as long as journald has a unit's own
file, other services may push out what they like. If unread lines may have
been among them, the clocks start again, once; after that the unit's silence
restarts nothing. The same for a journal file that is
damaged or that the cleaner's user may not read, which journalctl leaves
out: once per file, however long it stays, unless it is still written to.

**Rollback** to a version from before 2026-12-29: that one cannot read the
record's cursors that begin with `@`: every run fails and nothing is deleted
(one that only has a space is a gap to it). As root on som, after the
rollback, turn them into cursors that no longer exist:

```
cd /var/lib/webtor-vault-gc && flock lock sh -c '
  jq ".cursors |= map_values(if test(\"^@| ~\") then \"s=00000000000000000000000000000000;i=1\" else . end)" state.json > state.new &&
  cat state.new > state.json && rm state.new'
```

The next run then starts all clocks again, once. Do not remove the cursors
instead: without any, the old version takes the record for a new one and does
not notice the gap. It still fails while a unit has no line in the journal.

**In doubt nothing goes.** A gap in the journal or a lost state file starts
all clocks again, and films released but not deleted yet are pledged again. Each run requests 64 KiB of a film through the public
vhost and must find that in the record. In the last hour before Webtor's
reaper this test is made again; a playback or gap it reads counts at once.
A released film is taken back when that test fails, was not made within
23.5 h of the release, or came before an outage of more than an hour. When Webtor
refuses to take it back, `webtor-vault-gc-track` fails and systemd starts it
again after 5 s, later every minute, until it is back (at the latest 36 h
after the release, if it is deleted by then); the alert comes after 15 min.
A film counts as deleted once two full hours, more than a day after the
release, passed with a good run shortly before and after each. In doubt
before that a film Webtor did delete is stored, so downloaded, again. No playback of anything for 30
days stops the runs. Half the vault (at least 3 films) due at once alerts
and waits three days, then the films go in steps. Alert: "Webtor vault
cleaner".

**Look.** `systemctl start --wait webtor-vault-gc-dry-run`, then its journal:
counts and sizes due per day. Removals: `journalctl -u webtor-vault-gc`.

**Get a film back.** There is no backup. Open the torrent again (the hash is
in the removal line) and Save to Vault: it is downloaded again, as long as
the torrent still has seeders.

## Cutover runbook (orchestrator)

Precondition: no resource in `storing` or `queued_for_storing` in the
vault db (`SELECT status, count(*) FROM resource GROUP BY 1`; 2 = stored):
the new part size aborts and restarts an upload in flight. Before every
copy step, on bam: `mountpoint -q /vault/webtor && zfs get -H -o value
mounted vault/webtor` (= yes): if the dataset is not mounted, a root
rsync over no_root_squash fills bam's XFS root instead.

| # | step | downtime | verify | undo |
|---|---|---|---|---|
| A | before 04:30 +07 unless step 4 is done by then: `"/var/lib/webtor/state/storage/vault"` into modules/backup-exclude.nix, deploy som (its own landing). It can stay after step 4 (the path is gone then; remove it with the quota change of step 5) | none | `systemctl cat borgbackup-job-nas` lists the exclude | revert |
| 0 | `hyper.webtorVaultServer.enable = true` in machines/bam, deploy bam at a quiet time | nfsd on bam restarts (its unit gains an ordering): every /vault client stalls through the NFS grace period, up to ~90 s | `zfs get recordsize,compression,quota,com.sun:auto-snapshot vault/webtor`; `stat -c '%u %a' /vault/webtor` = `1227 700`; `cat /sys/module/zfs/parameters/zfs_bclone_enabled` = 1 (it was on 2026-12-14); from som `ls -ld /vault/webtor` | disable; `zfs destroy vault/webtor` while empty |
| 1 | first copy while Webtor runs, on som: `rsync -aHX --exclude=.sgwtmp /var/lib/webtor/state/storage/vault/ /vault/webtor/` (~181 GB at ~200 MB/s: 15-20 min) | none | `du -sb --apparent-size` both sides | `rm -rf /vault/webtor/*` |
| 2 | stop only the vault service (`podman exec webtor /command/s6-svc -d /run/service/vault`, as uid webtor); rsync again with `--delete`; on bam `chmod 0700 /vault/webtor` (the rsync copies the source dir's 0755 onto it); sha256 of every object, on som locally and on bam locally (HDD raidz2: ~20-30 min). Pledges made meanwhile queue up and are stored on bam after step 3 | vault stores pause; playback unaffected | the sha256 lists of som and bam are equal; the object names and sizes match `SELECT hash, total_size FROM file WHERE status = 2` (file.hash is the object's key, a hash of size + first and last 500 KiB, not its sha256); `stat -c '%u %a' /vault/webtor` = `1227 700` | `s6-svc -u /run/service/vault` |
| 3 | `hyper.webtor.vaultRemote.enable = true` in machines/som/webtor.nix, deploy som (one container restart) | ~10 s Webtor | `findmnt /var/lib/webtor-vault`; `podman exec webtor findmnt /storage/vault`; journal `[s3]`/`[vault]` without errors; play 3 vault films | set false, deploy; som's copy is as of step 2: rsync newer objects back from bam first (or re-pledge them), the vault db marks them stored |
| 4 | after 3 films played and one new pledge stored: its parts on bam were 52428800 B while it uploaded, and its complete in the journal (`[s3] ... POST /vault/<key>?uploadId=`) took seconds, not minutes (a real copy: ~9 min for 62 GB); then on som `rm -rf /var/lib/webtor/state/storage/vault` (the whole dir, .sgwtmp included) | none | zroot/root/webtor drops by ~181G | none: bam holds the only copy (the films are re-downloadable) |
| 5 | lower `stateQuota` in machines/som/webtor.nix to ~20G (above the dataset's use then, or its storage unit fails and Webtor does not start) | none | `webtor-storage-state` active | raise again |

Growth: with the stored films within 2 x the largest pledge of the quota,
a complete hits the quota and the orphan loop is back (contained to bam's
dataset now; the sweep cleans up a day later). Raise
`hyper.webtorVaultServer.quota` as the vault grows; an alert on
"quota free < 2 x largest film" is a proposal below.

## Upstream (proposals, not done)

- versitygw posix CompleteMultipartUpload: log the error of the deferred
  rename back (`debuglogger` only today), and make ListParts /
  AbortMultipartUpload see `<id>.*.inprogress` when no complete holds it,
  so a client can abort it.
- vault worker.go (NoSuchUpload branch): abort the old upload id before
  creating a new one; before CreateMultipartUpload check free space for
  2x the file (no max object size or space reserve exists today; knobs
  at b8f14d6c: WORKERS, FRESH_WORKERS, AWS_UPLOAD_CONCURRENCY,
  AWS_UPLOAD_PART_SIZE, VAULT_VERIFY_INTEGRITY, GC_*).
- versitygw has no lifecycle (multipart expiry): NotImplemented in posix.
