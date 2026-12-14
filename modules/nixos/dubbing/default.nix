# AI dubbing on som (docs/ai-dubbing.md): `dubd`, the orchestrator, as a
# native systemd service of the static uid `dubd` (Nix package
# ../../../pkgs/dubbing, no container).
#
#   - Jobs: one per (torrent, file, language), started from Webtor's
#     "Dub (AI)" button (../webtor/web-ui-dub.patch -> /dub/new) or the
#     dashboard. dubd fetches the file through Webtor's local front (the
#     agents' API key, generator webtor-api: export link ->
#     /torrent-http-proxy/), copies the video into fMP4 HLS once (no
#     re-encode), runs the CPU stages (ffmpeg extract, chunk mixing, HLS
#     append) and hands the GPU stages to the worker on vit (./worker.nix).
#   - Front: Webtor's lan-front site (webtor.davhau.com, pocket-id) gets
#     /dub/ (./front.nix): dashboard, JSON API and HLS behind the gate;
#     only /dub/addon/<token>/ (Stremio/Nuvio stream add-on and the HLS it
#     links) is ungated, the token is generator dubbing-addon. nginx
#     reaches dubd on a unix socket only it may open (group nginx).
#   - Worker API: TCP `workerListen` (som's yggdrasil address), opened in
#     the firewall and in the unit's IPAddressAllow for `workerPeers`
#     (vit's yggdrasil address) only; every request carries the bearer
#     token of the shared generator dubbing-worker (also declared by
#     ./worker.nix on vit).
#   - Nuvio link: dubd works out each job's Stremio video id itself
#     (../../../pkgs/dubbing/dubbing/resolve.py): Webtor's IMDb match sent
#     by the button, else bitmagnet's classification of the infohash
#     (`bitmagnetUrl`, its GraphQL on the LAN front), else the file name
#     looked up in Cinemeta (`cinemetaUrl`, Stremio's catalogue). The
#     Cinemeta lookup leaves through the default Mullvad tunnel (`tunnel`,
#     ../mullvad-egress, tunnelOnly: off it only Webtor's and bitmagnet's
#     loopback listeners, the tunnel's DNS and the worker peers).
#   - Storage: `dataset` (nobackup, `quota`) at /var/lib/dubbing: per job
#     the HLS output and, until it finishes, the stems; dubd waits for
#     `minFree` before a download and deletes the stems when a job is
#     done. Finished dubs stay until deleted on the dashboard.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.dubbing;
  vars = config.clan.core.vars.generators;
  user = "dubd";
  # vault-ids.nix ladder
  uid = 1232;
  dataDir = "/var/lib/dubbing";
  uiSocket = "/run/dubd/ui.sock";
  dubbing = pkgs.callPackage ../../../pkgs/dubbing { };
  front = import ./front.nix { inherit lib; } { socket = uiSocket; };
  addr = a: if lib.hasInfix ":" a then "ip6 saddr ${a}" else "ip saddr ${a}";
  port = lib.toInt (lib.last (lib.splitString ":" cfg.workerListen));
  # host:port of a loopback URL (the tunnelOnly listeners)
  hostPort =
    u:
    let
      m = builtins.match "https?://(127\\.[0-9.]+:[0-9]+)(/.*)?" u;
    in
    lib.optional (m != null) (lib.head m);
in
{
  options.hyper.dubbing = {
    enable = lib.mkEnableOption "the AI-dubbing orchestrator (dubd) behind Webtor's site";
    dataset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "zroot/root/nobackup/dubbing";
      description = "ZFS dataset for /var/lib/dubbing (created with `quota`); null: a plain directory (tests).";
    };
    quota = lib.mkOption {
      type = lib.types.str;
      default = "150G";
    };
    minFree = lib.mkOption {
      type = lib.types.str;
      default = "20G";
      description = "Free space a download must leave in the dataset (and half of it an upload from the worker).";
    };
    workerListen = lib.mkOption {
      type = lib.types.str;
      default = "[${vars.yggdrasil.files.address.value}]:3370";
      defaultText = lib.literalExpression ''"[<som's yggdrasil address>]:3370"'';
      description = "Address the GPU worker's API listens on.";
    };
    workerPeers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        (inputs.clan-core.clanLib.getPublicValue {
          flake = config.clan.core.settings.directory;
          machine = "vit";
          generator = "yggdrasil";
          file = "address";
        })
      ];
      defaultText = lib.literalExpression ''[ "<vit's yggdrasil address>" ]'';
      description = "Source addresses allowed to the worker API (firewall and IPAddressAllow).";
    };
    workerInterface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "ygg";
      description = "Interface the worker API's firewall rule is limited to (null: any).";
    };
    webtorUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString config.hyper.webtor.port}";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${hyper.webtor.port}"'';
      description = "Webtor's local front (/api/ with the agents' key, /torrent-http-proxy/).";
    };
    bitmagnetUrl = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "http://127\\.0\\.0\\.1:[0-9]+/graphql");
      default =
        if config.hyper.bitmagnet.enable or false then
          "http://127.0.0.1:${toString config.hyper.bitmagnet.port}/graphql"
        else
          null;
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${hyper.bitmagnet.port}/graphql" when bitmagnet is enabled'';
      description = "bitmagnet's GraphQL on this host's loopback: a torrent's IMDb id and episodes for linking a dub to Nuvio (null: not asked).";
    };
    cinemetaUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "https://v3-cinemeta.strem.io";
      description = "Cinemeta (Stremio's catalogue) for looking up a file name's IMDb id (null: not asked).";
    };
    tunnel = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "dubd's internet egress (the Cinemeta lookup) through ../mullvad-egress' default tunnel; false: loopback and the worker peers only.";
    };
    chunkSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      description = "Target length of a voice-stage chunk (cut at a pause; 2/3 to 2x of it).";
    };
    firstChunkSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Target length of the first chunk, so the first sample comes early.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
      home = dataDir;
    };
    users.groups.${user}.gid = uid;

    # Shared with vit (./worker.nix): the worker's bearer token.
    clan.core.vars.generators.dubbing-worker = {
      share = true;
      files.token.restartUnits = [ "dubd.service" ];
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        openssl rand -hex 32 | tr -d '\n' > "$out"/token
      '';
    };
    # The add-on's path token (Nuvio/Stremio cannot log in).
    # Dave: the dashboard's "copy manifest URL".
    clan.core.vars.generators.dubbing-addon = {
      files.token.restartUnits = [ "dubd.service" ];
      runtimeInputs = [
        pkgs.util-linux
        pkgs.coreutils
      ];
      script = ''
        uuidgen -r | tr -d '\n' > "$out"/token
      '';
    };
    clan.core.vars.generators.webtor-api.files.key.restartUnits = [ "dubd.service" ];

    systemd.services.dubbing-storage = lib.mkIf (cfg.dataset != null) {
      description = "The dubbing dataset";
      after = [ "zfs-mount.service" ];
      before = [ "dubd.service" ];
      requiredBy = [ "dubd.service" ];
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
        dir=${dataDir}
        if ! zfs list -H -o name "$ds" >/dev/null 2>&1; then
          zfs create -o mountpoint="$dir" -o setuid=off -o devices=off -o exec=off -o quota=${lib.escapeShellArg cfg.quota} "$ds"
        fi
        if [ "$(zfs get -H -o value mountpoint "$ds")" != "$dir" ]; then
          echo "dubbing-storage: $ds is not mounted at $dir" >&2
          exit 1
        fi
        if [ "$(zfs get -H -p -o value quota "$ds")" != "$(numfmt --from=iec ${lib.escapeShellArg cfg.quota})" ]; then
          zfs set quota=${lib.escapeShellArg cfg.quota} "$ds"
        fi
        [ "$(zfs get -H -o value mounted "$ds")" = yes ] || zfs mount "$ds"
        mountpoint -q "$dir"
        chown ${user}:${user} "$dir"
        chmod 0700 "$dir"
      '';
    };
    systemd.tmpfiles.rules = lib.optional (cfg.dataset == null) "d ${dataDir} 0700 ${user} ${user} -";

    systemd.sockets.dubd = {
      description = "dubd: dashboard and add-on (nginx only)";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = uiSocket;
        SocketUser = "root";
        SocketGroup = config.services.nginx.group;
        SocketMode = "0660";
        DirectoryMode = "0755";
        FileDescriptorName = "ui";
        Service = "dubd.service";
      };
    };
    systemd.sockets.dubd-worker = {
      description = "dubd: the GPU worker's API";
      wantedBy = [ "sockets.target" ];
      socketConfig = {
        ListenStream = cfg.workerListen;
        # the yggdrasil address appears only once yggdrasil is up
        FreeBind = true;
        FileDescriptorName = "worker";
        Service = "dubd.service";
        # the listening socket is PID 1's: the service's IPAddressAllow
        # does not cover it, the socket unit's does
        IPAddressDeny = "any";
        IPAddressAllow = cfg.workerPeers;
      };
    };

    systemd.services.dubd = {
      description = "AI-dubbing orchestrator";
      wantedBy = [ "multi-user.target" ];
      requires = [
        "dubd.socket"
        "dubd-worker.socket"
      ];
      after = [
        "dubd.socket"
        "dubd-worker.socket"
      ];
      environment = {
        DUB_STATE_DIR = dataDir;
        DUB_WEBTOR_URL = cfg.webtorUrl;
        DUB_PUBLIC_URL = "https://${config.hyper.webtor.publicHost}/dub";
        DUB_MIN_FREE = cfg.minFree;
        DUB_CHUNK_SECONDS = toString cfg.chunkSeconds;
        DUB_FIRST_CHUNK_SECONDS = toString cfg.firstChunkSeconds;
      }
      // lib.optionalAttrs (cfg.bitmagnetUrl != null) { DUB_BITMAGNET_URL = cfg.bitmagnetUrl; }
      // lib.optionalAttrs (cfg.cinemetaUrl != null) { DUB_CINEMETA_URL = cfg.cinemetaUrl; };
      serviceConfig = {
        ExecStart = lib.getExe dubbing;
        Sockets = [
          "dubd.socket"
          "dubd-worker.socket"
        ];
        User = user;
        Group = user;
        LoadCredential = [
          "worker-token:${vars.dubbing-worker.files.token.path}"
          "addon-token:${vars.dubbing-addon.files.token.path}"
          "webtor-key:${vars.webtor-api.files.key.path}"
        ];
        Restart = "on-failure";
        RestartSec = 10;
        ReadWritePaths = [ dataDir ];
        UMask = "0077";
        Nice = 10;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 7;
        CPUWeight = 20;
        MemoryMax = "4G";
        # the peers: the worker's connections (the listening socket's own
        # allowlist is on dubd-worker.socket); loopback: Webtor's front and
        # bitmagnet. With `tunnel` the rest of the internet is the tunnel's
        # (tunnelOnly below narrows loopback to those two listeners).
        IPAddressDeny = lib.mkIf (!cfg.tunnel) "any";
        IPAddressAllow = lib.optional (!cfg.tunnel) "localhost" ++ cfg.workerPeers;
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateMounts = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        CapabilityBoundingSet = [ "" ];
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RemoveIPC = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
        ];
      };
    };

    assertions = [
      {
        assertion = !cfg.tunnel || (hostPort cfg.webtorUrl != [ ] && (cfg.bitmagnetUrl == null || hostPort cfg.bitmagnetUrl != [ ]));
        message = "hyper.dubbing: with `tunnel`, webtorUrl and bitmagnetUrl must be http://127.x.y.z:<port> (tunnelOnly's loopback allowlist).";
      }
    ];
    # The tunnelOnly cgroup filter covers every process dubd starts
    # (ffmpeg included); uid dubd runs nothing outside the unit, so no
    # per-uid egress table like comet's (whose pasta runs outside it).
    hyper.mullvadEgress = lib.mkIf cfg.tunnel {
      users = [ user ];
      dns.services = [ "dubd" ];
      tunnelOnly.dubd = hostPort cfg.webtorUrl ++ lib.optionals (cfg.bitmagnetUrl != null) (hostPort cfg.bitmagnetUrl);
    };

    networking.firewall.extraInputRules = lib.concatMapStrings (a: ''
      ${lib.optionalString (cfg.workerInterface != null) ''iifname "${cfg.workerInterface}" ''}${addr a} tcp dport ${toString port} accept
    '') cfg.workerPeers;

    hyper.lanFront.sites.webtor = {
      inherit (front) locations publicLocations;
    };
    services.nginx.appendHttpConfig = front.appendHttpConfig;
  };
}
