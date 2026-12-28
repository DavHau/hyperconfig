# Tribler (BitTorrent client with its own peer-to-peer metadata network,
# IPv8) on som, next to ../bitmagnet, for METADATA DISCOVERY only: to
# compare how fast each learns about torrents. Headless core (`tribler
# --server`, ../../../pkgs/tribler: 8.4.3 on libtorrent 2.0) with its web
# UI. Imported by som only.
#
#   - What runs: the content discovery community (popularity gossip of
#     torrent health and remote search: what fills Tribler's metadata
#     store), the torrent checker (direct UDP/HTTP tracker scrapes over
#     the tunnel; feeds that gossip) and the DHT discovery community (IPv8
#     peers, not BitTorrent's DHT). Off: the anonymity tunnels
#     (`tunnel_community`: no relaying for others, no exit node), RSS, the
#     watch folder, version checks, the recommender, UPnP/NAT-PMP/LSD.
#     The package fixes IPv8 receiving with the tunnels off (its header).
#   - Not working, by design: libtorrent does nothing. Tribler opens a
#     libtorrent session only for a download or a metainfo lookup, and
#     lookups (the checker's swarm join when trackers report no peers,
#     the per-torrent health route) use hops -1 = at least 1 hop: a
#     session behind the Rust endpoint's SOCKS5 server on a random
#     127.0.0.1 port, which the loopback gate (../mullvad-egress
#     tunnelOnly) refuses (and without the tunnel community it has no
#     circuits anyway). So no BitTorrent DHT and no swarm joins; the
#     health route is not exposed either (./web.nix).
#   - No content: downloads default to 0 hops, seeding_mode "never", one
#     active download/seed at most, rate limits of 1 KiB/s each way, and the
#     API that starts downloads is never exposed (./web.nix); nothing auto-
#     downloads in 8.x (channels are gone).
#   - Tuning (discovery throughput), within som's shared conntrack (~262k,
#     bitmagnet uses ~20-40k): IPv8 walker target 60 peers per community
#     (20), content discovery max 100 peers (30), popularity gossip every
#     1 s (5 s) to 20 peers' health requests (5), remote queries to 40
#     peers (20); libtorrent connection limit 400. The package turns the
#     gossip constants into these TRIBLER_* variables.
#   - Egress: the static user `tribler` is VPN-tunneled on `tunnel`
#     (../mullvad-egress, default its `torrent` tunnel) and tunnelOnly: off
#     the tunnel only its own listener and the tunnel's DNS. No inbound
#     port (the ProtonVPN device's one forwarded port is Webtor's); IPv8
#     punches through by its walker.
#   - API key: clan vars generator `tribler-api` (never in the store);
#     Tribler reads it from CORE_API_KEY, nginx sends it server-side for
#     ./web.nix's read/search allowlist only (an include in /run).
#   - HTTP: Tribler on 127.0.0.1:`backendPort`; ../lan-front serves it on
#     `port` (LAN, infra-space, every noLan hermes agent; Host allowlist)
#     and at `publicHost` behind pocket-id.
#   - State on `dataset` (unsnapshotted, unbacked, `quota`); the unit at
#     low priority, capped in memory and CPU.
#   - Agents: the `tribler` skill (./skill/SKILL.md); `tribler-count`
#     prints both indexes' torrent counts for the comparison.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.tribler;
  user = "tribler";
  uid = 1226; # ../vault-ids.nix ladder
  tribler = pkgs.callPackage ../../../pkgs/tribler { };
  backend = "127.0.0.1:${toString cfg.backendPort}";
  keyFile = config.clan.core.vars.generators.tribler-api.files.key.path;
  keyInclude = "/run/tribler-nginx/api-key.conf";
  web = import ./web.nix { inherit lib; } { inherit backend keyInclude; };
  stateDir = cfg.dataDir;
  # Tribler's own config (state/8.0/configuration.json), rewritten at
  # every start from these keys over what Tribler saved (so UI changes do
  # not stick; this file is the truth). `api/key` comes from CORE_API_KEY.
  settings = {
    api = {
      http_enabled = true;
      http_host = "127.0.0.1";
      http_port = cfg.backendPort;
      https_enabled = false;
    };
    headless = true;
    statistics = true;
    content_discovery_community.enabled = true;
    database.enabled = true;
    dht_discovery.enabled = true;
    torrent_checker.enabled = true;
    tunnel_community.enabled = false;
    rss.enabled = false;
    watch_folder.enabled = false;
    versioning.enabled = false;
    recommender.enabled = false;
    rendezvous.enabled = false;
    libtorrent = {
      listen_interface = "0.0.0.0";
      port = cfg.libtorrentPort;
      dht = true;
      upnp = false;
      natpmp = false;
      lsd = false;
      utp = true;
      max_connections_download = 400;
      max_download_rate = 1;
      max_upload_rate = 1;
      active_downloads = 1;
      active_seeds = 1;
      active_limit = 50;
      active_dht_limit = 50;
      download_defaults = {
        anonymity_enabled = false;
        number_hops = 0;
        safeseeding_enabled = false;
        saveas = "${stateDir}/downloads";
        seeding_mode = "never";
        channel_download = false;
        add_download_to_channel = false;
      };
    };
  };
  settingsJson = pkgs.writeText "tribler-settings.json" (builtins.toJSON settings);
  # Merge settingsJson over the saved config (Tribler's DEFAULT_CONFIG
  # when there is none: a partial section would replace its defaults),
  # IPv8 on one fixed IPv4 port.
  pythonEnv = tribler.python.withPackages (ps: [ (ps.toPythonModule tribler) ]);
  mergeConfig = pkgs.writeText "tribler-merge-config.py" ''
    import copy, json, os, sys
    from tribler.tribler_config import DEFAULT_CONFIG
    path, overlay = sys.argv[1], sys.argv[2]
    try:
        with open(path) as f:
            cur = json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        cur = copy.deepcopy(DEFAULT_CONFIG)
    def merge(a, b):
        for k, v in b.items():
            if isinstance(v, dict) and isinstance(a.get(k), dict):
                merge(a[k], v)
            else:
                a[k] = v
    with open(overlay) as f:
        merge(cur, json.load(f))
    cur.setdefault("ipv8", copy.deepcopy(DEFAULT_CONFIG["ipv8"]))
    cur["ipv8"]["interfaces"] = [{"interface": "UDPIPv4", "ip": "0.0.0.0", "port": ${toString cfg.ipv8Port}}]
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump(cur, f, indent=4)
    os.replace(path + ".tmp", path)
  '';
  count = pkgs.writeShellApplication {
    name = "tribler-count";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      # Torrent counts of both local indexes, one line each, for measuring
      # discovery rates (./skill/SKILL.md). Through the LAN fronts, as the
      # agents reach them. bitmagnet: its torrent metrics (torrents created
      # per day, summed; within a few % of `select count(*) from torrents`,
      # which needs postgres access); Tribler: num_torrents of its metadata
      # store (regular torrents).
      t=$(curl -sf --max-time 20 http://127.0.0.1:${toString cfg.port}/api/statistics/tribler |
        jq -r '.tribler_statistics.num_torrents // .num_torrents // empty')
      b=$(curl -sf --max-time 20 -H 'Content-Type: application/json' \
        --data '{"query":"{ torrent { metrics(input: {bucketDuration: day}) { buckets { count updated } } } }"}' \
        http://127.0.0.1:${toString config.hyper.bitmagnet.port}/graphql |
        jq -r '[.data.torrent.metrics.buckets[] | select(.updated == false) | .count] | add // empty' || true)
      printf '%s tribler %s\n' "$(date +%s)" "''${t:-?}"
      printf '%s bitmagnet %s\n' "$(date +%s)" "''${b:-?}"
    '';
  };
  skill = inputs.hyperhermes.lib.mkAgentSkill pkgs {
    name = "tribler";
    src = lib.fileset.toSource {
      root = ./skill;
      fileset = ./skill/SKILL.md;
    };
  };
in
{
  imports = [ ../lan-front ];

  options.hyper.tribler = {
    enable = lib.mkEnableOption "Tribler (metadata discovery only) for the LAN and the hermes agents";
    dataset = lib.mkOption {
      type = lib.types.str;
      example = "zroot/root/nobackup/tribler";
      description = "ZFS dataset (created if missing, mounted at `dataDir`) holding Tribler's state; meant to be unsnapshotted and unbacked.";
    };
    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/tribler";
      description = "Mountpoint of `dataset`, Tribler's TSTATEDIR.";
    };
    quota = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[KMGTP]";
      default = "50G";
      description = "ZFS quota of `dataset`.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3336;
      description = "Port nginx serves Tribler on (LAN, agents, infra-space).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3337;
      description = "Tribler's REST API and web UI on 127.0.0.1.";
    };
    tunnel = lib.mkOption {
      type = lib.types.str;
      default = config.hyper.mullvadEgress.torrent;
      defaultText = lib.literalExpression "config.hyper.mullvadEgress.torrent";
      description = "The ../mullvad-egress tunnel Tribler leaves through.";
    };
    libtorrentPort = lib.mkOption {
      type = lib.types.port;
      default = 3338;
      description = "libtorrent's listen port (tunnel side; not forwarded).";
    };
    ipv8Port = lib.mkOption {
      type = lib.types.port;
      default = 3339;
      description = "IPv8's UDP port (IPv4; IPv6 is off: the tunnel's v6 is NATed alike).";
    };
    publicHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public name behind pocket-id (../lan-front).";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = cfg.dataDir;
    };
    users.groups.${user}.gid = uid;

    clan.core.vars.generators.tribler-api = {
      files.key = {
        owner = user;
        restartUnits = [
          "tribler.service"
          "tribler-nginx-key.service"
        ];
      };
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/key
      '';
    };

    systemd.services.tribler-storage = {
      description = "Tribler's ZFS dataset";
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
        ds=${lib.escapeShellArg cfg.dataset}
        dir=${lib.escapeShellArg cfg.dataDir}
        if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
          zfs create -o mountpoint="$dir" -o quota=${lib.escapeShellArg cfg.quota} -o setuid=off -o devices=off -o exec=off "$ds"
        fi
        if [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
          echo "tribler-storage: $ds is not mounted at $dir (mountpoint)" >&2
          exit 1
        fi
        if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec ${lib.escapeShellArg cfg.quota})" ]; then
          zfs set quota=${lib.escapeShellArg cfg.quota} "$ds"
        fi
        if [ "$(zfs get -H -o value mounted "$ds")" != yes ]; then
          zfs mount "$ds"
        fi
        mountpoint -q "$dir"
        chown ${user}:${user} "$dir"
        chmod 0700 "$dir"
      '';
    };

    # nginx's include with the key, in /run (root:nginx 0640).
    systemd.services.tribler-nginx-key = {
      description = "Tribler's API key as an nginx include";
      wantedBy = [ "nginx.service" ];
      before = [ "nginx.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "tribler-nginx";
        RuntimeDirectoryMode = "0750";
        RuntimeDirectoryPreserve = true;
        UMask = "0027";
      };
      script = ''
        set -eu
        key=$(cat ${keyFile})
        case "$key" in *[!0-9a-f]*|"") echo "tribler-nginx-key: bad key" >&2; exit 1 ;; esac
        printf 'proxy_set_header X-Api-Key "%s";\n' "$key" > ${keyInclude}.tmp
        chgrp ${config.services.nginx.group} ${keyInclude}.tmp
        mv ${keyInclude}.tmp ${keyInclude}
        chgrp ${config.services.nginx.group} /run/tribler-nginx
      '';
    };

    systemd.services.tribler = {
      description = "Tribler core (metadata discovery)";
      wantedBy = [ "multi-user.target" ];
      requires = [ "tribler-storage.service" ];
      after = [
        "tribler-storage.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      environment = {
        TSTATEDIR = cfg.dataDir;
        HOME = cfg.dataDir;
        TRIBLER_WALK_PEERS = "60";
        TRIBLER_CD_MAX_PEERS = "100";
        TRIBLER_CD_GOSSIP_INTERVAL = "1";
        TRIBLER_CD_HEALTH_REQUESTS = "20";
        TRIBLER_CD_QUERY_PEERS = "40";
      };
      # Tribler keeps its config in <TSTATEDIR>/8.0 (upgrade_script.TO).
      preStart = ''
        ${pythonEnv}/bin/python3 -P ${mergeConfig} ${cfg.dataDir}/8.0/configuration.json ${settingsJson}
      '';
      script = ''
        CORE_API_KEY=$(cat "$CREDENTIALS_DIRECTORY/api-key")
        export CORE_API_KEY
        exec ${lib.getExe tribler} --server --log-level WARNING
      '';
      serviceConfig = {
        User = user;
        Group = user;
        LoadCredential = [ "api-key:${keyFile}" ];
        WorkingDirectory = cfg.dataDir;
        Restart = "on-failure";
        RestartSec = 10;
        TimeoutStopSec = 60;
        # Sandbox.
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ cfg.dataDir ];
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
        ProcSubset = "pid";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
        SystemCallErrorNumber = "EPERM";
        UMask = "0077";
        # Low priority.
        MemoryMax = "4G";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "1G";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
        TasksMax = 512;
      };
    };

    # On its own `tunnel` (default hyper.mullvadEgress.torrent), like
    # bitmagnet; no forwarded port (Webtor has the tunnel's one).
    hyper.mullvadEgress = {
      tunnels.${cfg.tunnel}.users = [ user ];
      dns.services = [ "tribler" ];
      tunnelOnly.tribler = [ backend ];
    };

    services.nginx.appendHttpConfig = web.appendHttpConfig;
    systemd.services.nginx = {
      after = [ "tribler-nginx-key.service" ];
      wants = [ "tribler-nginx-key.service" ];
    };
    hyper.lanFront.sites.tribler = {
      inherit (cfg) port publicHost;
      inherit (web) locations;
    };

    environment.systemPackages = [ count ];
    services.hyperhermes.skillDirs = [ "${skill}/share/skills" ];
    hyper.infraSpace.guestModules = lib.optional config.hyper.infraSpace.hermes {
      infraSpace.hermes.extraSkills = [ skill ];
    };
  };
}
