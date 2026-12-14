# Webtor's vault on bam

Dave, 2026-12-14: "webtors downloaded stuff should go to /vault on bam".
The vault (Webtor's permanent copies of pledged torrents, the `vault`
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

som mounts it at /var/lib/webtor/vault (modules/nixos/webtor/vault-remote.nix,
`hyper.webtor.vaultRemote`) and the container gets it as /storage/vault.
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
also lists the torrent itself). Webtor starts without the share; while it
is not mounted the mountpoint is root's 0755 and nothing can write to
som's disk there. A timer remounts every minute.

Orphans: bam's `webtor-vault-sweep` (daily) removes `.inprogress`
directories older than a day and upload directories with no write for
7 days. The proper fix is upstream (log the failed rename back and keep
the upload visible; the vault aborting the old upload id before it creates
a new one): see "Upstream" below.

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
| 3 | `hyper.webtor.vaultRemote.enable = true` in machines/som/webtor.nix, deploy som (one container restart) | ~10 s Webtor | `findmnt /var/lib/webtor/vault`; `podman exec webtor findmnt /storage/vault`; journal `[s3]`/`[vault]` without errors; play 3 vault films | set false, deploy; som's copy is as of step 2: rsync newer objects back from bam first (or re-pledge them), the vault db marks them stored |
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
