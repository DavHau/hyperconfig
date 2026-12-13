# Webtor without podman (native NixOS services)

Dave: "long term we should not use podman". Webtor (and then Comet) move
from the rootless podman container to systemd units built from source.

## Status

| step | what | state |
|---|---|---|
| 0 | plan: podman users, Webtor's components and their upstream commits | done |
| 1 | `pkgs/webtor`: every Go service (buildGoModule), web-ui assets (npm), nginx with the vod/secure-token modules; `checks.webtor-packages`; pin `webtor-native` (pins.json) | landed |
| 2 | `hyper.webtor.native` (modules/nixos/webtor/native.nix), VM test `checks.webtor-native`; som keeps the container | landed |
| 2b | parity with `checks.webtor`: account routes, gated non-add-on routes, ungated add-on paths, traversal/path tricks, add-on rate limit, the add-on fixes (./web-ui.nix + resolve patch: detached store, warm-up, UHD caps; eval asserts the native web-ui wraps that build), /resolve links signed with the `webtor-session` var and still valid after a web-ui restart | landed |
| 3 | cut-over on som (below) | waits for the parent's deploy window |
| 4 | Comet the same way (Python: buildPythonApplication on nixpkgs' packages plus demagnetize, mediaflow-proxy, torrent-parse-rank) | not started |
| 5 | drop `virtualisation.podman.enable` on som once nothing uses it | after 3 and 4 |

## Other podman/OCI users (not in scope)

- `modules/nixos/virtualisation.nix`: podman on for dave.nix machines (vit
  ad-hoc use); som's declared users are only Webtor and Comet.
- `guests/bam-inference/*`: vLLM/SGLang CUDA images in bam's inference VM.
- nas: docker (not podman).

## Cut-over on som (step 3)

1. Generate the new var on a tree with `hyper.webtor.native = true` in
   machines/som/webtor.nix: `clan vars generate som` (webtor-internal).
   `webtor-admin` (PRIVATE_TRACKERS_KEY) and `webtor-session`
   (SESSION_SECRET) already exist and are reused byte for byte, so
   stream lists a player holds keep resolving across the switch.
2. Before the deploy: `systemctl start webtor-pgdump` (pg_dumpall of the
   container's cluster to state/dump/all.sql) and
   `zfs snapshot zroot/root/webtor@pre-native`.
3. Deploy som. podman-webtor goes away; webtor-db creates role and
   databases `webtor`, `webtor_vault` in som's postgres (empty).
4. Restore (`systemctl stop webtor.target` first; the deploy already
   started it, so web-ui/vault migrated empty databases: drop them and
   recreate them empty with `runuser -u postgres -- dropdb webtor`,
   `... dropdb webtor_vault`, `systemctl restart webtor-db`): all.sql is a plain
   pg_dumpall, so load it into a scratch cluster (`initdb` in a temp dir
   as postgres, `postgres -D <dir> -p 5499 -k <dir>`, `psql -p 5499 -h <dir>
   -f all.sql`), then `pg_dump -Fc -O` its `app` and `vault` databases and
   `pg_restore -O --role=webtor -d webtor` / `-d webtor_vault` on som's
   postgres; drop the scratch cluster. Then `systemctl start
   webtor.target` (provision re-applies the tokens). The S3 store (state/storage) and
   the download cache (data) are reused in place: same uid, same paths.
5. Verify: the probes in docs/stremio-webtor.md (Verification), the agents'
   API key, a stream through the add-on, the Torznab search, an HLS
   playback; `nft list table inet webtor-egress` counters; a leak probe as
   uid webtor (`curl` to a LAN address must fail).

Rollback: set `native = false` again and deploy; the container comes back
on its untouched state/pgdata (keep it until the native run is accepted;
the S3 files the native store wrote are compatible: versitygw's posix
backend in both).
