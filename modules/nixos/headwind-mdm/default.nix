# Headwind MDM on som at `publicHost` (mdm.davhau.com): the server
# (./server.nix), our agent build signed on the host (./agent-sign.nix,
# ./agent), the front through ../lan-front, the state on a backed-up ZFS
# dataset. Plan, status and how to add phones/apps: docs/headwind-mdm.md.
#
# Exposure (./web.nix): one public vhost, TLS (DNS-01 certificate) and
# A/AAAA records as every lan-front site; no LAN port (nothing on som
# needs it).
#   - Admin web UI and its API: pocket-id first (lan-front's gate), then
#     Headwind's own login (`adminLogin`, password: `clan vars get som
#     headwind-mdm/admin-password`).
#   - The agent's endpoints: public without pocket-id, an allowlist of
#     method+path from the agent's source, rate and size limited; the
#     configuration, push and file calls signed with the hash secret (the
#     server checks; the status report is unsigned upstream: ./web.nix),
#     our APK only with its signature (nginx checks); /agent.json public.
#   - Push: HTTPS long polling over the same vhost; no MQTT port.
# Storage: `stateDataset` (quota `stateQuota`) at /var/lib/headwind-mdm,
# in clan state `headwind-mdm` (som's nightly borg) with a pg_dumpall
# taken before each backup. Quota set at create and re-applied on every
# start of headwind-mdm-storage.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  exposure = config.services.hyperhermes.exposure;
  user = "headwind-mdm";
  web = import ./web.nix { inherit lib; } {
    backend = "127.0.0.1:${toString cfg.port}";
    apkGateInclude = "/run/headwind-mdm-nginx/apk-gate*.conf";
    apkFile = cfg.agent.file;
    agentJson = "${cfg.stateDir}/agent/agent.json";
    enrollDir = "/run/headwind-mdm-enroll";
  };
in
{
  imports = [
    ../lan-front
    ./server.nix
    ./secrets.nix
    ./agent-sign.nix
  ];

  options.hyper.headwindMdm = {
    stateDataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/headwind-mdm";
      description = "ZFS dataset mounted at stateDir: snapshotted and backed up (clan state `headwind-mdm`).";
    };
    stateQuota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGT]";
      default = "10G";
      description = "ZFS quota of `stateDataset`.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.headwind-mdm-storage = {
      description = "Headwind MDM's ZFS dataset";
      after = [ "zfs-mount.service" ];
      path = [
        config.boot.zfs.package
        pkgs.util-linux
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        ds=${lib.escapeShellArg cfg.stateDataset}
        dir=${lib.escapeShellArg cfg.stateDir}
        quota=${lib.escapeShellArg cfg.stateQuota}
        if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
          zfs create -o mountpoint="$dir" -o setuid=off -o devices=off -o exec=off -o quota="$quota" "$ds"
        fi
        if [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
          echo "headwind-mdm-storage: $ds is not mounted at $dir (mountpoint)" >&2
          exit 1
        fi
        if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec "$quota")" ]; then
          zfs set quota="$quota" "$ds"
        fi
        if [ "$(zfs get -H -o value mounted "$ds")" != yes ]; then
          zfs mount "$ds"
        fi
        mountpoint -q "$dir"
        chown ${user}:${user} "$dir"
        chmod 0711 "$dir"
      '';
    };
    systemd.services.headwind-mdm-postgres = {
      requires = [ "headwind-mdm-storage.service" ];
      after = [ "headwind-mdm-storage.service" ];
    };
    systemd.services.headwind-mdm-agent-sign = {
      requires = [ "headwind-mdm-storage.service" ];
      after = [ "headwind-mdm-storage.service" ];
    };

    clan.core.state.headwind-mdm = {
      folders = [ cfg.stateDir ];
      # A failing pre-backup command would cancel the whole host's backup.
      preBackupScript = ''
        ${config.systemd.package}/bin/systemctl start headwind-mdm-pgdump.service ||
          echo "headwind-mdm: dump failed, backing up the last one" >&2
      '';
    };

    hyper.lanFront.sites.headwind-mdm = {
      port = null;
      inherit (cfg) publicHost;
      inherit (web) locations publicLocations;
      # Headwind's own session cookie (session.class Db); the gate's never
      passCookies = [ "hsid" ];
    };
    services.nginx.appendHttpConfig = web.appendHttpConfig;
    assertions = [
      {
        assertion = exposure.enable;
        message = "hyper.headwindMdm needs services.hyperhermes.exposure (TLS, DNS).";
      }
    ];
  };
}
