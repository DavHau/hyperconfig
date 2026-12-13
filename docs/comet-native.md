# Comet without podman (native NixOS service)

Second half of docs/webtor-native.md's plan (Dave: "long term we should not
use podman"): Comet moves from the rootless podman container to a systemd
unit built from source.

## Status

| step | what | state |
|---|---|---|
| 1 | `pkgs/comet`: Comet at the image's commit (v2.59.0, a3b75ecb) on nixpkgs' python313Packages, plus demagnetize 0.3.0 (+ click-loglevel), mediaflow-proxy 2.4.1, torrent-parse-rank (Rust/PyO3, git 65c24c70); pin `comet-native` (pins.json) | landed |
| 2 | `hyper.comet.native` (modules/nixos/comet/native.nix), VM test `checks.comet-native` at parity with `checks.comet`; som keeps the container | landed |
| 3 | cut-over on som (below) | waits for the parent's deploy window |
| 4 | drop `virtualisation.podman.enable` on som (after Webtor's cut-over too) | after 3 |

## What changes, what stays

- Same: user `comet` (uid 1229), the add-on token (var `comet-addon`,
  unchanged: the add-on URL in the TV stays valid), ./env.nix, the default
  Mullvad tunnel with tunnelOnly (unit `comet` instead of `podman-comet`:
  its listener `127.0.0.1:3345` and bitmagnet's), the comet-egress table,
  the LAN front on 3344 (./front.nix), the SQLite file
  `/var/lib/comet/data/comet.db` (the container's /app/data/comet.db).
- New: Comet listens on 127.0.0.1:3345 itself (no pasta forward); the
  comet-loopback table lets only uid comet answer there and only root,
  nginx and comet dial it. Hardened unit (read-only system but data/).
- Gone after the cut-over: the subuid range and the linger (`linger =
  false` removes it at the switch; logind then stops the idle user
  manager, podman's pause process and /run/user/1229 within seconds, step
  4's stop is the fallback), the podman image store under /var/lib/comet
  (~160 MB: `.local/share/containers`, removed by hand in step 4).
- Memory: jemalloc with the image's settings (LD_PRELOAD), as upstream.

## Cut-over on som (step 3)

No new clan var, no data migration step: the database file is used in
place (same uid, same path; Comet's schema migrations run at start as in
the container).

1. Before the deploy (optional safety copy, 59 KB today; the cache is
   disposable anyway): `cp -a /var/lib/comet/data /var/lib/comet/data.pre-native`
   while podman-comet runs (SQLite WAL: a copy may miss the last
   seconds, harmless for a cache). The add-on is down only during the
   switch.
2. Set `hyper.comet.native = true;` in machines/som/webtor.nix, land, and
   deploy som. podman-comet stops, `comet.service` starts on the same
   port.
3. Verify (docs/nuvio-tv.md, Verification): `systemctl is-active comet`;
   `curl -sf http://127.0.0.1:3345/health`; the manifest and a stream list
   through the LAN port with the token (`clan vars get som
   comet-addon/token`): `curl -s -H 'Host: som.lan'
   http://127.0.0.1:3344/s/<token>/stream/movie/tt0209144.json | jq
   '.streams | length'`; a title on the TV (Nuvio, P2P player); `nft list
   table inet mullvad-egress-loopback` has the `comet` uid chain; a leak
   probe as uid comet: `runuser -u comet -- curl -m 5 http://192.168.8.1/`
   must fail; `ss -ltnpe 'sport = :3345'` shows uid 1229.
4. Once accepted (as root): `systemctl stop user@1229.service` (podman's
   pause process and /run/user/1229 go with it; `loginctl show-user comet`
   then fails), then `rm -rf /var/lib/comet/.local/share/containers
   /var/lib/comet/.config/containers /var/lib/comet/.cache
   /var/lib/comet/data.pre-native` (podman's store is owned by the
   subuid range: root removes it).

Rollback: set `native = false` and deploy; podman-comet comes back on the
same data/ (the image is still in the store until step 4; otherwise it is
pulled again by digest).
