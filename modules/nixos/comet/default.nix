# Comet (github.com/g0ldyy/comet, GPL-3.0): a Stremio/Nuvio stream add-on
# that searches this host's bitmagnet (Torznab, by IMDb id + season/episode)
# and answers plain torrent streams (infoHash + DHT/tracker sources), so a
# client with its own torrent engine (NuvioTV's P2P player) streams the
# torrent itself. The server-side path (som streams, the client gets HTTP)
# is ../webtor's add-on; ../../../docs/nuvio-tv.md compares both. Imported
# by som only: it wires into som's own mechanisms (mullvad-egress,
# lan-front).
#
#   - Container: rootless podman as the static user `comet` (uid below),
#     upstream's image pinned by digest (./image.nix; ghcr publishes only
#     `latest` and sha-<commit> tags, the digest decides). Its
#     network is pasta: everything the container sends leaves from a socket
#     of uid `comet` on this host.
#   - Scrapers (./env.nix): bitmagnet only (SCRAPE_BITMAGNET=live, BITMAGNET_URL =
#     bitmagnet's own listener on this host's loopback, pasta -T forwards
#     it); every other scraper, the debrid stream proxy, CometNet, the
#     background scraper, DMM ingest, tracker-list and anime-mapping
#     downloads off. No debrid keys exist here, and StremThru (which a
#     debrid service named in a config URL would be queried through, with
#     that URL's key) points at a refused local port.
#   - Egress: uid `comet` is on the DEFAULT Mullvad tunnel (not the crawler
#     one: a few metadata requests per title). Comet looks up a title's
#     name/year/aliases at Cinemeta (v3-cinemeta.strem.io) and IMDb's
#     suggestion API before searching; those leave through Mullvad or not
#     at all. tunnelOnly: off the tunnel it reaches only its own loopback
#     listener, bitmagnet's and the tunnel's DNS (no other loopback
#     service); the comet-egress table refuses uid comet the LAN and the
#     meshes outright (every socket of the uid, like ../webtor's).
#   - Access: Stremio/Nuvio add-ons cannot log in (no pocket-id), so the
#     add-on routes live under Comet's token prefix /s/<token>/ (generator
#     comet-addon, PUBLIC_API_TOKEN; the token is in the add-on URL like
#     Webtor's). ../lan-front serves it on `port` to the LAN and the agents
#     only (no public name: the TV is on the LAN), and nginx passes only
#     /s/<token>/manifest.json and /s/<token>/[<config>/]stream/...; the
#     configure page, the admin dashboard (random password, never shown),
#     Kodi/ChillLink/Torznab endpoints and everything else are refused
#     (./front.nix). nginx keeps /s/ out of its access log (the error log
#     may still name a 429/502 request line); Comet logs request paths in its own journal, which only root
#     reads (the token appears there, as with any add-on URL).
#   - Storage: SQLite cache (torrents, metadata) in StateDirectory
#     /var/lib/comet (disposable: Comet rebuilds it by searching again).
#   - Resources: low priority, capped memory/CPU, --cgroups=disabled keeps
#     the container's processes in the unit's cgroup.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.comet;
  user = "comet";
  uid = 1229; # ../vault-ids.nix ladder
  # Container uids 1..65535 on the host; none has a socket outside the
  # container's network namespace.
  subIdStart = 1879113728; # 0x70010000, ../vault-ids.nix
  unit = "podman-comet";
  backend = "127.0.0.1:${toString cfg.backendPort}";
  vars = config.clan.core.vars.generators;
  pin = import ./image.nix;
  front = import ./front.nix { inherit lib; } { inherit backend; };
in
{
  imports = [ ../lan-front ];

  options.hyper.comet = {
    enable = lib.mkEnableOption "Comet, a Stremio/Nuvio add-on answering torrent streams from bitmagnet, on the LAN";
    image = lib.mkOption {
      type = lib.types.str;
      default = "${pin.name}:latest@${pin.digest}";
      defaultText = lib.literalExpression "./image.nix";
      description = "Image reference with digest (the digest decides).";
    };
    home = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/comet";
      description = "Home of `comet`: podman's image store and Comet's SQLite cache (data/).";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3344;
      description = "Port nginx serves the add-on on (LAN, agents, infra-space).";
    };
    backendPort = lib.mkOption {
      type = lib.types.port;
      default = 3345;
      description = "Loopback port the container publishes Comet's 8000 on (pasta, as uid comet).";
    };
    bitmagnetPort = lib.mkOption {
      type = lib.types.port;
      default = config.hyper.bitmagnet.backendPort or 3335;
      defaultText = lib.literalExpression "config.hyper.bitmagnet.backendPort";
      description = "bitmagnet's own HTTP listener on 127.0.0.1 (Torznab at /torznab/api); the container reaches it at its own 127.0.0.1 (pasta -T).";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = cfg.home;
      createHome = true;
      homeMode = "0700";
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

    # The add-on token (the /s/<token>/ prefix in the add-on URL).
    # Dave: `clan vars get som comet-addon/token`.
    clan.core.vars.generators.comet-addon = {
      files.env = {
        owner = user;
        restartUnits = [ "${unit}.service" ];
      };
      files.token.deploy = false;
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 24 | tr -d '\n' > "$out"/token
        {
          printf 'PUBLIC_API_TOKEN=%s\n' "$(cat "$out"/token)"
          # the dashboard stays unreachable (./front.nix); never the default
          printf 'ADMIN_DASHBOARD_PASSWORD=%s\n' "$(openssl rand -hex 24)"
        } > "$out"/env
      '';
    };

    systemd.tmpfiles.rules = [ "d ${cfg.home}/data 0700 ${user} ${user} -" ];

    virtualisation.podman.enable = true;
    virtualisation.oci-containers.containers.comet = {
      inherit (cfg) image;
      pull = "missing";
      podman.user = user;
      ports = [ "${backend}:8000" ];
      volumes = [ "${cfg.home}/data:/app/data" ];
      environmentFiles = [ vars.comet-addon.files.env.path ];
      environment = import ./env.nix {
        bitmagnetUrl = "http://127.0.0.1:${toString cfg.bitmagnetPort}";
      };
      extraOptions = [
        "--cgroups=disabled"
        # DNS through pasta to the tunnel's resolver; bitmagnet's listener
        # forwarded to the container's own 127.0.0.1; no gateway mapping
        # to this host's loopback.
        "--network=pasta:--dns-forward,169.254.1.1,--dns-host,127.0.0.153,--no-map-gw,-T,${toString cfg.bitmagnetPort}"
        "--dns=169.254.1.1"
      ];
    };

    systemd.services.${unit} = {
      after = [ "bitmagnet.service" ];
      serviceConfig = {
        # The container's processes share this cgroup (--cgroups=disabled):
        # their DNS goes to pasta's address 169.254.1.1, which tunnelOnly's
        # IPAddressDeny (link-local) would drop.
        IPAddressAllow = [ "169.254.1.1" ];
        RestartSec = 15;
        MemoryHigh = "1500M";
        MemoryMax = "2G";
        CPUQuota = "200%";
        CPUWeight = 20;
        IOWeight = 20;
        Nice = 10;
        OOMScoreAdjust = 500;
      };
    };

    # Metadata lookups (Cinemeta, IMDb) through the default tunnel only;
    # off it, its own listener, bitmagnet's and the tunnel's DNS.
    hyper.mullvadEgress = {
      users = [ user ];
      dns.services = [ unit ];
      tunnelOnly.${unit} = [
        backend
        "127.0.0.1:${toString cfg.bitmagnetPort}"
      ];
    };

    # LAN-only (no publicHost): the add-on routes under the token.
    # Off the tunnel, uid comet (every socket of it, in the unit's cgroup
    # or not: pasta, the pause process) gets nothing but loopback (which
    # tunnelOnly narrows to its listeners and the tunnel's DNS) and
    # replies: no LAN, no mesh. Like ../webtor's webtor-egress.
    networking.nftables.tables.comet-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} jump comet
        }
        chain comet {
          oifname "${config.hyper.mullvadEgress.tunnels.default.interface}" accept
          oifname "lo" accept
          ct state established,related accept
          meta l4proto tcp reject with tcp reset
          reject with icmpx admin-prohibited
        }
      '';
    };

    services.nginx.appendHttpConfig = front.appendHttpConfig;
    hyper.lanFront.sites.comet = {
      inherit (cfg) port;
      inherit (front) locations;
    };
  };
}
