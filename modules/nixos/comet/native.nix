# Comet without podman (`hyper.comet.native`, ./default.nix): Comet built
# from source (../../../pkgs/comet, the commit ./image.nix's image carries)
# as the systemd unit `comet` of the static user `comet` (same uid as the
# container's, so mullvad-egress' per-uid rules and the files under
# `home` stay as they are). What ./default.nix shares with the container
# (user, token var, egress on the default tunnel with tunnelOnly, the
# comet-egress table, the LAN front) is unchanged; here only what the
# container held:
#   - The unit: ./env.nix's environment with Comet listening on
#     127.0.0.1:`backendPort` itself (the container's pasta forward is
#     gone) and its SQLite file at `home`/data/comet.db (the container's
#     /app/data/comet.db: the same file, so the cache carries over), the
#     token env file from the comet-addon var; hardened (read-only system
#     but data/, own /tmp, no capabilities, no new privileges), the
#     container's CPU/memory/IO limits and low priority.
#   - Loopback: only uid comet may answer on `backendPort` (accept-then-
#     drop on the SYN-ACK, so a listener another account binds while the
#     unit is down gets no handshake: nginx sends the add-on token there),
#     and only root, nginx and comet may dial it (the container's forward
#     had no such gate; nothing else needs it).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.comet;
  user = "comet";
  comet = pkgs.callPackage ../../../pkgs/comet { };
  vars = config.clan.core.vars.generators;
  dataDir = "${cfg.home}/data";
in
{
  config = lib.mkIf (cfg.enable && cfg.native) {
    systemd.services.comet = {
      description = "Comet, the Stremio/Nuvio add-on (bitmagnet streams)";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "bitmagnet.service"
      ];
      wants = [ "network-online.target" ];
      environment =
        import ./env.nix {
          bitmagnetUrl = "http://127.0.0.1:${toString cfg.bitmagnetPort}";
        }
        // {
          FASTAPI_HOST = "127.0.0.1";
          FASTAPI_PORT = toString cfg.backendPort;
          DATABASE_PATH = "${dataDir}/comet.db";
          # upstream's defaults are relative to /app: keep them in data/
          PUBLIC_API_TOKEN_FILE = "${dataDir}/public_api_token.txt";
          PROMETHEUS_MULTIPROC_DIR = "/tmp/comet-prometheus";
          TZ = "UTC";
          # upstream's image runs on jemalloc with these settings; the
          # memory limits below were sized on that
          LD_PRELOAD = "${pkgs.jemalloc}/lib/libjemalloc.so.2";
          PYTHONMALLOC = "malloc";
          MALLOC_CONF = "background_thread:true,dirty_decay_ms:5000,muzzy_decay_ms:0,narenas:2";
        };
      serviceConfig = {
        User = user;
        Group = user;
        ExecStart = lib.getExe comet;
        EnvironmentFile = [ vars.comet-addon.files.env.path ];
        Restart = "on-failure";
        RestartSec = 15;
        # the container's limits (./default.nix)
        MemoryMax = "2G";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "512M";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
        ReadWritePaths = [ dataDir ];
        UMask = "0077";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        # hides /proc/meminfo: only mediaflow's debrid-stream prebuffer
        # reads it (psutil), off here (PROXY_DEBRID_STREAM=False, playback
        # refused at the front); jemalloc then also misses
        # vm/overcommit_memory and assumes no overcommit (RSS shape only)
        ProcSubset = "pid";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        # not MemoryDenyWriteExecute: cffi/ctypes callbacks (curl_cffi,
        # Comet's malloc_trim) need writable+executable trampolines
        CapabilityBoundingSet = [ "" ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
      };
    };

    networking.nftables.tables.comet-loopback = {
      family = "inet";
      content =
        let
          uid = toString config.users.users.${user}.uid;
          nginxUid = toString config.users.users.${config.services.nginx.user}.uid;
          port = toString cfg.backendPort;
        in
        ''
          chain output {
            type filter hook output priority filter - 1; policy accept;
            oifname "lo" tcp dport ${port} tcp flags syn / syn,ack meta skuid != { 0, ${uid}, ${nginxUid} } reject with tcp reset
            # accept-then-drop: a SYN-cookie SYN-ACK has no socket (no
            # skuid), so it must fall through to the drop
            oifname "lo" tcp sport ${port} tcp flags syn,ack / syn,ack meta skuid ${uid} accept
            oifname "lo" tcp sport ${port} tcp flags syn,ack / syn,ack drop
          }
        '';
    };
    networking.nftables.enable = true;
  };
}
