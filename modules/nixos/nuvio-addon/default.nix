# One Nuvio/Stremio add-on per person (docs/nuvio-tv.md): instead of
# three add-ons with one shared token each, every pocket-id account gets
# its own short address, https://<host>/<code> (tv.davhau.com), the only
# thing a person types into Nuvio. It serves Webtor's streams and vault
# rows, the Thai AI subtitles, the AI dubs, OpenSubtitles and Cinemeta's
# catalogue in one manifest.
#
#   - Service: `nuvio-addon` (./app, ./package.nix), a native unit of the
#     static uid nuvio-addon (../vault-ids.nix), on two unix sockets only
#     nginx may open: the add-on (./front.nix `virtualHost`) and the setup
#     page. It asks the three add-ons with their shared tokens (systemd
#     credentials; no person ever sees them) through an nginx gateway on
#     127.0.0.1:`gatewayPort` (only root and nuvio-addon may dial it, only
#     nginx answers: the backends' own loopback gates admit nginx), and
#     Cinemeta and OpenSubtitles v3 through the default Mullvad tunnel
#     (tunnelOnly: off it only the gateway and the tunnel's DNS). All at
#     once, each with its own timeout; one that fails is left out. Only
#     the internet two follow redirects (Cinemeta's catalogs 307 to
#     cinemeta-catalogs.strem.io): https, `redirectDomains`, public
#     addresses only, at most 3; the loopback backends never.
#   - Per person: every URL the app receives is under the person's code:
#     /<code>/play/<id> (Webtor's file, sealed with AES-GCM into
#     /<code>/f/<blob>/<name>, streamed by nginx with Range after asking
#     the service), /<code>/d/<job>/... (dub playlists rewritten, segments
#     after asking), /<code>/sub/... (subtitle files). A revoked or reset
#     code stops all of them at the next request; others are untouched (a
#     file already streaming plays on until that connection ends; dubs
#     are shared: any active code reaches any dub by its job number).
#   - Codes: 12 characters of a-z and 2-9 without i, l, o (31 letters,
#     59.4 bits), HMAC(key, account, nonce); state.json in the state
#     directory (0600) holds the nonces, times and revocations, never a
#     code. The key is clan var nuvio-addon-key (prompt-free).
#   - Setup page: https://<webtor's host>/setup/, behind pocket-id
#     (../lan-front, which passes the account); admins (`admins`) see all
#     accounts with their last use and revoke or restore them; each person
#     can reset their own address.
#   - WebDAV (TV players without Nuvio: Kodi, VLC, Nova): the films in the
#     vault, read-only, at https://<host>/webdav/ with HTTP Basic auth: the
#     user name is the pocket-id account, the password one the person
#     makes on the setup page (20 characters, ~99 bits, shown once; the
#     state keeps only its keyed hash). Off until made; the person can
#     make a new one or switch it off; an admin's revoke drops it. Behind
#     it Webtor's read-only vault tree (../webtor/web-ui-webdav-vault.patch)
#     with the shared token of clan var webtor-webdav (scope webdav:read),
#     which only this service holds.
#   - Logs: the short host logs no request (codes are in every path), and
#     nginx answers plain HTTP itself (no separate redirect server).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.nuvioAddon;
  vars = config.clan.core.vars.generators;
  user = "nuvio-addon";
  uid = 1234; # ../vault-ids.nix ladder
  exposure = config.services.hyperhermes.exposure;
  public = exposure.mode == "public";
  publicHosts = import ../lan-front/public-hosts.nix;
  package = pkgs.callPackage ./package.nix { };
  runDir = "/run/nuvio-addon";
  addonSocket = "${runDir}/addon.sock";
  pageSocket = "${runDir}/page.sock";
  gateway = "127.0.0.1:${toString cfg.gatewayPort}";
  front = import ./front.nix { inherit lib; } {
    inherit addonSocket pageSocket;
    inherit (cfg) dubSocket;
    webtorBackend = "127.0.0.1:${toString config.hyper.webtor.backendPort}";
    subsBackend = "127.0.0.1:${toString config.hyper.subtitleAi.backendPort}";
    webtorHost = config.hyper.webtor.publicHost;
    subsBase = "https://${config.hyper.subtitleAi.publicHost}";
  };
  appConfig = pkgs.writeText "nuvio-addon.json" (
    builtins.toJSON {
      stateDir = "/var/lib/nuvio-addon";
      gateway = "http://${gateway}";
      shortBase = "https://${cfg.host}";
      webtorHost = config.hyper.webtor.publicHost;
      ownHosts = [ config.hyper.subtitleAi.publicHost ];
      inherit (cfg)
        admins
        cinemetaUrl
        opensubtitlesUrl
        redirectDomains
        addonName
        ;
      fileTtl = 43200;
      timeouts = {
        webtor = 15;
        resolve = 30;
        dub = 4;
        subs = 6;
        subfile = 25;
        internet = 8;
      };
      page = {
        webtorUrl = "https://${config.hyper.webtor.publicHost}";
        releases = {
          tv = "https://github.com/NuvioMedia/NuvioTV/releases";
          mobile = "https://github.com/NuvioMedia/NuvioMobile/releases";
          tvShort = "${cfg.host}/apk";
        };
        links = [
          {
            name = "Webtor";
            url = "https://${publicHosts.webtor}/";
            text = "watch in the browser, keep films in the vault, start an AI dub.";
          }
          {
            name = "bitmagnet";
            url = "https://${publicHosts.bitmagnet}/";
            text = "search the torrent index Dave's server builds itself.";
          }
          {
            name = "Jackett";
            url = "https://${publicHosts.jackett}/";
            text = "search the public torrent sites at once.";
          }
          {
            name = "Tribler";
            url = "https://${publicHosts.tribler}/";
            text = "download torrents anonymously.";
          }
        ];
      };
    }
  );
  socketConfig = name: {
    ListenStream = "${runDir}/${name}.sock";
    SocketUser = "root";
    SocketGroup = config.services.nginx.group;
    SocketMode = "0660";
    DirectoryMode = "0755";
    FileDescriptorName = name;
    Service = "nuvio-addon.service";
  };
in
{
  options.hyper.nuvioAddon = {
    enable = lib.mkEnableOption "one Nuvio add-on per person behind a short link";
    host = lib.mkOption {
      type = lib.types.str;
      default = "tv.davhau.com";
      description = "Short public name of the add-on (no pocket-id: players cannot log in; the codes are the secret).";
    };
    localPort = lib.mkOption {
      type = lib.types.port;
      default = 3332;
      description = "Plain-HTTP port of the short host when hyperhermes exposure is in local mode (tests); public mode serves 80/443.";
    };
    gatewayPort = lib.mkOption {
      type = lib.types.port;
      default = 3349;
      description = "Loopback port of nginx's gateway to the three backends (only root and the service's uid may dial it).";
    };
    dubSocket = lib.mkOption {
      type = lib.types.str;
      default = "/run/dubd/ui.sock";
      description = "dubd's unix socket (../dubbing).";
    };
    admins = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "dave" ];
      description = "pocket-id accounts that see every address on the setup page and may revoke them.";
    };
    addonName = lib.mkOption {
      type = lib.types.str;
      default = "Dave's films";
      description = "The add-on's name in Nuvio.";
    };
    cinemetaUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://v3-cinemeta.strem.io";
      description = "Cinemeta, Stremio's catalogue (Home rows, search, details of IMDb titles).";
    };
    opensubtitlesUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://opensubtitles-v3.strem.io";
      description = "The public OpenSubtitles v3 add-on.";
    };
    redirectDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "strem.io" ];
      description = ''
        Domains (and their subdomains) a redirect of Cinemeta or OpenSubtitles
        may lead to (Cinemeta's catalogs answer 307 to cinemeta-catalogs.strem.io):
        https only, at most 3, names resolving to public addresses only; a
        redirect on the configured base's own origin is followed too. The
        loopback backends never follow one.
      '';
    };
    tvApkUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/NuvioMedia/NuvioTV/releases/download/1.2.0-beta.6/app-full-universal-release.apk";
      description = "Where https://<host>/apk sends a TV's Downloader app (NuvioTV's universal APK, the version Dave runs).";
    };
    tunnel = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Internet (Cinemeta, OpenSubtitles) through ../mullvad-egress' default tunnel; false: loopback only (tests).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.hyper.webtor.enable && config.hyper.subtitleAi.enable && config.hyper.dubbing.enable;
        message = "hyper.nuvioAddon needs hyper.webtor, hyper.subtitleAi and hyper.dubbing.";
      }
    ];

    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
    };
    users.groups.${user}.gid = uid;

    # Derives the codes, seals the file links and signs the page's forms.
    # A new key changes every person's address: never rotate it casually.
    clan.core.vars.generators.nuvio-addon-key = {
      files.key.restartUnits = [ "nuvio-addon.service" ];
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/key
      '';
    };
    clan.core.vars.generators.webtor-stremio.files.token.restartUnits = [ "nuvio-addon.service" ];
    clan.core.vars.generators.subtitle-ai-addon.files.token.restartUnits = [ "nuvio-addon.service" ];
    clan.core.vars.generators.dubbing-addon.files.token.restartUnits = [ "nuvio-addon.service" ];
    clan.core.vars.generators.webtor-webdav.files.token.restartUnits = [ "nuvio-addon.service" ];

    systemd.sockets.nuvio-addon = {
      description = "Nuvio add-on: the short host (nginx only)";
      wantedBy = [ "sockets.target" ];
      socketConfig = socketConfig "addon";
    };
    systemd.sockets.nuvio-addon-page = {
      description = "Nuvio add-on: the setup page (nginx only)";
      wantedBy = [ "sockets.target" ];
      socketConfig = socketConfig "page";
    };

    systemd.services.nuvio-addon = {
      description = "One Nuvio add-on per person";
      wantedBy = [ "multi-user.target" ];
      requires = [
        "nuvio-addon.socket"
        "nuvio-addon-page.socket"
      ];
      after = [
        "nuvio-addon.socket"
        "nuvio-addon-page.socket"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      environment.PYTHONUNBUFFERED = "1";
      serviceConfig = {
        ExecStart = "${lib.getExe package} --config ${appConfig}";
        Sockets = [
          "nuvio-addon.socket"
          "nuvio-addon-page.socket"
        ];
        User = user;
        Group = user;
        LoadCredential = [
          "key:${vars.nuvio-addon-key.files.key.path}"
          "webtor-token:${vars.webtor-stremio.files.token.path}"
          "subs-token:${vars.subtitle-ai-addon.files.token.path}"
          "dub-token:${vars.dubbing-addon.files.token.path}"
          "webdav-token:${vars.webtor-webdav.files.token.path}"
        ];
        StateDirectory = "nuvio-addon";
        StateDirectoryMode = "0700";
        UMask = "0077";
        Restart = "on-failure";
        RestartSec = 5;
        MemoryMax = "512M";
        CPUWeight = 50;
        IPAddressDeny = lib.mkIf (!cfg.tunnel) "any";
        IPAddressAllow = lib.mkIf (!cfg.tunnel) "localhost";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateIPC = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RemoveIPC = true;
        CapabilityBoundingSet = [ "" ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
          "~@resources"
        ];
      };
    };

    hyper.mullvadEgress = lib.mkIf cfg.tunnel {
      users = [ user ];
      dns.services = [ "nuvio-addon" ];
      tunnelOnly.nuvio-addon = [ gateway ];
    };

    # The gateway holds the backends' tokens' routes: only root and the
    # service dial it, only nginx answers (accept-then-drop on the
    # SYN-ACK, as ../subtitle-ai's).
    networking.nftables.enable = true;
    networking.nftables.tables.nuvio-addon-gateway = {
      family = "inet";
      content =
        let
          nginxUid = toString config.users.users.${config.services.nginx.user}.uid;
          port = toString cfg.gatewayPort;
        in
        ''
          chain output {
            type filter hook output priority filter - 1; policy accept;
            oifname "lo" tcp dport ${port} tcp flags syn / syn,ack meta skuid != { 0, ${toString uid} } reject with tcp reset
            oifname "lo" tcp sport ${port} tcp flags syn,ack / syn,ack meta skuid ${nginxUid} accept
            oifname "lo" tcp sport ${port} tcp flags syn,ack / syn,ack drop
          }
        '';
    };

    services.nginx.appendHttpConfig = front.appendHttpConfig;
    services.nginx.virtualHosts.nuvio-addon =
      {
        serverName = cfg.host;
        locations = front.virtualHost.locations // {
          "= /apk".return = "302 ${cfg.tvApkUrl}";
        };
      }
      // (
        if public then
          {
            # one server for :80 and :443 (not forceSSL's separate
            # redirect server), so plain HTTP is not logged either
            addSSL = true;
            useACMEHost = cfg.host;
            extraConfig = front.virtualHost.extraConfig + front.cleartext;
          }
        else
          {
            listen = map (addr: {
              inherit addr;
              port = cfg.localPort;
            }) exposure.listenAddresses;
            inherit (front.virtualHost) extraConfig;
          }
      );
    services.nginx.virtualHosts.nuvio-addon-gateway = {
      serverName = "nuvio-addon-gateway";
      listen = [
        {
          addr = "127.0.0.1";
          port = cfg.gatewayPort;
        }
      ];
      extraConfig = ''
        access_log off;
        error_log stderr crit;
      '';
      locations = front.gatewayLocations;
    };
    # No Fetch Metadata gate on the short host: it has no cookie and no
    # state-changing route (the code is the only secret), and the gate
    # would refuse web-based Stremio clients' cross-site fetches.
    security.acme.certs = lib.mkIf public { ${cfg.host} = exposure.acmeCert cfg.host; };
    # *.davhau.com points at edi; this name comes here (as lan-front's)
    hyper.porkbunRecords.records = lib.mkIf public {
      ${cfg.host} = {
        A = exposure.publicIPv4;
        AAAA.ipv6OnLink = {
          inherit (config.networking.publicIPv6) interface;
          suffix = config.networking.publicIPv6.token;
        };
      };
    };

    hyper.lanFront.sites.webtor.locations = front.pageLocations;
  };
}
