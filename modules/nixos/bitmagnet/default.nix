# bitmagnet (BitTorrent DHT crawler, torrent metadata index and search:
# web UI, GraphQL API, Torznab) for the home LAN and som's hermes agents,
# on top of nixpkgs' services.bitmagnet. Imported by som only: it wires
# into som's own mechanisms (mullvad-egress, zt-eu-lan-guard, hyperhermes,
# infra-space).
#
#   - Database: som's one postgres (services.postgresql), its own role and
#     database `bitmagnet` (peer auth over the unix socket), the database in
#     its own tablespace on `dataset` (an unsnapshotted, unbacked nobackup
#     dataset: the index is churn and rebuilds itself by crawling). The
#     dataset is created by bitmagnet-storage, the role/tablespace/database
#     by bitmagnet-db (nixpkgs' ensureDatabases knows no tablespace).
#   - Egress: the static user `bitmagnet` is Mullvad-tunneled
#     (../mullvad-egress: DHT traffic, metadata fetches and TMDB leave from
#     Mullvad's exit, never som's address) and tunnelOnly: off the tunnel
#     it reaches only its own HTTP listener and the tunnel's DNS (peers a
#     DHT announces with LAN addresses stay unreachable). No inbound DHT
#     port: Mullvad forwards none.
#   - HTTP: bitmagnet listens on 127.0.0.1:`backendPort`; nginx serves it on
#     `port` (all addresses), opened in the firewall only on
#     `lanInterface` from the home LAN's IPv4 (../../../home-networks/sites.nix),
#     on ve-infra-space for the infra agent, and on loopback for every
#     noLan hermes agent (zt-eu-lan-guard's `noLan.localPorts`, answered by
#     nginx's uid only). No authentication: LAN and local accounts only.
#     ./web.nix narrows it: only the UI/API/Torznab handlers, a Host
#     allowlist (`hostNames`; DNS rebinding), JSON-only GraphQL POSTs
#     (no preflight-free cross-site mutations), CORS for the LAN name.
#   - Agents: the `bitmagnet` skill (./skill/SKILL.md) for every hermes
#     agent on som and the infra-space agent.
#   - Resources: the unit runs at low priority (CPU/IO weight, nice),
#     capped in memory and CPU, expendable under OOM; the dataset has a
#     `quota`.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.bitmagnet;
  user = "bitmagnet";
  uid = 1225; # ../vault-ids.nix ladder
  tablespaceDir = "${cfg.dataDir}/tablespace";
  homeLan = (import ../../../home-networks/sites.nix).sites.home.lan.ipv4;
  backend = "127.0.0.1:${toString cfg.backendPort}";
  psql = "${config.services.postgresql.finalPackage}/bin/psql";
  web = import ./web.nix { inherit lib; } {
    inherit backend;
    inherit (cfg) port hostNames;
    lanOrigin = "http://som.lan:${toString cfg.port}";
  };
  skill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "bitmagnet";
    src = lib.fileset.toSource {
      root = ./skill;
      fileset = ./skill/SKILL.md;
    };
  };
in
{
  options.hyper.bitmagnet = {
    enable = lib.mkEnableOption "bitmagnet for the LAN and the hermes agents";
    dataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/nobackup/bitmagnet";
      description = "ZFS dataset (created if missing, mounted at `dataDir`) holding the database's tablespace; meant to be unsnapshotted and unbacked.";
    };
    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/bitmagnet-db";
      description = "Mountpoint of `dataset`.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3333;
      description = "Port nginx serves bitmagnet on (LAN, agents, infra-space).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3335;
      description = "bitmagnet's own HTTP listener on 127.0.0.1.";
    };
    quota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGTP]";
      default = "100G";
      description = "ZFS quota of `dataset` (a size like 100G; never `none`), set at every start of bitmagnet-storage.";
    };
    hostNames = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      description = "Host header values nginx answers on `port` (names and addresses, without port; the first is the server name); any other is dropped.";
    };
    lanInterface = lib.mkOption {
      type = lib.types.str;
      example = "br0";
      description = "Interface of the home LAN; `port` opens there for its IPv4 only.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user}.uid = uid;
    users.groups.${user}.gid = uid;

    services.bitmagnet = {
      enable = true;
      # The database lives in its own tablespace: bitmagnet-db below.
      useLocalPostgresDB = false;
      settings = lib.recursiveUpdate web.settings {
        postgres = {
          host = "/run/postgresql";
          inherit user;
          name = "bitmagnet";
        };
        http_server.local_address = backend;
        # Crawler concurrency (default 10). Measured (som, behind Mullvad, no
        # inbound DHT port): 3 -> ~145 torrents/min on ~3% of a core; 30 ->
        # ~650/min at ~1600-2200 packets/s out of wg-mullvad. 100 (~3500/s,
        # ~2000 torrents/min) got the tunnel's device key refused by the
        # relay within ~5 min, twice in a row (2026-12-12: sg-sin-wg-003,
        # then -103; both kept refusing it while -001 took the same key),
        # which takes searx and every other tunneled user down with it.
        # Stay at 30 until the crawler has a Mullvad device of its own.
        dht_crawler.scaling_factor = 30;
      };
    };
    services.postgresql.enable = true;

    systemd.services.bitmagnet = {
      after = [ "bitmagnet-db.service" ];
      requires = [ "bitmagnet-db.service" ];
      serviceConfig = web.serviceConfig // {
        # A static uid for mullvad-egress' uid rules.
        DynamicUser = lib.mkForce false;
        MemoryHigh = "3G";
        MemoryMax = "6G";
        CPUQuota = "400%";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
        TasksMax = 512;
        RestartSec = 10;
      };
    };

    # The dataset (with its quota), mounted, with an empty postgres-owned tablespace dir.
    # Wanted, not required, by postgres: a failure here costs bitmagnet only.
    systemd.services.bitmagnet-storage = {
      description = "bitmagnet's ZFS dataset (database tablespace)";
      wantedBy = [ "postgresql.service" ];
      before = [ "postgresql.service" ];
      after = [ "zfs-mount.service" ];
      path = [ config.boot.zfs.package pkgs.util-linux ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        ds=${lib.escapeShellArg cfg.dataset}
        dir=${lib.escapeShellArg cfg.dataDir}
        if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
          zfs create -o mountpoint="$dir" -o quota=${lib.escapeShellArg cfg.quota} -o setuid=off -o devices=off -o exec=off "$ds"
        fi
        if [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
          echo "bitmagnet-storage: $ds is not mounted at $dir (mountpoint)" >&2
          exit 1
        fi
        # Existing datasets too (idempotent).
        if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec ${lib.escapeShellArg cfg.quota})" ]; then
          zfs set quota=${lib.escapeShellArg cfg.quota} "$ds"
        fi
        if [ "$(zfs get -H -o value mounted "$ds")" != yes ]; then
          zfs mount "$ds"
        fi
        mountpoint -q "$dir"
        install -d -m 0700 -o postgres -g postgres ${lib.escapeShellArg tablespaceDir}
      '';
    };
    # The tablespace is written by postgres itself ("-": the unit still
    # starts while the dataset is missing).
    systemd.services.postgresql.serviceConfig.ReadWritePaths = [ "-${cfg.dataDir}" ];

    systemd.services.bitmagnet-db = {
      description = "bitmagnet's postgres role, tablespace and database";
      requires = [
        "postgresql.service"
        "bitmagnet-storage.service"
      ];
      after = [
        "postgresql-setup.service"
        "bitmagnet-storage.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "postgres";
        Group = "postgres";
      };
      environment.PGPORT = toString config.services.postgresql.settings.port;
      script = ''
        set -eu
        q() { ${psql} -d postgres -v ON_ERROR_STOP=1 -tAc "$1"; }
        [ "$(q "SELECT 1 FROM pg_roles WHERE rolname = '${user}'")" = 1 ] ||
          q 'CREATE ROLE "${user}" LOGIN'
        [ "$(q "SELECT 1 FROM pg_tablespace WHERE spcname = 'bitmagnet'")" = 1 ] ||
          q "CREATE TABLESPACE bitmagnet LOCATION '${tablespaceDir}'"
        [ "$(q "SELECT 1 FROM pg_database WHERE datname = 'bitmagnet'")" = 1 ] ||
          q 'CREATE DATABASE bitmagnet OWNER "${user}" TABLESPACE bitmagnet'
      '';
    };

    # Through Mullvad, and off the tunnel only its own listener and DNS.
    # Restarted when the failover moves the tunnel to another relay: every
    # DHT node times out during the outage and is dropped from its routing
    # table, and the crawler re-seeds its bootstrap nodes only every 10 min
    # (upstream reseedBootstrapNodesInterval); the one re-seed in the
    # outage's wake got SERVFAIL from the tunnel's resolver, so it crawled
    # ~1 torrent/min until restarted (2026-12-12). Its node ID is random,
    # not derived from the exit address (no BEP 42), so a restart is all
    # it needs.
    hyper.mullvadEgress = {
      users = [ user ];
      dns.services = [ "bitmagnet" ];
      tunnelOnly.bitmagnet = [ backend ];
      restartOnExitChange = [ "bitmagnet" ];
    };

    services.nginx = {
      enable = true;
      inherit (web.nginx) appendHttpConfig virtualHosts;
    };

    networking.firewall.extraInputRules = ''
      iifname "${cfg.lanInterface}" ip saddr ${homeLan} tcp dport ${toString cfg.port} accept
    '';
    networking.firewall.interfaces."ve-infra-space".allowedTCPPorts = [ cfg.port ];

    # Every noLan agent may dial it on som's own addresses, answered only
    # by nginx (dave-hermes has no such gate).
    hyper.ztEuLanGuard.noLan.localPorts = [
      {
        inherit (cfg) port;
        owner = config.services.nginx.user;
      }
    ];

    services.hyperhermes.skillDirs = [ "${skill}/share/skills" ];
    hyper.infraSpace.guestModules = lib.optional config.hyper.infraSpace.hermes {
      infraSpace.hermes.extraSkills = [ skill ];
    };
  };
}
