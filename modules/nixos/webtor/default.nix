# Webtor self-hosted (torrent streaming/downloading web app: one OCI
# image, s6 inside, ghcr.io/webtor-io/self-hosted) on som. Imported by som
# only: it wires into som's own mechanisms (mullvad-egress, lan-front,
# hyperhermes, clan state backup).
#
#   - Container: rootless podman as the static user `webtor` (uid below),
#     image pinned by tag and digest (`image`; the weekly inputs bump
#     follows upstream's releases, ../infra-space/inputs-bump/pins.json).
#     Its network is pasta: every packet the container sends to the world
#     leaves from a socket of uid `webtor` on this host.
#   - Egress: uid `webtor` is tunneled on `tunnel` (../mullvad-egress,
#     default its `torrent` tunnel, ProtonVPN on som; uid rules, kill switch
#     on the uplink), so torrent peers, trackers, DHT and HTTP fetches
#     leave from the VPN's exit or not at all. With the tunnel's
#     `portForward` on (container only), pasta forwards the forwarded port
#     from the tunnel address into the container (TCP and UDP, via
#     CONTAINERS_CONF_OVERRIDE written before each start) and
#     torrent-web-seeder (../../../pkgs/webtor, patched for
#     TORRENT_CLIENT_LISTEN_PORT, mounted over the image's) listens on it,
#     so peers connect in; a new port restarts the container. Off the
#     tunnel the `webtor-egress` nftables table below refuses the uid
#     everything (LAN, meshes, this host's loopback, which pasta maps as
#     the container's gateway) but the tunnel's resolver and replies on
#     its own published port. DNS: pasta forwards the container's to the
#     host's resolver of the unit, which mullvad-egress' dns.services
#     confinement makes the tunnel's resolver. The failover restarts
#     the container on an exit change (restartOnExitChange).
#   - Storage: /data (download cache, disposable) on `dataDataset`
#     (nobackup, with a quota; the autocleaner keeps it under it);
#     /pgdata and /storage (accounts, library, vault, .torrent files: not
#     disposable; /storage needs xattrs, ZFS xattr=sa) on `stateDataset`,
#     a snapshotted dataset in clan state `webtor` (som's nightly borg),
#     with a pg_dumpall taken before each backup, and `stateQuota`: every
#     agent can write there (vault pledges, torrent uploads), so it must
#     not fill the pool or bloat the backup. Both quotas are set at create
#     and re-applied on every start of the storage units. With `pgDataset`
#     /pgdata has its own dataset and quota (also clan state `webtor`): a
#     full /storage stopped the database twice on som (PANIC on the quota,
#     then the image's start script, which chowns /pgdata, failed until
#     space came back: Webtor answered 502 for minutes).
#   - Root and webtor's home: root mounts the datasets in there and would
#     follow a symlink in a mountpoint's place. So the home is root's and
#     sticky (1770, group webtor): webtor still creates what it likes in it,
#     but cannot rename or replace the mountpoints, which are root's. Only
#     the storage units mount them, after checking that (canmount=noauto:
#     not `zfs mount -a` at boot); whatever uses the datasets is ordered
#     after those units. Inside the datasets, webtor's own, root changes
#     nothing by path (./restart-test.nix).
#   - Restarts: podman-webtor's stop first stops web-ui and vault in the
#     container, then postgres with pg_ctl's fast shutdown (s6 alone left
#     postgres to its final kill round), then podman's stop; it orders
#     after user-runtime-dir@<uid> so a switch never unmounts podman's
#     state first. stopIfChanged=false: a changed container is restarted
#     at the end of the switch instead of being down for all of it.
#     ./restart-test.nix restarts it in a VM: clean shutdown, 200 within
#     seconds.
#   - HTTP: the container publishes 8080 on 127.0.0.1:`backendPort` only;
#     ../lan-front serves it at `publicHost` behind pocket-id (any
#     pocket-id user) and on `port` to the LAN, infra-space and every
#     noLan hermes agent (Host allowlist, no login), there only the
#     key-checked API (/api/), the signed file links (/torrent-http-proxy/)
#     and the add-on paths: Webtor's UI is the public URL's. DOMAIN is the
#     public https name (links, the Secure session cookie).
#   - Auth: pocket-id is the only login. Self-hosted Webtor (no
#     SuperTokens) has one account, `admin`; without an admin password
#     (ADMIN_PASSWORD forced empty; the hash column stays empty) every
#     request is that account, so everyone behind the gate shares one
#     library. Its account-changing routes (set a password, which would
#     put a second login in front of everyone, delete, export of all
#     tokens, email) are refused at the front.
#   - Tokens, written into Webtor's access_token table for `admin` by
#     webtor-provision after each start, from clan vars (UUIDs): the
#     agents' API key (generator webtor-api, scope api:read/write; agents
#     get WEBTOR_API_KEY) and the Stremio add-on token (generator
#     webtor-stremio, scope stremio:read: the add-on's
#     manifest/catalog/stream/meta/resolve only; Webtor's token gate gives
#     it no identity anywhere else). The add-on paths
#     (/token/<token>/stremio/...) and the signed file links are ungated
#     `publicLocations` with rate limits, so Nuvio/Stremio (no OIDC) play
#     from anywhere (../../../docs/stremio-webtor.md).
#   - Torznab: `torznab.indexers` (e.g. bitmagnet's Torznab on this host's
#     loopback) are rows of Webtor's torznab_indexer table for `admin`,
#     upserted by webtor-provision (with an API key from a clan var as a
#     systemd credential, and a caps snapshot that picks id or title
#     queries, where given: ../jackett); their results join the add-on's
#     and Discover's streams, the list waiting at most `torznab.wait` (else
#     `torznab.timeout`) for each, a slower search's answer serving the
#     next lists. TORZNAB_ALLOW_PRIVATE_NETWORK lets Webtor reach
#     them (one account behind pocket-id: only the front's users can add
#     indexer URLs, and it holds for those too: they can reach the
#     container's own loopback services, which that one account owns
#     anyway); pasta forwards the container's 127.0.0.1:<p> to the
#     host's for each of `torznab.loopbackPorts`, and the webtor-egress
#     table allows uid webtor exactly those ports on lo.
#   - Vault in Stremio/Nuvio (./web-ui-vault-catalog.patch): the add-on's
#     first two catalogs (movie, series; id webtor-vault, "Vault")
#     list what was saved to Vault, as IMDb-id items with Cinemeta's
#     name and poster (bitmagnet's match of the infohash via
#     `vaultCatalog.bitmagnetUrl`, else the torrent name in Cinemeta
#     `vaultCatalog.cinemetaUrl`), so Nuvio shows them as a Home row and
#     in Discover; the vault torrents lead each item's stream list.
#     Upstream's own catalogs list Webtor's Library (enriched items only:
#     without TMDB/OMDB keys it stays empty). Nuvio's "Library" page is the
#     app's own list (local or Trakt/Simkl), which no add-on can fill.
#   - Resources: --cgroups=disabled keeps the container's processes in the
#     unit's cgroup, so its CPU/memory/IO limits and low priority apply.
#   - web-ui: ./web-ui.nix (the image's web-ui commit with the add-on's
#     fixes: resolve stores the magnet first, detached from the request;
#     stream lists warm their top results and keep UHD) is mounted over
#     the image's binary; it is tied to the image digest (assertion).
#     SESSION_SECRET (signs the add-on's /resolve links) is a clan var
#     (webtor-session): the image's own lived in the container layer and
#     changed on every recreate.
#   - Swarm: `trackers` (DEFAULT_TRACKERS, an open tracker list merged
#     into every stored non-private torrent: bitmagnet's magnets often
#     carry none) and `seederEnv` (torrent-web-seeder's readahead and
#     connection limits, raised for one fast stream over the tunnel).
#   - 4K in the browser: content-transcoder is built from source
#     (../../../pkgs/webtor, nixpkgs' FFmpeg) and mounted over the image's
#     with /nix/store read-only (the image's FFmpeg 6.1 lacks the source
#     probe's -data_dump_format); HEVC passes through to a browser that
#     decodes it, anything over 1080p it can't take is encoded to 1080p
#     (./transcode-env.nix), on `vaapiDevice` (som's iGPU) when set.
#   - Agents: the `webtor` skill (./skill/SKILL.md).
#   - `native` (off on som until the cut-over, ../../../docs/webtor-native.md):
#     the same services without podman, each a systemd unit of uid webtor
#     built from source (../../../pkgs/webtor, ./native.nix). Everything
#     above holds for it but the container parts: egress, datasets, front,
#     tokens, provision and backup are shared; the database moves into
#     this host's postgres.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.webtor;
  egress = config.hyper.mullvadEgress;
  # `tunnel`'s interface and resolver
  tunnel = egress.tunnels.${cfg.tunnel};
  tunnelIface = tunnel.interface;
  # its own and its fallback's (../mullvad-egress `fallback`)
  tunnelIfaces = lib.concatMapStringsSep ", " (i: ''"${i}"'') (tunnel.egressInterfaces or [ tunnelIface ]);
  tunnelDns = tunnel.dnsAddress;
  # The tunnel's forwarded port (../mullvad-egress/portforward.nix), when
  # its provider forwards one: torrent-web-seeder listens on it.
  pf = tunnel.portForward;
  forwardPort = pf.enable && !cfg.native;
  # the tunnel's IPv4 address, where pasta takes the forwarded port
  tunnelAddr4 = lib.head (map (a: lib.head (lib.splitString "/" a)) (lib.filter (a: !lib.hasInfix ":" a) tunnel.addresses));
  # torrent-web-seeder with TORRENT_CLIENT_LISTEN_PORT, static for the image
  seederStatic = (pkgs.callPackage ../../../pkgs/webtor { }).torrent-web-seeder-static;
  # the vault that stores what it can (pkgs/webtor/vault-partial.patch)
  vaultBin = (pkgs.callPackage ../../../pkgs/webtor { }).vault;
  webAssets = (pkgs.callPackage ../../../pkgs/webtor { }).web-ui.assets;
  # content-transcoder from source with nixpkgs' FFmpeg on its PATH, mounted
  # over the image's: the image's /usr/bin/ffprobe is 6.1, and the source
  # probe that decides HEVC passthrough needs -data_dump_format (FFmpeg 7+;
  # "Option not found" failed every 4K session as probe_failed). The
  # wrapper and FFmpeg's libraries live in the store, mounted read-only.
  transcoder = (pkgs.callPackage ../../../pkgs/webtor { }).content-transcoder;
  # 4K and the GPU for content-transcoder (./transcode-env.nix)
  transcodeEnv = import ./transcode-env.nix { inherit lib pkgs cfg; };
  s3Env = import ./s3-env.nix;
  # Written before each container start: pasta forwards the port into the
  # container (TCP and UDP, only from the tunnel address), the seeder
  # listens on it. podman reads CONTAINERS_CONF_OVERRIDE last.
  forwardConf = "/run/webtor/forward.conf";
  forwardEnv = "/run/webtor/forward.env";
  writeForward = pkgs.writeShellScript "webtor-forward" ''
    set -eu
    port=$(cat ${lib.escapeShellArg pf.portFile} 2>/dev/null || true)
    case "$port" in
      "" | *[!0-9]* | 0* | ??????*)
        echo "no forwarded port yet; the seeder listens on its default"
        printf '[network]\npasta_options = []\n' >${forwardConf}
        : >${forwardEnv}
        ;;
      *)
        echo "forwarded port $port"
        printf '[network]\npasta_options = ["-t", "${tunnelAddr4}/%s", "-u", "${tunnelAddr4}/%s"]\n' "$port" "$port" >${forwardConf}
        printf 'TORRENT_CLIENT_LISTEN_PORT=%s\n' "$port" >${forwardEnv}
        ;;
    esac
  '';
  # Podman tells systemd READY and exits without waiting until systemd has
  # read it. A PID 1 as busy as at boot reads it when the sender is gone,
  # cannot tell the unit then and drops it: "Failed with result 'protocol'"
  # though Webtor runs (3 of 4 boots of som, 2026-12-28/29; once the kill
  # of the leftovers took 3 min and held the boot). So the same message is
  # sent once more, by `exec`: the unit's main process, which systemd still
  # knows when it reads the message, however late.
  conmonPid = "/run/webtor/conmon.pid";
  startPodman = pkgs.writeShellScript "webtor-start" ''
    set -eu
    ${pkgs.writeShellScript "webtor-podman-run" config.systemd.services.podman-webtor.script}
    pid=$(<${conmonPid})
    kill -0 "$pid"
    exec ${config.systemd.package}/bin/systemd-notify --ready "MAINPID=$pid"
  '';
  user = "webtor";
  uid = 1227; # ../vault-ids.nix ladder
  # Container uids 1..65535 (postgres, nginx, ... inside) on the host;
  # none of them has a socket outside the container's network namespace.
  subIdStart = 1879048192; # 0x70000000, ../vault-ids.nix
  # the unit everything else hangs off (restarts, provision, backup)
  unit = if cfg.native then "webtor-web-ui" else "podman-webtor";
  backend = "127.0.0.1:${toString cfg.backendPort}";
  vars = config.clan.core.vars.generators;
  front = import ./front.nix { inherit lib; } { inherit backend; };
  sqlStr = s: "'" + lib.replaceStrings [ "'" ] [ "''" ] s + "'";
  # Webtor's Torznab settings, for both variants (./native.nix too).
  torznabEnv =
    lib.optionalAttrs (cfg.torznab.indexers != { }) { TORZNAB_ALLOW_PRIVATE_NETWORK = "true"; }
    // lib.optionalAttrs (cfg.torznab.timeout != null) { TORZNAB_TIMEOUT = cfg.torznab.timeout; }
    // lib.optionalAttrs (cfg.torznab.wait != null) { TORZNAB_WAIT = cfg.torznab.wait; };
  # The add-on's vault catalogs' lookups (./web-ui-vault-catalog.patch), for
  # both variants (./native.nix too).
  vaultCatalogEnv = {
    STREMIO_VAULT_BITMAGNET_URL = toString cfg.vaultCatalog.bitmagnetUrl;
    STREMIO_VAULT_CINEMETA_URL = toString cfg.vaultCatalog.cinemetaUrl;
  };
  # indexers with a key: credential torznab-<name> of webtor-provision
  keyedIndexers = lib.filterAttrs (_: i: i.apiKeyFile != null) cfg.torznab.indexers;
  credVar = name: "tz_" + lib.replaceStrings [ "-" "." ] [ "_" "_" ] name;
  dq = lib.replaceStrings [ "\\" "\"" "$" "`" ] [ "\\\\" "\\\"" "\\$" "\\`" ];
  podman = config.virtualisation.podman.package;
  podmanEnv = {
    HOME = cfg.home;
    XDG_RUNTIME_DIR = "/run/user/${toString uid}";
  };
  skill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "webtor";
    src = lib.fileset.toSource {
      root = ./skill;
      fileset = ./skill/SKILL.md;
    };
  };
  # web-ui rebuilt from the image's own commit with the add-on resolve fix;
  # it is tied to that image (assertion below).
  webUi = pkgs.callPackage ./web-ui.nix { };
  dataDir = "${cfg.home}/data";
  stateDir = "${cfg.home}/state";
  # the container's /pgdata: a directory in `pgDataset` (its mountpoint is
  # webtor's 0700; the image chowns /pgdata to its postgres), else the old
  # place in the state dataset
  pgSplit = cfg.pgDataset != null && !cfg.native;
  pgMount = "${cfg.home}/pg";
  pgDir = if pgSplit then "${pgMount}/data" else "${stateDir}/pgdata";
  # Once, in the unit's start (the old container is gone by then): the
  # cluster from its old place in the state dataset, as uid webtor in
  # podman's user namespace (the files belong to the container's postgres
  # subuid; never root in webtor's directories). The old copy stays as
  # pgdata.moved (delete it by hand once the new place is proven).
  migratePg = pkgs.writeShellScript "webtor-pg-migrate" ''
    set -eu
    # inside the namespace: the cluster's dirs are 0700 of that subuid
    exec ${lib.getExe podman} unshare ${pkgs.bash}/bin/bash -euc '
      PATH=${pkgs.coreutils}/bin
      if [ ! -e ${pgDir}/PG_VERSION ] && [ -e ${stateDir}/pgdata/PG_VERSION ]; then
        echo "webtor: moving the database cluster from ${stateDir}/pgdata to ${pgDir}"
        rm -rf ${pgDir}.new
        cp -a ${stateDir}/pgdata ${pgDir}.new
        sync -f ${pgDir}.new
        # an empty placeholder only; anything else stops the start
        if [ -e ${pgDir} ] && ! rmdir ${pgDir}; then
          echo "webtor: ${pgDir} holds files but no PG_VERSION; not moving the cluster over it" >&2
          exit 1
        fi
        mv ${pgDir}.new ${pgDir}
        mv ${stateDir}/pgdata ${stateDir}/pgdata.moved \
          || echo "webtor: could not rename the old cluster (full dataset?); it is unused now" >&2
      fi
      [ -d ${pgDir} ] || install -d -m 0700 ${pgDir}
    '
  '';
  # Before podman stops the container (SIGTERM to s6, 10 s, SIGKILL): the
  # database's users first, then postgres with a fast shutdown and a
  # checkpoint, each marked "once" so s6 does not start it again. s6 alone
  # signals each service's run shell and leaves postgres to the final kill
  # round; a slow checkpoint then ended as "not properly shut down".
  stopInside = pkgs.writeShellScript "webtor-stop-inside" ''
    set -u
    cid=$(cat /run/webtor/ctr-id 2>/dev/null || true)
    [ -n "$cid" ] || exit 0
    ${lib.getExe podman} container exists "$cid" || exit 0
    timeout 100 ${lib.getExe podman} exec "$cid" sh -c '
      for s in web-ui vault; do /command/s6-svc -O /run/service/$s; done
      pkill -TERM -x web-ui; pkill -TERM -x vault
      for _ in $(seq 1 20); do pgrep -x web-ui >/dev/null || pgrep -x vault >/dev/null || break; sleep 0.5; done
      /command/s6-svc -O /run/service/postgres
      if su -s /bin/sh postgres -c "pg_ctl -D /pgdata status" >/dev/null; then
        su -s /bin/sh postgres -c "pg_ctl -D /pgdata stop -m fast -t 90"
      fi
    ' || echo "webtor: stopping postgres in the container failed; podman stop follows" >&2
  '';
  # The backups that read the datasets (borg jobs of the clan state below).
  backupUnits = map (n: "borgbackup-job-${n}.service") (
    lib.attrNames (lib.filterAttrs (_: j: j.paths != null && lib.elem stateDir j.paths) config.services.borgbackup.jobs)
  );
  # HOME DIR: the directory under the dataset mounted at DIR, seen through a
  # bind mount of HOME (without what is mounted in it) that only this process
  # has: nothing live is unmounted. Not root's, webtor could rename it away
  # from a mount namespace without the dataset, which detaches the dataset
  # here; so it becomes root's. First its owner (never through a symlink):
  # from then on webtor cannot exchange it.
  hiddenDir = pkgs.writeShellScript "webtor-storage-hidden" ''
    set -eu
    mount --bind "$1" "$1"
    [ "$(stat -c '%F %u' "$2")" != "directory 0" ] || exit 0
    chown -h 0:0 "$2"
    if [ "$(stat -c '%F %u' "$2")" != "directory 0" ]; then
      echo "webtor-storage: what is under the mount at $2 is no directory" >&2
      exit 1
    fi
    chmod 0755 "$2"
    echo "webtor-storage: the directory under the mount at $2 was not root's: it is now"
    if [ -n "$(ls -A "$2")" ]; then
      echo "webtor-storage: it holds files that the mount hides (left there; to see them: mount --bind $1 /mnt)"
    fi
  '';
  storageUnit =
    name: ds: dir: quota:
    {
      description = "Webtor's ZFS dataset ${name}";
      stopIfChanged = false;
      after = [ "zfs-mount.service" ];
      # they need the datasets, which only this unit mounts (noauto below)
      before = backupUnits;
      path = [
        config.boot.zfs.package
        pkgs.util-linux
        pkgs.coreutils
        pkgs.gawk
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Against a hung zfs call, which would hold Webtor and the boot for
        # good. A slow start is one or two waits for a transaction group and
        # the replay of the dataset's log after a crash: a minute or two on a
        # busy pool.
        TimeoutStartSec = "15min";
      };
      script = ''
        set -eu
        ds=${lib.escapeShellArg ds}
        dir=${lib.escapeShellArg dir}
        home=${lib.escapeShellArg cfg.home}
        # WHAT REPAIR
        refuse() {
          echo "webtor-storage: REFUSED: $1" >&2
          echo "webtor-storage: repair as root: $2; then: systemctl start ${unit}.service" >&2
          exit 1
        }
        # "TYPE SOURCE ROOT" of each mount at $dir itself. From the kernel's
        # table by field: mountpoint(1) follows a symlink, and the source is
        # free text in a user's FUSE mount (its type is not).
        mounts() {
          awk -v dir="$dir" '$5 == dir { for (i = 7; $i != "-"; i++); print $(i + 1), $(i + 2), $4 }' \
            /proc/self/mountinfo | sort -u
        }

        # Before anything can fail: `zfs mount -a` at boot mounts by path,
        # through a symlink of webtor's from before the home was root's. With
        # noauto only this unit mounts it, after the checks below. Setting it
        # never unmounts, and an explicit `zfs mount` (an older generation's
        # unit too) still works.
        exists=
        if zfs list -H -o name "$ds" >/dev/null 2>&1; then
          exists=1
          [ "$(zfs get -H -o value canmount "$ds")" = noauto ] || zfs set canmount=noauto "$ds"
        fi

        # webtor cannot replace root's directory in root's sticky home
        if [ "$(stat -c '%F %u %a' "$home")" != "directory 0 1770" ]; then
          refuse "$home is not a directory of root's with mode 1770" \
            "systemd-tmpfiles --create --prefix=$home (a symlink there: remove it first)"
        fi
        if [ -n "$exists" ] && [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
          refuse "the mountpoint of $ds is not $dir" "zfs set -u mountpoint=$dir $ds (-u: without mounting it there)"
        fi

        at=$(mounts)
        case "$at" in
          "zfs $ds /")
            unshare --mount --propagation private ${hiddenDir} "$home" "$dir" ||
              refuse "the directory under the mount at $dir is not root's and could not be made so" \
                "mount --bind $home /mnt, look at /mnt/''${dir##*/}, move it away (mv -T; no chown, it follows a symlink), umount /mnt"
            ;;
          "")
            other=$(awk -v ds="$ds" '{ for (i = 7; $i != "-"; i++); if ($(i + 1) == "zfs" && $(i + 2) == ds) { print $5; exit } }' /proc/self/mountinfo)
            if [ -n "$other" ]; then
              refuse "$ds is mounted at $other, not at $dir" "zfs unmount $ds, and rm $dir if that is a symlink"
            fi
            case "$(stat -c '%F %u' "$dir" 2>/dev/null)" in
              "directory 0") ;;
              "") mkdir -m 0755 "$dir" ;;
              "directory "*)
                rmdir "$dir" 2>/dev/null ||
                  refuse "$dir is not root's and not empty; $ds would hide what is in it" "mv -T $dir $dir.old (and look through it)"
                mkdir -m 0755 "$dir"
                ;;
              *) refuse "$dir is not a directory: $(stat -c '%F of %U' "$dir")" "rm $dir" ;;
            esac
            if [ -z "$exists" ]; then
              zfs create -o canmount=noauto -o mountpoint="$dir" -o xattr=sa -o setuid=off -o devices=off \
                ${lib.optionalString (quota != null) "-o quota=${lib.escapeShellArg quota}"} "$ds"
            fi
            zfs mount "$ds"
            ;;
          *) refuse "something else is mounted at $dir: $at" "umount $dir" ;;
        esac
        # still or now: from here on the directory under it is root's
        [ "$(mounts)" = "zfs $ds /" ] || refuse "$ds is not mounted at $dir" "ls -ld $dir, and zfs unmount $ds if it is mounted elsewhere"

        # mounted by now: a quota below the dataset's use fails the unit, but
        # leaves the backup its data
        [ "$(zfs get -H -o value xattr "$ds")" = sa ] || zfs set xattr=sa "$ds"
        ${lib.optionalString (quota != null) ''
          if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec ${lib.escapeShellArg quota})" ]; then
            zfs set quota=${lib.escapeShellArg quota} "$ds"
          fi
        ''}
        chown ${user}:${user} "$dir"
        chmod 0700 "$dir"
      '';
    };
  # As uid webtor, in the running container: root inside is webtor.
  inContainer = pkgs.writeShellScript "webtor-exec" ''
    exec ${lib.getExe podman} exec -i webtor "$@"
  '';
  # psql on web-ui's database as uid webtor (SQL on stdin; args
  # without spaces, they pass through `su -c` in the container):
  # inside the container its own postgres, natively this host's (peer).
  pgBin = config.services.postgresql.finalPackage;
  appPsql = pkgs.writeShellScript "webtor-psql" (
    if cfg.native then
      ''exec ${pgBin}/bin/psql -h /run/postgresql -d ${native.db.app} "$@"''
    else
      ''exec ${inContainer} su -s /bin/sh postgres -c "psql -d app $*"''
  );
  pgDump = pkgs.writeShellScript "webtor-pgdump" ''
    set -eu
    if ! ${lib.getExe podman} container exists webtor; then
      echo "webtor-pgdump: container not running, keeping the last dump" >&2
      exit 0
    fi
    ${inContainer} su -s /bin/sh postgres -c pg_dumpall > ${stateDir}/dump/all.sql.new
    mv ${stateDir}/dump/all.sql.new ${stateDir}/dump/all.sql
  '';
  native = import ./native-names.nix;
in
{
  imports = [
    ../lan-front
    ./native.nix
    ./vault-remote.nix
    ./vault-gc.nix
  ];

  options.hyper.webtor = {
    enable = lib.mkEnableOption "Webtor self-hosted (torrent streaming) for the LAN, the hermes agents and pocket-id users";
    image = lib.mkOption {
      type = lib.types.str;
      # inputs bump: pins.json `webtor`
      default = "ghcr.io/webtor-io/self-hosted:2.2.4@sha256:86ba8f83b6d19cc499db955adfdc956ad2f07b2cdffca075d2fb41bdf1d48083";
      description = "Image reference, tag and digest (the digest decides).";
    };
    home = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/webtor";
      description = "Home of `webtor` (podman's image store) and parent of the datasets' mountpoints; root's, sticky and writable for `webtor`. Its own parents must be root's.";
    };
    dataDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/nobackup/webtor-data";
      description = "ZFS dataset for /data (download cache): unbacked, with `dataQuota`.";
    };
    dataQuota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      default = "200G";
      description = "ZFS quota of `dataDataset`.";
    };
    stateDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/webtor";
      description = "ZFS dataset for /pgdata and /storage: snapshotted and backed up (clan state `webtor`), with `stateQuota`.";
    };
    stateQuota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      default = "100G";
      description = "ZFS quota of `stateDataset` (every agent writes there; it is backed up).";
    };
    pgDataset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "zroot/root/webtor-pg";
      description = "ZFS dataset for the container's /pgdata (snapshotted and backed up with the state), apart from `stateDataset`: a full /storage (vault pledges, uploads) then cannot stop the database (som 2026-12-14: postgres PANICked on the state quota and the image's start script, which chowns /pgdata, failed until space came back). The cluster moves there once from `stateDataset` at the next container start (the old copy stays as stateDir/pgdata.moved). Null: /pgdata stays in `stateDataset`; after a move, setting it back to null needs pgdata.moved renamed to pgdata by hand first, or the image initialises an empty cluster. Container only.";
    };
    pgQuota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      default = "20G";
      description = "ZFS quota of `pgDataset`.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3340;
      description = "Port nginx serves Webtor on (LAN, agents, infra-space).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3341;
      description = "Loopback port the container publishes 8080 on (pasta, as uid webtor).";
    };
    publicHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public name behind pocket-id (../lan-front); also Webtor's DOMAIN.";
    };
    torznab = {
      indexers = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.coercedTo lib.types.str (url: { inherit url; }) (
            lib.types.submodule {
              options = {
                url = lib.mkOption {
                  type = lib.types.str;
                  description = "Torznab feed URL, without its API key.";
                };
                apiKeyFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Runtime path of the feed's API key (a clan var; letters and digits only), stored as the row's api_key; null: none.";
                };
                caps = lib.mkOption {
                  type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
                  default = null;
                  example = {
                    movieParams = [ "q" ];
                    categories = [ 2000 ];
                  };
                  description = "The row's caps snapshot (web-ui's TorznabCaps JSON: searchParams, movieParams, tvParams, categories), which picks the query shape: imdbid in movieParams/tvParams = search by IMDb id, else by title. Null: left as it is (a new row's is NULL: by id).";
                };
              };
            }
          )
        );
        default = { };
        example = {
          bitmagnet = "http://127.0.0.1:3333/torznab/api";
        };
        description = "Torznab feeds (name -> URL, or { url, apiKeyFile, caps }) bound to Webtor's account, upserted and enabled at every start (rows added in the UI are left alone; a feed removed here, or its old URL after a change, stays in the table: delete it in the UI).";
      };
      timeout = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[0-9]+s");
        default = null;
        example = "8s";
        description = "TORZNAB_TIMEOUT: one indexer search's budget (web-ui's default 12s). Without `wait` the add-on's stream list waits for the slowest indexer up to it.";
      };
      wait = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[0-9]+(ms|s)");
        default = null;
        example = "3s";
        description = "TORZNAB_WAIT (./web-ui-latency.patch): how long a stream list waits for one indexer; a search still running then goes on up to `timeout` in the background and its answer (kept 6 h as the last good one) serves the next lists. Null: the whole `timeout`.";
      };
      loopbackPorts = lib.mkOption {
        type = lib.types.listOf lib.types.port;
        default = [ ];
        description = "Host loopback TCP ports the container reaches at its own 127.0.0.1 (pasta -T) and uid webtor may connect to on lo: the indexers' listeners.";
      };
    };
    vaultCatalog = {
      bitmagnetUrl = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "http://127\\.0\\.0\\.1:[0-9]+/graphql");
        default = null;
        example = "http://127.0.0.1:3333/graphql";
        description = "bitmagnet's GraphQL on this host's loopback (its port must be in `torznab.loopbackPorts`): the IMDb id of a vault torrent for the add-on's vault catalogs (\"Vault\"). Null: not asked (the torrent name is looked up in Cinemeta only).";
      };
      cinemetaUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "https://v3-cinemeta.strem.io";
        description = "Cinemeta (Stremio's catalogue): names, posters and the title search for the vault catalogs. Null: not asked (items keep their torrent's name and a wtv: id).";
      };
    };
    trackers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # ngosang/trackerslist trackers_best (2026-12) plus the image's
      # default list; magnets from bitmagnet often carry no tracker, so
      # these are most of the peer sources besides the DHT.
      default = [
        "udp://open.stealth.si:80/announce"
        "udp://tracker.opentrackr.org:1337/announce"
        "udp://open.demonii.com:1337/announce"
        "udp://tracker.qu.ax:6969/announce"
        "udp://tracker.torrent.eu.org:451/announce"
        "udp://open.tracker.cl:1337/announce"
        "udp://exodus.desync.com:6969/announce"
        "udp://tracker-udp.gbitt.info:80/announce"
        "udp://tracker.corpscorp.online:80/announce"
        "udp://tracker.startwork.cv:1337/announce"
        "udp://tracker.bittor.pw:1337/announce"
        "udp://tracker2.dler.org:80/announce"
        "udp://explodie.org:6969/announce"
        "udp://tracker.tryhackx.org:6969/announce"
        "udp://bittorrent-tracker.e-n-c-r-y-p-t.net:1337/announce"
        "udp://tracker.auctor.tv:6969/announce"
        "http://tracker.dler.org:6969/announce"
        "https://tracker.pmman.tech:443/announce"
        "https://tracker.aburaya.live:443/announce"
      ];
      description = "Open trackers (DEFAULT_TRACKERS): announced by magnet2torrent on top of a magnet's own and added as an extra tier by torrent-store to every non-private torrent it stores.";
    };
    tunnel = lib.mkOption {
      type = lib.types.str;
      default = config.hyper.mullvadEgress.torrent;
      defaultText = lib.literalExpression "config.hyper.mullvadEgress.torrent";
      example = "crawler";
      description = "The ../mullvad-egress tunnel Webtor leaves through; with its `portForward` on, torrent-web-seeder listens on the forwarded port (container only).";
    };
    seederEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      # One stream as fast as the swarm allows (anacrolix defaults: 50
      # established, 25 half-open per torrent, 100 total, 10 dials/s,
      # high water 500; the seeder's readahead 20MB): a 4K stream got
      # ~0.7 MiB/s with a 20-piece window and idle peers.
      # MAX_READAHEAD 1GB: ~70 s of a Blu-ray remux at its 120 Mbit/s
      # peaks (256MB was ~17 s: a seek or a slow minute of the swarm
      # emptied it). A priority window, not RAM: pieces land on the
      # disk cache (dataDataset); each seek may fetch up to one window
      # for READER_LINGER (90 s). MAX_UNVERIFIED_BYTES 512MB: anacrolix's
      # default 64 MiB in flight is 4-8 pieces of a remux (8-16 MiB).
      # VAULT_YIELD_READAHEAD (pkgs/webtor viewer-first patch): Vault's
      # save of a torrent someone is watching keeps only 16MB of window.
      default = {
        MAX_READAHEAD = "1GB";
        MAX_UNVERIFIED_BYTES = "512MB";
        VAULT_YIELD_READAHEAD = "16MB";
        ESTABLISHED_CONNS_PER_TORRENT = "200";
        HALF_OPEN_CONNS_PER_TORRENT = "100";
        TOTAL_HALF_OPEN_CONNS = "400";
        TORRENT_PEERS_HIGH_WATER = "2000";
        TORRENT_PEERS_LOW_WATER = "300";
        DIAL_RATE_LIMIT = "60";
      };
      description = "Environment of torrent-web-seeder (its flags' env names: readahead, connection limits, dial rate).";
    };
    vaapiDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/dev/dri/renderD128";
      description = "VAAPI render node content-transcoder encodes video on (hardware decode, scale to 1080p BT.709 SDR, H.264), passed into the container or the native unit; a source whose GPU run fails is encoded in software from then on. The node is shared, nothing is reserved. Null: software only.";
    };
    native = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run Webtor's services natively (./native.nix: systemd units of uid webtor, packages built from source, this host's postgres) instead of the podman container.";
    };
    agents = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Hermes agents given WEBTOR_URL and WEBTOR_API_KEY (the agents' key, the admin account's library).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          cfg.vaultCatalog.bitmagnetUrl == null
          || lib.elem (lib.toInt (lib.elemAt (builtins.match "http://127\\.0\\.0\\.1:([0-9]+)/graphql" cfg.vaultCatalog.bitmagnetUrl) 0)) cfg.torznab.loopbackPorts;
        message = "hyper.webtor.vaultCatalog.bitmagnetUrl: its port must be in hyper.webtor.torznab.loopbackPorts (the container and uid webtor reach only those on loopback).";
      }
      {
        assertion = cfg.publicHost != null;
        message = "hyper.webtor.publicHost: DOMAIN is the public https name (a plain-http DOMAIN would put the session cookie on http).";
      }
      {
        assertion = !(cfg.vaultRemote.enable && cfg.native);
        message = "hyper.webtor.vaultRemote: container only (the native store's bucket path is ./native.nix's storageDir).";
      }
      {
        assertion = !(cfg.vaultRemote.enable && lib.hasPrefix "${cfg.home}/" "${cfg.vaultRemote.mountPoint}/");
        message = "hyper.webtor.vaultRemote.mountPoint: outside webtor's home (root works on that path and would follow webtor's symlink; the state dataset in it is snapshotted and backed up).";
      }
      {
        assertion = cfg.native || lib.hasSuffix "@${webUi.forImage}" cfg.image;
        message = "hyper.webtor.image moved: ./web-ui.nix rebuilds web-ui from the old image's commit and is mounted over the new image's. Move its rev, hashes and forImage to the web-ui commit the new image carries, or drop it if upstream's resolve stores the magnet before the file pick.";
      }
    ];

    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      # made by tmpfiles below (createHome would give it to webtor)
      home = cfg.home;
    }
    // lib.optionalAttrs (!cfg.native) {
      # rootless podman needs a user manager and /run/user/<uid>
      linger = true;
      subUidRanges = [
        {
          startUid = subIdStart;
          count = 65536;
        }
      ];
      subGidRanges = [
        {
          startGid = subIdStart;
          count = 65536;
        }
      ];
    };
    users.groups.${user}.gid = uid;
    # root's and sticky: webtor cannot replace the mountpoints in it (header)
    systemd.tmpfiles.settings.webtor.${cfg.home}.d = {
      user = "root";
      group = user;
      mode = "1770";
    };

    # Dave's login (after pocket-id) and the container's env file.
    clan.core.vars.generators.webtor-admin = {
      files.password.deploy = false;
      files.env = {
        owner = user;
        restartUnits = [ "${unit}.service" ];
      };
      runtimeInputs = [
        pkgs.pwgen
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        pwgen -s 32 1 | tr -d '\n' > "$out"/password
        {
          printf 'ADMIN_PASSWORD=%s\n' "$(cat "$out"/password)"
          # torrent-store's record key (private trackers), kept across
          # image upgrades (README: Private torrents)
          printf 'PRIVATE_TRACKERS_KEY=%s\n' "$(openssl rand -hex 32)"
        } > "$out"/env
      '';
    };
    # Webtor's SESSION_SECRET (signs the session cookie and the add-on's
    # /resolve links): the image generates it inside the container layer,
    # so every container recreate made a new one and every stream list a
    # player held answered 401 at /resolve. Its own generator: adding it to
    # webtor-admin would regenerate PRIVATE_TRACKERS_KEY.
    clan.core.vars.generators.webtor-session = {
      files.env = {
        owner = user;
        restartUnits = [ "${unit}.service" ];
      };
      runtimeInputs = [ pkgs.openssl ];
      script = ''
        printf 'SESSION_SECRET=%s\n' "$(openssl rand -hex 32)" > "$out"/env
      '';
    };
    # The hermes agents' API key (Bearer), a row of Webtor's access_token.
    clan.core.vars.generators.webtor-api = {
      # The agents read it at start (secretEnv): a new key restarts them too.
      files.key.restartUnits = [
        "webtor-provision.service"
      ]
      ++ map (a: "hermes-agent-${a}.service") cfg.agents;
      runtimeInputs = [ pkgs.util-linux pkgs.coreutils ];
      script = ''
        uuidgen -r | tr -d '\n' > "$out"/key
      '';
    };
    # The Stremio add-on's token (in the add-on URL; scope stremio:read).
    # Dave: `clan vars get som webtor-stremio/token`.
    clan.core.vars.generators.webtor-stremio = {
      files.token.restartUnits = [ "webtor-provision.service" ];
      runtimeInputs = [ pkgs.util-linux pkgs.coreutils ];
      script = ''
        uuidgen -r | tr -d '\n' > "$out"/token
      '';
    };

    # A changed storage unit restarts at the end of a switch (and the
    # container with it, Requires=), not stopped for the whole switch.
    systemd.services.webtor-storage-data = storageUnit "data" cfg.dataDataset dataDir cfg.dataQuota;
    systemd.services.webtor-storage-state = (storageUnit "state" cfg.stateDataset stateDir cfg.stateQuota) // {
      # as webtor, whose directory it is: root would follow its symlinks.
      # Only what is missing: the image gives pgdata to its postgres.
      postStart = ''
        # shellcheck disable=SC2016 # expands in the inner shell
        setpriv --reuid=${user} --regid=${user} --clear-groups --no-new-privs -- \
          ${pkgs.runtimeShell} -euc 'for d; do [ -d "$d" ] || mkdir -m 0700 "$d"; done' - \
          ${stateDir}/storage ${stateDir}/dump ${lib.optionalString (!pgSplit) "${stateDir}/pgdata"}
      '';
    };
    systemd.services.webtor-storage-pg = lib.mkIf pgSplit (storageUnit "pg" cfg.pgDataset pgMount cfg.pgQuota);

    virtualisation.podman.enable = lib.mkIf (!cfg.native) true;
    virtualisation.oci-containers.containers.webtor = lib.mkIf (!cfg.native) {
      inherit (cfg) image;
      pull = "missing";
      podman.user = user;
      ports = [ "${backend}:8080" ];
      volumes = [
        "${dataDir}:/data"
        "${pgDir}:/pgdata"
        "${stateDir}/storage:/storage"
        # the add-on's resolve fix (./web-ui.nix), over the image's binary
        "${webUi}/bin/web-ui:/app/web-ui/web-ui:ro"
        # upstream's templates with the "Dub (AI)" form (./web-ui-dub.patch)
        "${webUi.templates}:/app/web-ui/templates:ro"
        # the JS/CSS bundle built from the same patched tree
        # (./web-ui-discover.patch: Discover's watchlist, sort, Back), over
        # the image's
        "${webAssets}:/app/web-ui/assets/dist:ro"
        # content-transcoder with FFmpeg 7+ (transcoder above), and the
        # store its wrapper, FFmpeg and mesa's VAAPI driver are in
        "/nix/store:/nix/store:ro"
        "${transcoder}/bin/content-transcoder:/app/content-transcoder:ro"
        # the same commit's vault plus ../../../pkgs/webtor/vault-partial.patch
        # (it runs in /app/vault, whose migrations are the image's)
        "${vaultBin}/bin/vault:/app/vault/vault:ro"
      ]
      # the vault's bucket on the NFS share (./vault-remote.nix), over the
      # state dataset's storage/vault
      ++ lib.optional cfg.vaultRemote.enable "${cfg.vaultRemote.mountPoint}:/storage/vault:rslave"
      ++ lib.optional forwardPort
        # the same commit's seeder plus TORRENT_CLIENT_LISTEN_PORT
        "${seederStatic}/bin/torrent-web-seeder:/app/torrent-web-seeder:ro";
      environmentFiles = [
        vars.webtor-admin.files.env.path
        vars.webtor-session.files.env.path
      ]
      ++ lib.optional forwardPort forwardEnv;
      environment = {
        DOMAIN = "https://${cfg.publicHost}";
        # pocket-id is the login: no Webtor password, so every request
        # behind the gate is the one account (overrides the env file's).
        ADMIN_PASSWORD = "";
        # ./web-ui-resolve.patch: pocket-id gates access, so no password
        # is not an "open instance": no "set a password" banner.
        WEBTOR_EXTERNAL_AUTH = "true";
        ONLY_AUTHORIZED = "true";
        USE_EMBED = "false";
        DISABLE_EMBED = "true";
        # /data has the dataset's quota as its size (statfs): clean from
        # 15% free (30G of 200G) until 30% is.
        CLEANER_KEEP_FREE = "15%";
        CLEANER_FREE = "30%";
        # s6's with-contenv hands these to every service; common.env
        # only defaults DEFAULT_TRACKERS, the seeder's flags read theirs.
        DEFAULT_TRACKERS = lib.concatStringsSep "," cfg.trackers;
        # content-transcoder hands HEVC (4K, HDR10) to a browser that
        # declares it decodes it, as it is (content-transcoder's session docs,
        # "Capability"); empty (upstream's default) refuses 4K in the
        # browser with "Showing 4K in the browser is switched off". A
        # browser that can't gets the transcode or the download as before.
        PASSTHROUGH_VIDEO_CODECS = "hevc";
        # One account (Dave, the admin, via pocket-id): no 24 h freeze before
        # a Vault pledge can be removed (web-ui's vault-pledge-freeze-period).
        VAULT_PLEDGE_FREEZE_PERIOD = "0s";
        # a film without a pledge is deleted a day later (upstream's
        # default, pinned: ./vault-gc.nix counts on it)
        VAULT_RESOURCE_ABANDONED_EXPIRE_PERIOD = "24h";
      }
      // transcodeEnv
      // s3Env
      // cfg.seederEnv
      // torznabEnv
      // vaultCatalogEnv
      // lib.optionalAttrs cfg.vaultRemote.enable {
        AWS_UPLOAD_PART_SIZE = toString cfg.vaultRemote.partSize;
      };
      extraOptions = [
        # the container's processes stay in the unit's cgroup (limits below)
        "--cgroups=disabled"
        # DNS: the container asks pasta at 169.254.1.1, pasta asks the
        # tunnel's resolver (never /etc/resolv.conf's, which depends on
        # the mount namespace of podman's pause process); no gateway
        # mapping to this host's loopback.
        "--network=pasta:--dns-forward,169.254.1.1,--dns-host,${tunnelDns},--no-map-gw${
          lib.concatMapStrings (p: ",-T,${toString p}") cfg.torznab.loopbackPorts
        }"
        "--dns=169.254.1.1"
        # podman stop's grace after stopInside (TimeoutStopSec 180 covers
        # both): a slow checkpoint is not cut short at 10 s
        "--stop-timeout=60"
        # for startPodman
        "--conmon-pidfile=${conmonPid}"
      ]
      # the render node (world read-write on the host: rootless podman binds it)
      ++ lib.optional (cfg.vaapiDevice != null) "--device=${cfg.vaapiDevice}";
    };

    systemd.services.podman-webtor = lib.mkIf (!cfg.native) {
      requires = [
        "webtor-storage-data.service"
        "webtor-storage-state.service"
        # podman's runtime dir: its ExecStop umounts /run/user/<uid>, so
        # without this order a switch that stops it first left `podman
        # stop` without its state (som 2026-12-13: 3 min timeout, SIGKILL,
        # "database system was not properly shut down")
        "user-runtime-dir@${toString uid}.service"
      ]
      ++ lib.optional pgSplit "webtor-storage-pg.service"
      ++ lib.optional cfg.vaultRemote.enable "webtor-vault-mountpoint.service";
      after = [
        "webtor-storage-data.service"
        "webtor-storage-state.service"
        "user-runtime-dir@${toString uid}.service"
        # stopped before the user manager (podman's pause process lives there)
        "user@${toString uid}.service"
      ]
      ++ lib.optional pgSplit "webtor-storage-pg.service"
      # the share if it comes up; Webtor starts without it (non-vault
      # torrents play, the vault's stores fail until it is back)
      ++ lib.optionals cfg.vaultRemote.enable [
        cfg.vaultRemote.unit
        "webtor-vault-mountpoint.service"
      ]
      ++ lib.optional forwardPort "mullvad-egress-${cfg.tunnel}-portforward.service";
      # A changed container is restarted at the end of the switch, not
      # stopped at its start: Webtor is down for the restart (~5-10 s),
      # not for the whole switch.
      stopIfChanged = false;
      # the database's users and postgres stop cleanly before podman's stop
      # (a stop right after the port forward was switched on finds no
      # forward.conf yet: write it so podman can read its configuration)
      preStop = lib.mkBefore (lib.optionalString forwardPort "${writeForward} || true\n" + "${stopInside}");
      # the forwarded port's pasta option and the seeder's env (above); the
      # port forwarder's first round first, if the tunnel is up
      environment = lib.mkIf forwardPort { CONTAINERS_CONF_OVERRIDE = forwardConf; };
      wants = lib.optional forwardPort "mullvad-egress-${cfg.tunnel}-portforward.service";
      serviceConfig = {
        # before podman's own pre-start; /run/webtor is the unit's
        # RuntimeDirectory (oci-containers)
        # writeForward first: every podman call of the unit (the pg
        # migration too) reads CONTAINERS_CONF_OVERRIDE and fails without it
        ExecStartPre = lib.mkBefore (
          lib.optional forwardPort "${writeForward}"
          # Podman's pause process outlives the unit and keeps the mount
          # namespace, so the resolv.conf, of the unit that started it: an
          # image pull after the tunnel's resolver changed asked the old
          # one, which the kill switch refuses (som 2026-12-24: 2.2.4 not
          # pulled, Webtor down). End it (the container is stopped here);
          # the next podman call starts one in this unit's namespace.
          ++ [ "-${lib.getExe podman} system migrate" ]
          ++ lib.optional pgSplit "${migratePg}"
        );
        ExecStart = lib.mkForce "${startPodman}";
        # stopInside (postgres' checkpoint, up to 100 s), then podman stop
        TimeoutStopSec = lib.mkForce 180;
        RestartSec = 15;
        # Low priority; som is busy. Transcoding (ffmpeg) yields CPU by weight;
        # MemoryMax is a runaway guard (no MemoryHigh: it would swap the
        # stream's working set with the host's RAM free).
        MemoryMax = "8G";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "2G";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        # its working set (~0.9G at rest) stays in RAM under host pressure
        MemoryLow = "1G";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
        TasksMax = 4096;
      };
    };

    # Into the admin account (created as Webtor creates it: email "admin"):
    # the agents' key (hermes-agents, read and write), the add-on token
    # (stremio, stremio:read; the name the profile page shows) and the
    # Torznab indexers. It also deletes the token 'webdav-vault' of the
    # removed vault WebDAV (removed on Dave's request; drop this line once
    # som's database no longer has it).
    systemd.services.webtor-provision = {
      description = "Webtor: API key, add-on token, Torznab indexers";
      wantedBy = [ "${unit}.service" ];
      after = [ "${unit}.service" ];
      bindsTo = [ "${unit}.service" ];
      environment = podmanEnv;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = user;
        LoadCredential = [
          "key:${vars.webtor-api.files.key.path}"
          "stremio:${vars.webtor-stremio.files.token.path}"
        ]
        ++ lib.mapAttrsToList (name: i: "torznab-${name}:${i.apiKeyFile}") keyedIndexers;
        TimeoutStartSec = "15min";
      };
      path = [ pkgs.coreutils ];
      # psql terse and quiet, its output dropped: an error's DETAIL/LINE
      # context would echo the key into the journal.
      script = ''
        set -eu
        key=$(cat "$CREDENTIALS_DIRECTORY/key")
        stremio=$(cat "$CREDENTIALS_DIRECTORY/stremio")
        for v in "$key" "$stremio"; do
          case "$v" in *[!0-9a-f-]*|"") echo "webtor-provision: malformed token" >&2; exit 1 ;; esac
        done
        ${lib.concatStrings (
          lib.mapAttrsToList (name: _: ''
            ${credVar name}=$(cat "$CREDENTIALS_DIRECTORY/torznab-${name}")
            case "''$${credVar name}" in *[!A-Za-z0-9]*|"") echo "webtor-provision: malformed key of indexer ${name}" >&2; exit 1 ;; esac
          '') keyedIndexers
        )}
        # (natively the role has it as its default: ./native.nix, webtor-db;
        # SET needs a superuser)
        sql="${lib.optionalString (!cfg.native) "SET log_min_error_statement = panic;"}
        INSERT INTO \"user\" (email) VALUES ('admin') ON CONFLICT (email) DO NOTHING;
        INSERT INTO access_token (token, user_id, name, scope)
          SELECT '$key', user_id, 'hermes-agents', '{api:read,api:write}' FROM \"user\" WHERE email = 'admin'
          ON CONFLICT (user_id, name) DO UPDATE SET token = EXCLUDED.token, scope = EXCLUDED.scope, expires_at = NULL;
        INSERT INTO access_token (token, user_id, name, scope)
          SELECT '$stremio', user_id, 'stremio', '{stremio:read}' FROM \"user\" WHERE email = 'admin'
          ON CONFLICT (user_id, name) DO UPDATE SET token = EXCLUDED.token, scope = EXCLUDED.scope, expires_at = NULL;
        DELETE FROM access_token WHERE name = 'webdav-vault' AND user_id IN (SELECT user_id FROM \"user\" WHERE email = 'admin');
        ${lib.concatStrings (
          lib.mapAttrsToList (
            name: i:
            let
              key = if i.apiKeyFile != null then "'\$${credVar name}'" else "NULL";
              # inside the script's sql="..." (a double-quoted shell string)
              caps = if i.caps != null then "${dq (sqlStr (builtins.toJSON i.caps))}::jsonb" else "NULL";
            in
            ''
              INSERT INTO torznab_indexer (url, user_id, name, enabled, api_key, caps)
                SELECT ${sqlStr i.url}, user_id, ${sqlStr name}, true, ${key}, ${caps} FROM \"user\" WHERE email = 'admin'
                ON CONFLICT (url, user_id) DO UPDATE SET name = EXCLUDED.name, enabled = true${
                  lib.optionalString (i.apiKeyFile != null) ", api_key = EXCLUDED.api_key"
                }${lib.optionalString (i.caps != null) ", caps = EXCLUDED.caps"};
            ''
          ) cfg.torznab.indexers
        )}"
        # web-ui migrates the schema at its first start: wait for the tables.
        end=$((SECONDS + 600))
        while [ "$SECONDS" -lt "$end" ]; do
          if echo 'SELECT 1 FROM access_token, torznab_indexer LIMIT 0' | ${appPsql} -v ON_ERROR_STOP=1 -qtA >/dev/null 2>&1; then
            if printf '%s\n' "$sql" | ${appPsql} -v VERBOSITY=terse -v ON_ERROR_STOP=1 -q >/dev/null 2>&1; then
              exit 0
            fi
            echo "webtor-provision: writing the rows failed (psql output suppressed)" >&2
            exit 1
          fi
          sleep 1
        done
        echo "webtor-provision: no access_token table after 10 min" >&2
        exit 1
      '';
    };

    # Backup: the state dataset (borg, clan state), with a consistent
    # database dump next to the live files; natively the databases are this
    # host's, which ../postgres-dumps dumps.
    clan.core.state.webtor = {
      folders = [ stateDir ] ++ lib.optional pgSplit pgMount;
    }
    // lib.optionalAttrs (!cfg.native) {
      # A failing pre-backup command would cancel the whole host's backup.
      preBackupScript = ''
        ${config.systemd.package}/bin/systemctl start webtor-pgdump.service ||
          echo "webtor: dump failed, backing up the last one" >&2
      '';
    };
    systemd.services.webtor-pgdump = lib.mkIf (!cfg.native) {
      description = "Webtor: database dump for the backup";
      requires = [ "webtor-storage-state.service" ];
      after = [ "webtor-storage-state.service" ];
      environment = podmanEnv;
      serviceConfig = {
        Type = "oneshot";
        User = user;
        UMask = "0077";
      };
      script = "${pgDump}";
    };

    # Egress: Mullvad only (uid rules + kill switch) on the crawler tunnel
    # (hyper.mullvadEgress.crawler, like bitmagnet and tribler: its packet
    # rate must not get the default tunnel's key refused), the tunnels'
    # DNS, restarted on an exit change (torrent peers learned the old one).
    hyper.mullvadEgress = {
      tunnels.${cfg.tunnel} = {
        users = [ user ];
        restartOnExitChange = [ unit ];
        # a new forwarded port: restart, so pasta and the seeder take it
        portForward.restartUnits = lib.optional forwardPort unit;
      };
      dns.services = [ unit ];
    };
    # Off the tunnel, uid webtor (pasta's sockets: everything the
    # container sends) gets nothing but the tunnel's resolver and the
    # replies of its published port: no LAN, no mesh, no host loopback.
    # Native, it also dials its own services' loopback ports and postgres
    # (./native-names.nix; ./native.nix gates who answers there).
    networking.nftables.tables.webtor-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} jump webtor
        }
        chain webtor {
          oifname { ${tunnelIfaces} } accept
          ct state established,related accept
          ip daddr ${tunnelDns} meta l4proto { tcp, udp } th dport 53 accept
          ${lib.optionalString cfg.native ''
            oifname "lo" ip daddr 127.0.0.1 tcp dport { ${
              lib.concatMapStringsSep ", " toString (
                lib.attrValues native.ports
                ++ [
                  cfg.backendPort
                  config.services.postgresql.settings.port
                ]
              )
            } } accept
          ''}
          ${lib.optionalString (cfg.torznab.loopbackPorts != [ ]) ''
            oifname "lo" ip daddr 127.0.0.1 tcp dport { ${
              lib.concatMapStringsSep ", " toString cfg.torznab.loopbackPorts
            } } accept
          ''}
          meta l4proto tcp reject with tcp reset
          reject with icmpx admin-prohibited
        }
      '';
    };

    # Front (./front.nix): the app behind pocket-id, the API on the LAN
    # port, the add-on and signed file links ungated; Webtor's own session
    # cookie on the public vhost (the gate's never).
    services.nginx.appendHttpConfig = front.appendHttpConfig;
    hyper.lanFront.sites.webtor = {
      inherit (cfg) port publicHost;
      inherit (front) locations lanLocations publicLocations;
      passCookies = [ "session" ];
    };

    services.hyperhermes.skillDirs = [ "${skill}/share/skills" ];
    services.hyperhermes.agents = lib.genAttrs cfg.agents (_: {
      environment.WEBTOR_URL = "http://127.0.0.1:${toString cfg.port}";
      secretEnv.WEBTOR_API_KEY = vars.webtor-api.files.key.path;
    });
    hyper.infraSpace.guestModules = lib.optional config.hyper.infraSpace.hermes {
      infraSpace.hermes.extraSkills = [ skill ];
    };
  };
}
