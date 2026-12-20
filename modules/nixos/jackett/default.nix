# Jackett (Torznab proxy for public torrent sites) on som, its searches
# leaving through a VPN tunnel only, for Webtor's add-on search and the
# LAN's Torznab clients. Imported by som only (machines/som/jackett.nix):
# it wires into som's own mechanisms (mullvad-egress, lan-front).
#
#   - Service: nixpkgs' services.jackett as its static user `jackett`
#     (nixpkgs' uid 276), listening on 127.0.0.1:`backendPort` only
#     (LocalBindAddress, AllowExternal off, rewritten at every start);
#     only root and nginx may dial that port.
#   - Egress: uid jackett is in `hyper.mullvadEgress.tunnels.<tunnel>`
#     (default: the torrent clients' tunnel, hyper.mullvadEgress.torrent)
#     (../mullvad-egress: kill switch, the tunnel's resolver) and
#     tunnelOnly: off the tunnel it reaches only its own listener and its
#     resolver. The sites it scrapes see the tunnel's exit, never som's
#     or the home address.
#   - API key: clan var `jackett-api` (32 characters, Jackett's format),
#     written into ServerConfig.json's APIKey before every start, so a
#     key reset in the UI does not stick. Webtor gets it as its indexer
#     row's api_key (../webtor `torznab.indexers.<n>.apiKeyFile`). It
#     travels in the query string (Jackett takes no header), so the
#     fronts log no request of this site (lan-front `quietLogs`).
#   - Indexers: ./indexers.json (site settings only; no tracker logins,
#     cookies or keys) is installed once into an empty Indexers/ (marker
#     file `.seeded`); later changes in the UI stay.
#   - HTTP (../lan-front, ./front.nix): Jackett has no login of its own
#     (no admin password: anyone reaching it has its whole admin API).
#     So the LAN/agent `port` serves only the Torznab feeds and download
#     links (key-checked by Jackett); the UI and admin API only at
#     `publicHost` behind pocket-id (any pocket-id user is Jackett's admin
#     there, as with the other lan-front UIs; egress stays tunnel-only and
#     preStart resets bind, port and key at each start). Webtor reaches the LAN port on its
#     own 127.0.0.1 (pasta forward, ../webtor `torznab.loopbackPorts`).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.jackett;
  user = config.services.jackett.user;
  backend = "127.0.0.1:${toString cfg.backendPort}";
  front = import ./front.nix { inherit lib; } { inherit backend; };
  keyPath = config.clan.core.vars.generators.jackett-api.files.key.path;
  dataDir = config.services.jackett.dataDir;
  seed = ./indexers.json;
  gate = import ../loopback-gate.nix { inherit lib; };
in
{
  options.hyper.jackett = {
    enable = lib.mkEnableOption "Jackett behind the tunnel and the LAN front";
    port = lib.mkOption {
      type = lib.types.port;
      default = 9117;
      description = "LAN/agent port nginx serves Jackett's Torznab feeds on (Jackett's usual port).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3348;
      description = "Jackett's own listener on 127.0.0.1.";
    };
    publicHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Public name of the UI behind pocket-id (../lan-front); null: no UI.";
    };
    tunnel = lib.mkOption {
      type = lib.types.str;
      default = config.hyper.mullvadEgress.torrent;
      defaultText = lib.literalExpression "config.hyper.mullvadEgress.torrent";
      example = "proton";
      description = "hyper.mullvadEgress tunnel Jackett's traffic leaves through (default: the torrent clients' tunnel, ProtonVPN when it is configured).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !lib.elem cfg.backendPort (
          lib.mapAttrsToList (_: s: s.port) (lib.filterAttrs (n: _: n != "jackett") config.hyper.lanFront.sites)
        );
        message = "hyper.jackett.backendPort ${toString cfg.backendPort} is another lan-front site's port.";
      }
    ];

    services.jackett = {
      enable = true;
      port = cfg.backendPort;
    };

    # Set by hand (imported from the old instance, so its clients keep
    # their key), never generated: a fresh random key would break them.
    clan.core.vars.generators.jackett-api = {
      files.key = {
        owner = user;
        restartUnits = [
          "jackett.service"
          "webtor-provision.service"
        ];
      };
      script = ''
        echo "jackett-api: set by hand (clan vars set som jackett-api/key; 32 lowercase letters/digits)" >&2
        exit 1
      '';
    };

    systemd.services.jackett = {
      path = [ pkgs.jq ];
      # IPv4 only. .NET connects to a site's AAAA first and has no fast
      # fallback (no happy eyeballs): through a tunnel whose IPv6 is dead
      # (some ProtonVPN servers pass no IPv6 while IPv4 works, som
      # 2026-12-20) every Cloudflare-fronted site hung to HttpClient's 100 s
      # timeout and the aggregate feed took 40 s per search; IPv4 only,
      # the same searches answered in 0.5-1.2 s. The sites all have IPv4.
      environment.DOTNET_SYSTEM_NET_DISABLEIPV6 = "1";
      serviceConfig = {
        LoadCredential = [ "key:${keyPath}" ];
        MemoryMax = "1G";
        # A runaway guard with a fair share of swap (never 0: the host must
        # be able to swap it under its own pressure); stuck reclaiming at
        # the guard, oomd ends it and Restart= brings it back.
        MemorySwapMax = "256M";
        ManagedOOMMemoryPressure = "kill";
        ManagedOOMMemoryPressureLimit = "50%";
        ManagedOOMMemoryPressureDurationSec = "20s";
        Nice = 10;
      };
      preStart = ''
        set -eu
        key=$(cat "$CREDENTIALS_DIRECTORY/key")
        if ! printf '%s' "$key" | grep -Eqx '[a-z0-9]{32}'; then
          echo "jackett: malformed API key" >&2
          exit 1
        fi
        conf=${dataDir}/ServerConfig.json
        [ -s "$conf" ] || echo '{}' > "$conf"
        # the key via the environment, never argv
        KEY=$key jq '.APIKey = env.KEY | .AllowExternal = false
          | .LocalBindAddress = "127.0.0.1" | .UpdateDisabled = true
          | .Port = ${toString cfg.backendPort}' "$conf" > "$conf.tmp"
        mv "$conf.tmp" "$conf"
        if [ ! -e ${dataDir}/Indexers/.seeded ]; then
          mkdir -p ${dataDir}/Indexers
          for id in $(jq -r 'keys[]' ${seed}); do
            [ -e "${dataDir}/Indexers/$id.json" ] || jq --arg id "$id" '.[$id]' ${seed} > "${dataDir}/Indexers/$id.json"
          done
          touch ${dataDir}/Indexers/.seeded
        fi
      '';
    };

    hyper.mullvadEgress = {
      tunnels.${cfg.tunnel}.users = [ user ];
      dns.services = [ "jackett" ];
      tunnelOnly.jackett = [ backend ];
    };

    # Jackett's listener: root and nginx dial it, nobody else.
    networking.nftables.tables.jackett-loopback = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
        ${lib.concatMapStrings (r: "  ${r}\n") (
          gate.allowOnlyRules {
            inherit config;
            where = "hyper.jackett";
            port = cfg.backendPort;
            users = [ config.services.nginx.user ];
          }
        )}}
      '';
    };

    hyper.lanFront.sites.jackett = {
      inherit (cfg) port publicHost;
      inherit (front) locations lanLocations;
      quietLogs = true;
    };
  };
}
