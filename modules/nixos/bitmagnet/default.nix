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
#   - Egress: the static user `bitmagnet` is VPN-tunneled on `tunnel`
#     (../mullvad-egress, default its `crawler` tunnel, never the
#     `torrent` one: DHT traffic, metadata fetches and TMDB leave from the
#     VPN's exit, never som's address) and tunnelOnly: off the tunnel it
#     reaches only its own HTTP listener and the tunnel's DNS (peers a DHT
#     announces with LAN addresses stay unreachable). No inbound DHT port.
#   - HTTP: bitmagnet listens on 127.0.0.1:`backendPort`; ../lan-front
#     serves it on `port` to the LAN, infra-space and every noLan hermes
#     agent (Host allowlist, no login) and, with `publicHost`, publicly
#     behind pocket-id. ./web.nix narrows it on both: only the
#     UI/API/Torznab handlers, JSON-only GraphQL POSTs (no preflight-free
#     cross-site mutations), CORS for the LAN name.
#   - Webtor: with `webtorUrl` (default: ../webtor's public name when it
#     is enabled) a "Play in Webtor" button next to every magnet link of
#     the web UI (./web.nix, ./webtor-button.js).
#   - Agents: the `bitmagnet` skill (./skill/SKILL.md) for every hermes
#     agent on som and the infra-space agent.
#   - Banned names (child abuse material): kept out, counted daily and removed
#     by ./banlist.nix; the keywords beyond bitmagnet's own are the clan var
#     bitmagnet-banlist.
#   - Matching: a wrong film or series is worse than none. Upstream's title
#     search (up to five letters off, any namesake) is off; the flag
#     `loose_search_enabled` under settings.classifier.flags brings it back.
#     Instead ./strict-match.patch goes by the torrent's name and those of
#     its video files, mangled ones too, and only where everything agrees
#     (tag `strict-match`). ./rematch.nix does that for what was indexed
#     before, and corrects old matches that are provably wrong.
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
  backend = "127.0.0.1:${toString cfg.backendPort}";
  psql = "${config.services.postgresql.finalPackage}/bin/psql";
  web = import ./web.nix { inherit lib; } {
    inherit backend;
    lanOrigin = "http://som.lan:${toString cfg.port}";
    inherit (cfg) webtorUrl;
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
  imports = [
    ../lan-front
    ./banlist.nix
    ./rematch.nix
  ];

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
    tunnel = lib.mkOption {
      type = lib.types.str;
      default = config.hyper.mullvadEgress.crawler;
      defaultText = lib.literalExpression "config.hyper.mullvadEgress.crawler";
      description = "The ../mullvad-egress tunnel bitmagnet leaves through.";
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
    publicHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public name behind pocket-id (../lan-front).";
    };
    webtorUrl = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "https?://[A-Za-z0-9.-]+(:[0-9]+)?");
      default =
        if config.hyper.webtor.enable or false && config.hyper.webtor.publicHost or null != null then
          "https://${config.hyper.webtor.publicHost}"
        else
          null;
      defaultText = lib.literalExpression ''"https://''${config.hyper.webtor.publicHost}" when Webtor is enabled, else null'';
      description = "Webtor base URL for the web UI's \"Play in Webtor\" button next to each magnet link (opens <url>/ext/magnet?url=<magnet>; ./web.nix); null: no button.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user}.uid = uid;
    users.groups.${user}.gid = uid;

    services.bitmagnet = {
      enable = true;
      package = import ./package.nix { inherit pkgs; };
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
        # 30 is enough (Dave); the crawler tunnel (hyper.mullvadEgress.crawler)
        # keeps a refused key from cutting the other tunneled users.
        dht_crawler.scaling_factor = 30;
        # TMDB enrichment (canonical title, poster, TMDB/IMDb ids, genres;
        # Torznab's imdbid/tmdbid search depends on it) with our own key
        # (TMDB_API_KEY from the bitmagnet-tmdb var, below). With bitmagnet's
        # shared default key it throttles TMDB to 1 request/s, and movie/TV
        # torrents need 1-3 requests each: the classifier managed ~180
        # torrents/min while the crawler at 30 queues ~650/min, so the UI
        # fell ~220k torrents behind (2026-12-13), and TMDB was off for a
        # while. A personal key gets bitmagnet's default 20 requests/s.
        tmdb.enabled = true;
      };
    };

    # Our own TMDB v3 API key (a free developer key of an agent account).
    # Only the key, as an env file: bitmagnet reads TMDB_API_KEY from its
    # environment (config path tmdb.api_key). Set with
    # `printf 'TMDB_API_KEY=%s\n' <key> | clan vars set som bitmagnet-tmdb/env`.
    clan.core.vars.generators.bitmagnet-tmdb = {
      prompts.env = {
        description = "bitmagnet's TMDB env file: one line TMDB_API_KEY=<v3 key>";
        type = "hidden";
        persist = true;
      };
      files.env = {
        owner = user;
        restartUnits = [ "bitmagnet.service" ];
      };
    };
    # Private: published, it would be a search list. Format and sources are in
    # the file's own comments; `clan vars get som bitmagnet-banlist/terms`.
    # After a change: systemctl start --no-block bitmagnet-banlist-purge.
    clan.core.vars.generators.bitmagnet-banlist = {
      prompts.terms = {
        description = "further banned keywords for bitmagnet, one per line (modules/nixos/bitmagnet/banlist.nix)";
        type = "multiline-hidden";
        persist = true;
      };
      files.terms = {
        owner = user;
        restartUnits = [
          "bitmagnet.service"
          "bitmagnet-rematch.service"
          "bitmagnet-rematch-old.service"
        ];
      };
    };
    hyper.bitmagnetBanlist = {
      termsFile = config.clan.core.vars.generators.bitmagnet-banlist.files.terms.path;
      # Its stream lists keep an indexer's answers for up to 6 hours.
      restartAfterPurge = lib.optional (config.hyper.webtor.enable or false) (
        if config.hyper.webtor.native then "webtor-web-ui.service" else "podman-webtor.service"
      );
    };
    # 46 GB, all of it crawled (2026-12-28: 6.5 million torrents with 83
    # million files; no tag, no table of a person's data).
    hyper.postgresDumps.exclude.${user} =
      "an index crawled from the public DHT, which fills again by itself; nobody writes to it";
    services.postgresql = {
      enable = true;
      settings = {
        # postgres' default is 128MB: every insert touches ~20 indexes at
        # random, so pages were evicted and read again within seconds.
        shared_buffers = lib.mkDefault "1GB";
        # What reads the disk, per query (view pg_stat_statements in the
        # database `postgres`): queries are kept with their values cut out,
        # utility statements, which would keep theirs, are not recorded.
        shared_preload_libraries = [ "pg_stat_statements" ];
        "pg_stat_statements.track_utility" = false;
        track_io_timing = lib.mkDefault true;
      };
    };

    systemd.services.bitmagnet = {
      after = [ "bitmagnet-db.service" ];
      requires = [ "bitmagnet-db.service" ];
      serviceConfig = web.serviceConfig // {
        # A static uid for mullvad-egress' uid rules.
        DynamicUser = lib.mkForce false;
        MemoryMax = "6G";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "1536M";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
        TasksMax = 512;
        RestartSec = 10;
        EnvironmentFile = [ config.clan.core.vars.generators.bitmagnet-tmdb.files.env.path ];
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
        # postgres reads 8K pages at random: with ZFS' default 128K records
        # each miss reads (and caches) up to 16 times that. Counts for files
        # written from now on; existing ones keep their records.
        if [ "$(zfs get -H -p -o value recordsize "$ds")" != 16384 ]; then
          zfs set recordsize=16K "$ds"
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
        # No DETAIL lines: they name the hash of a torrent that was removed while
        # bitmagnet still wrote its seeders (./banlist.nix).
        q 'ALTER ROLE "${user}" SET log_error_verbosity = terse'
        # Statistics only: never keeps bitmagnet from starting.
        q 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements' || true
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
    # On its own `tunnel`, default the crawler tunnel: its packet rate
    # (~800 packets/s to ~250 new addresses/s) gets a Mullvad device key
    # refused, which must not cut the other users, and gets som's address
    # blocked by a ProtonVPN server for a while: on 2026-12-20, on Proton
    # (the `torrent` tunnel), every server stopped answering som 3-4 min
    # after the switch to it (from som's address only; the same key from
    # another address handshook at once), and the failover moved Webtor's
    # tunnel every 10 min. It needs no forwarded port (outbound crawl).
    hyper.mullvadEgress = {
      tunnels.${cfg.tunnel} = {
        users = [ user ];
        restartOnExitChange = [ "bitmagnet" ];
      };
      dns.services = [
        "bitmagnet"
        "bitmagnet-rematch"
        "bitmagnet-rematch-old"
      ];
      tunnelOnly = {
        bitmagnet = [ backend ];
        # They serve nothing; their uid may reach what bitmagnet's may.
        bitmagnet-rematch = [ backend ];
        bitmagnet-rematch-old = [ backend ];
      };
    };

    services.nginx.appendHttpConfig = web.appendHttpConfig;
    hyper.lanFront.sites.bitmagnet = {
      inherit (cfg) port publicHost;
      inherit (web) locations;
    };

    services.hyperhermes.skillDirs = [ "${skill}/share/skills" ];
    hyper.infraSpace.guestModules = lib.optional config.hyper.infraSpace.hermes {
      infraSpace.hermes.extraSkills = [ skill ];
    };
  };
}
