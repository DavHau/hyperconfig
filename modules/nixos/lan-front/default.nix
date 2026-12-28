# LAN fronts for som's self-hosted web services (bitmagnet, tribler, ...):
# one place for how such a service is exposed, so each service module only
# says which locations it serves.
#
# Per site (`hyper.lanFront.sites.<name>`), nginx (./vhosts.nix):
#   - LAN/agents: plain HTTP on `port`, all addresses, opened in the
#     firewall only on `lanInterface` from the home LAN's IPv4
#     (../../../home-networks/sites.nix), on ve-infra-space for the infra
#     agent and, through zt-eu-lan-guard's `noLan.localPorts` (answered by
#     nginx's uid only), for every noLan hermes agent. No authentication
#     there (agents cannot do OIDC): only a Host allowlist (`hostNames`,
#     against DNS rebinding); anything else is closed with 444.
#   - Public (`publicHost`, e.g. bitmagnet.davhau.com): the same locations
#     over TLS behind pocket-id. One oauth2-proxy for all sites (client
#     `lan-front`, ../../clan/oidc; callbacks from ./public-hosts.nix, which
#     the clan inventory reads too), on a unix socket systemd (root) holds,
#     root:nginx 0660, as hyperhermes' front door. Its cookie is host-only
#     (`__Host-lan-front`), so a login is per site. Any pocket-id account
#     gets in: the client's group `lan-front` is given to every declared
#     user (modules/flake-parts/nixosConfigurations.nix); pocket-id needs a
#     group, or a client admits everyone, the unenrolled included; the
#     proxy checks that group in the ID token's `groups` claim too
#     (allowed-group), so losing it on the issuer side fails closed.
#   - Both: hyperhermes exposure's Fetch Metadata gate on every vhost
#     (LAN port and public): a browser request from another site is 403
#     unless it is a top-level GET navigation, so a web page a LAN visitor
#     opens cannot drive the unauthenticated LAN port (CSRF). Clients that
#     send no Sec-Fetch-* headers (agents' curl, Torznab clients) and the
#     services' own same-origin web UIs pass. Refusals (gate, per-site
#     allowlists) answer in nginx's rewrite phase, before the public
#     login: an anonymous visitor can tell refused paths (403/404/415)
#     from gated ones (307); accepted, the allowlists are public code.
#     A/AAAA records like pds.davhau.com's (sgp's forwarded IPv4, som's
#     own IPv6) and a DNS-01 certificate (hyperhermes exposure's helpers).
#   - A site with `port = null` is public only (no LAN/agent front), and
#     `publicLocations` are served on its public vhost without the
#     pocket-id gate (clients that cannot log in: Headwind MDM's phone
#     agent, ../headwind-mdm; Webtor's Stremio add-on and signed file
#     links, ../webtor/front.nix); their own rules must limit them. A
#     site's `lanLocations` replace `locations` on the LAN port (an app
#     whose UI only the gated public vhost may serve).
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.lanFront;
  inherit (inputs.hyperhermes.lib.sso) retryIssuerUnit;
  exposure = config.services.hyperhermes.exposure;
  homeLan = (import ../../../home-networks/sites.nix).sites.home.lan.ipv4;
  publicHosts = import ./public-hosts.nix;
  render = import ./vhosts.nix { inherit lib; };
  clientId = "lan-front";
  # The client's allowedGroups in modules/flake-parts/nixosConfigurations.nix.
  group = "lan-front";
  socket = "/run/oauth2-proxy-lan-front.sock";
  publicSites = lib.filterAttrs (_: s: s.publicHost != null) cfg.sites;
  anyPublic = publicSites != { };
  rendered = lib.mapAttrs (
    name: s:
    render {
      inherit name;
      inherit (s)
        port
        locations
        publicLocations
        lanLocations
        passCookies
        quietLogs
        ;
      inherit (cfg) hostNames;
      public =
        if s.publicHost == null then
          null
        else
          {
            host = s.publicHost;
            virtualHost = exposure.virtualHost s.publicHost;
            authAddress = "unix:${socket}:";
          };
    }
  ) cfg.sites;
  ports = lib.filter (p: p != null) (lib.mapAttrsToList (_: s: s.port) cfg.sites);
  args = lib.cli.toCommandLineShellGNU { } {
    provider = "oidc";
    oidc-issuer-url = config.hyper.oidc.issuer;
    client-id = clientId;
    client-secret-file = "%d/client-secret";
    cookie-secret-file = "%d/cookie-secret";
    cookie-name = "__Host-lan-front";
    cookie-secure = "true";
    cookie-httponly = "true";
    cookie-samesite = "lax";
    cookie-expire = "168h";
    http-address = "fd:3";
    # its request log has the full address, the sign-in's code included;
    # nginx logs the same requests without their query (jackett's not at all)
    request-logging = "false";
    # Relative: built from the request's host, one of whitelist-domain.
    redirect-url = "/oauth2/callback";
    whitelist-domain = lib.mapAttrsToList (_: s: s.publicHost) publicSites;
    upstream = "static://202";
    email-domain = "*";
    reverse-proxy = "true";
    trusted-proxy-ip = "127.0.0.1";
    oidc-email-claim = "preferred_username";
    scope = "openid email profile groups";
    oidc-groups-claim = "groups";
    allowed-group = group;
    insecure-oidc-allow-unverified-email = "true";
    code-challenge-method = "S256";
    skip-provider-button = "true";
    # X-Auth-Request-Preferred-Username on the auth answer: a location
    # that needs the account takes it with auth_request_set
    # (../nuvio-addon/front.nix); nothing passes it otherwise
    set-xauthrequest = "true";
  };
  site =
    { name, ... }:
    {
      options = {
        port = lib.mkOption {
          type = lib.types.nullOr lib.types.port;
          description = "LAN/agent port nginx serves the site on; null: public only (publicHost).";
        };
        locations = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          description = "nginx locations (services.nginx.virtualHosts.<n>.locations shape), served on the LAN port and, gated, at publicHost.";
        };
        lanLocations = lib.mkOption {
          type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
          default = null;
          description = "The LAN port's locations instead of `locations` (null: the same); for an app whose UI only the public, gated vhost may serve.";
        };
        publicHost = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "${name}.davhau.com";
          description = "Public name behind pocket-id; must be listed in ./public-hosts.nix (the inventory's callbacks).";
        };
        publicLocations = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
          description = "nginx locations on the public vhost only, WITHOUT the pocket-id gate (for clients that cannot log in); they must carry their own limits.";
        };
        quietLogs = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "The site's requests carry a secret in the query string: its virtual hosts log no request and only critical errors (server level), and the login's return address drops the query (./vhosts.nix). Not covered: nginx's own plain-HTTP redirect server of the public name (forceSSL), which a client sending the key over cleartext would hit.";
        };
        passCookies = lib.mkOption {
          type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9_]+");
          default = [ ];
          description = "Cookie names passed to the backend on the public vhost (an app with its own login); the gate's cookie never is (./vhosts.nix).";
        };
      };
    };
in
{
  options.hyper.lanFront = {
    hostNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Host header values the LAN ports answer (names and addresses, without port; the first is the server name).";
    };
    lanInterface = lib.mkOption {
      type = lib.types.str;
      example = "br0";
      description = "Interface of the home LAN; the sites' ports open there for its IPv4 only.";
    };
    sites = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule site);
      default = { };
    };
  };

  config = lib.mkIf (cfg.sites != { }) (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = cfg.hostNames != [ ];
            message = "hyper.lanFront.hostNames is empty.";
          }
          {
            assertion = exposure.enable;
            message = "hyper.lanFront needs services.hyperhermes.exposure (its Fetch Metadata gate).";
          }
          {
            assertion = lib.allUnique ports;
            message = "hyper.lanFront.sites: two sites share a port.";
          }
        ]
        ++ lib.mapAttrsToList (n: s: {
          assertion =
            s.publicLocations == { }
            || (
              s.publicHost != null
              &&
                lib.intersectLists (
                  lib.attrNames s.locations
                  ++ [
                    "/oauth2/"
                    "= /.lan-front-auth"
                    "@lan-front-login"
                  ]
                ) (lib.attrNames s.publicLocations) == [ ]
            );
          message = "hyper.lanFront.sites.${n}.publicLocations: needs publicHost and must not reuse a gated or reserved location (it would un-gate it).";
        }) cfg.sites
        ++ lib.mapAttrsToList (n: s: {
          assertion = s.port != null || s.publicHost != null;
          message = "hyper.lanFront.sites.${n}: neither a port nor a publicHost.";
        }) cfg.sites
        ++ lib.mapAttrsToList (n: s: {
          assertion = s.publicHost == null || publicHosts.${n} or null == s.publicHost;
          message = "hyper.lanFront.sites.${n}.publicHost must be publicHosts.${n} in modules/nixos/lan-front/public-hosts.nix (the pocket-id callbacks).";
        }) cfg.sites;

        services.hyperhermes.exposure.fetchMetadataGate.virtualHosts = lib.attrNames (
          lib.filterAttrs (_: s: s.port != null) cfg.sites
        );
        services.nginx = {
          enable = true;
          virtualHosts = lib.mkMerge (lib.mapAttrsToList (_: r: r.virtualHosts) rendered);
          # passCookies' maps (http context)
          appendHttpConfig = lib.concatStrings (lib.mapAttrsToList (_: r: r.httpConfig) rendered);
        };

        networking.firewall.extraInputRules = lib.concatMapStrings (p: ''
          iifname "${cfg.lanInterface}" ip saddr ${homeLan} tcp dport ${toString p} accept
        '') ports;
        networking.firewall.interfaces."ve-infra-space".allowedTCPPorts = ports;
        hyper.ztEuLanGuard.noLan.localPorts = map (port: {
          inherit port;
          owner = config.services.nginx.user;
        }) ports;
      }

      (lib.mkIf anyPublic {
        clan.core.vars.generators.lan-front-oauth2-proxy = {
          files.cookie-secret = { };
          runtimeInputs = [
            pkgs.openssl
            pkgs.coreutils
          ];
          # 32 hex chars = a 32-byte AES key as oauth2-proxy reads it.
          script = ''
            openssl rand -hex 16 | tr -d '\n' > "$out"/cookie-secret
          '';
        };

        systemd.services.oauth2-proxy-lan-front = {
          description = "oauth2-proxy of the public LAN fronts (pocket-id)";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          requires = [ "oauth2-proxy-lan-front.socket" ];
          after = [
            "network-online.target"
            "oauth2-proxy-lan-front.socket"
          ];
          inherit (retryIssuerUnit) unitConfig;
          serviceConfig = retryIssuerUnit.serviceConfig // {
            ExecStart = "${lib.getExe pkgs.oauth2-proxy} ${args}";
            DynamicUser = true;
            LoadCredential = [
              "client-secret:${config.hyper.oidc.clients.${clientId}.secretFile}"
              "cookie-secret:${config.clan.core.vars.generators.lan-front-oauth2-proxy.files.cookie-secret.path}"
            ];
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
            ProcSubset = "pid";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            RestrictNamespaces = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
            CapabilityBoundingSet = "";
            SystemCallArchitectures = "native";
            SystemCallFilter = [
              "@system-service"
              "~@privileged"
              "~@resources"
            ];
          };
        };
        systemd.sockets.oauth2-proxy-lan-front = {
          description = "Socket of the LAN fronts' oauth2-proxy";
          wantedBy = [ "sockets.target" ];
          listenStreams = [ socket ];
          socketConfig = {
            TriggerLimitIntervalSec = 0;
            SocketUser = "root";
            SocketGroup = config.services.nginx.group;
            SocketMode = "0660";
          };
        };

        services.hyperhermes.exposure.fetchMetadataGate.virtualHosts = lib.mapAttrsToList (
          n: _: "${n}-public"
        ) publicSites;
        security.acme.certs = lib.mapAttrs' (
          _: s: lib.nameValuePair s.publicHost (exposure.acmeCert s.publicHost)
        ) publicSites;
        # *.davhau.com points at edi; these names come here (as pds.davhau.com).
        hyper.porkbunRecords.records = lib.mapAttrs' (
          _: s:
          lib.nameValuePair s.publicHost {
            A = exposure.publicIPv4;
            AAAA.ipv6OnLink = {
              inherit (config.networking.publicIPv6) interface;
              suffix = config.networking.publicIPv6.token;
            };
          }
        ) publicSites;
      })
    ]
  );
}
