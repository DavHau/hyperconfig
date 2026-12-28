# Remote control of a Pebble watch through the phone that holds its Bluetooth
# connection: our Android app keeps one outgoing WebSocket to this host, and
# `pebblectl` (the infra agent's, root's here) sends commands down it. Set
# `hyper.pebbleLink.enable` and `host`. ./README.md: design, enrolment, tests.
#
# Who can do what:
#   - the phone's way in, https://<host>/ on 443: nginx only talks to clients
#     that prove a TLS key (./proxy.conf), ./server/pebble_linkd.py only to
#     approved ones; everybody else gets a 403 and nothing more. No pocket-id
#     there: a phone app in the background cannot log in, its key (Android
#     Keystore, not exportable) is stronger.
#   - the server's certificate is self-signed from clan vars and pinned in the
#     app, so no CA can stand in for this host. It is not in ACME for that
#     reason.
#   - adb (`adb.key`, off by default): a process of its own per report of the
#     phone, with the key and those networks only; the daemon has neither.
#   - the control socket is full control of the watch (firmware, health data,
#     notifications): 0700 directory of the service's user. The infra-space
#     agent gets it through hyper.infraSpace.agentTools.sockets, root here
#     with `pebblectl`. No other agent does: health data and firmware.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.hyper.pebbleLink;
  exposure = config.services.hyperhermes.exposure;
  user = "pebble-link";
  uid = 1239; # ../vault-ids.nix ladder
  run = "/run/pebble-link";
  tls = config.clan.core.vars.generators.pebble-link-tls.files;

  adb = cfg.adb.key != null;
  presets = pkgs.writeText "pebble-presets.json" (
    builtins.toJSON (lib.mapAttrs (_: p: { inherit (p) url pbw; }) cfg.presets)
  );

  python = pkgs.python3.withPackages (p: [
    p.aiohttp
    p.cryptography
  ]);
  server = pkgs.runCommand "pebble-link-server" { nativeBuildInputs = [ python ]; } ''
    cp ${./server}/*.py .
    python3 -W ignore test_linkd.py
    python3 test_declared.py
    python3 test_release_app.py
    install -Dt $out/lib pebble_linkd.py pebblectl.py declared.py preset.py adb_recover.py
  '';
  adbRecover =
    key:
    lib.escapeShellArgs (
      [
        "${pkgs.python3}/bin/python3"
        "${server}/lib/adb_recover.py"
        "--adb"
        "${pkgs.android-tools}/bin/adb"
        "--key"
        key
      ]
      ++ lib.concatMap (n: [
        "--network"
        n
      ]) cfg.adb.networks
    );
  # For root, who may read the key: `adb pair` itself would pair the key of whoever runs the adb server on this host.
  adbPair = pkgs.writeShellScriptBin "pebble-link-adb-pair" ''
    exec ${adbRecover cfg.adb.key} --pair "$@"
  '';
  pebblectl = pkgs.writeShellScriptBin "pebblectl" ''
    ${lib.optionalString (cfg.watch != null) "export PEBBLE_WATCH=\"\${PEBBLE_WATCH-${cfg.watch}}\""}
    exec ${pkgs.python3}/bin/python3 ${server}/lib/pebblectl.py "$@"
  '';

  unstamped = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-link-apk;
  stamp = {
    inherit (cfg) host;
    port = 443;
    certificates = [ tls."cert.pem".value ];
  };
  apk =
    pkgs.runCommand "pebble-link-stamped"
      {
        nativeBuildInputs = [ pkgs.zip ];
        inherit (unstamped) pname version;
        config = builtins.toJSON stamp;
        passthru = {
          inherit (unstamped) apk versionCode;
          inherit stamp;
        };
      }
      ''
        mkdir $out
        export PATH=$PATH:${unstamped.buildTools}
        printf %s "$config" | bash ${./stamp-apk.sh} ${unstamped}/${unstamped.apk} $out/${unstamped.apk}
      '';
in
{
  imports = [ ./release.nix ];

  options.hyper.pebbleLink = {
    enable = lib.mkEnableOption "the server end of the Pebble watch link";
    host = lib.mkOption {
      type = lib.types.str;
      example = "watch.example.com";
      description = "Public name the phone connects to; built into the app.";
    };
    watch = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        The declared watch (JSON, format in ./README.md): what `pebblectl
        plan` and `apply` take without a file name. A deploy does not apply
        it. It also keeps the .pbw files from garbage collection.
      '';
    };
    presets = lib.mkOption {
      default = { };
      description = ''
        Address and token that a declared app with `preset = "<name>"` gets
        when it is installed (./server/preset.py). The token reaches the
        daemon as a systemd credential and the phone inside the app;
        pebblectl does not see it. Without the token's file only this app
        fails, not the daemon.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            url = lib.mkOption {
              type = lib.types.str;
              example = "https://home.example.com";
            };
            tokenFile = lib.mkOption { type = lib.types.str; };
            pbw = lib.mkOption {
              type = lib.types.str;
              description = "The app. No other one gets the token, so a new build needs a deploy before `pebblectl apply`.";
            };
          };
        }
      );
    };
    voiceSocket = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = lib.literalExpression "config.hyper.voiceSophon.watch.socket";
      description = "The voice assistant's socket for conversations from the watch (../voice-sophon). null: none.";
    };
    pointer = {
      socket = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "The TV pointer's socket (../tv-remote/pointer/front.nix). null: none.";
      };
      token = lib.mkOption {
        type = lib.types.str;
        description = "File on this host with the token the TV pointer asks for. Read by systemd.";
      };
    };
    adb = {
      key = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/root/.android/adbkey";
        description = ''
          Private adb key of this host that the phone has been paired with. Set: after a restart of the
          phone, adb on its port 5555 is opened again (./README.md, "adb after a restart").
        '';
      };
      networks = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "10.0.0.0/24" ];
        description = "Networks the phone may be dialled in; every other address it reports is ignored.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${user} = {
      isSystemUser = true;
      inherit uid;
      group = user;
    };
    users.groups.${user}.gid = uid;

    clan.core.vars.generators.pebble-link-tls = {
      files."key.pem" = {
        owner = config.services.nginx.user;
        restartUnits = [ "nginx.service" ];
      };
      files."cert.pem".secret = false;
      runtimeInputs = [ pkgs.openssl ];
      script = ''
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
          -subj /CN=pebble-link -keyout "$out/key.pem" -out "$out/cert.pem"
      '';
    };

    systemd.tmpfiles.rules = [
      "d ${run} 0755 root root -"
      "d ${run}/phone 0750 ${user} ${config.services.nginx.group} -"
      "d ${run}/control 0700 ${user} ${user} -"
    ];

    systemd.services.pebble-link = {
      description = "Pebble watch link: phone connection and control socket";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      # A daemon that no longer starts ends as `failed`, after 5 (it exits) to
      # 25 minutes (it hangs), which alerts: pebble-link-reapply only waits for
      # this unit and would not say so. The price: once failed it stays down
      # until a deploy or a start by hand, and later restarts take up to 45 s.
      startLimitIntervalSec = 1800;
      startLimitBurst = 10;
      # A deploy restarts it at its end, a second or two. The default would
      # keep it down for the whole activation (minutes).
      stopIfChanged = false;
      serviceConfig = {
        # started = both sockets listen
        Type = "notify";
        TimeoutStartSec = 120;
        RestartSteps = 5;
        RestartMaxDelaySec = 45;
        ExecStart = "${python}/bin/python3 ${server}/lib/pebble_linkd.py --state /var/lib/pebble-link --phone-socket ${run}/phone/phone.sock --control-socket ${run}/control/control.sock${lib.optionalString adb " --adb-socket ${run}/adb/adb.sock"}${lib.optionalString (cfg.voiceSocket != null) " --voice-socket ${cfg.voiceSocket}"}${lib.optionalString (cfg.pointer.socket != null) " --pointer-socket ${cfg.pointer.socket} --pointer-token %d/pointer-token"}${lib.optionalString (cfg.presets != { }) " --presets ${presets}"}";
        LoadCredential =
          lib.mapAttrsToList (n: p: "preset-${n}:${p.tokenFile}") cfg.presets
          ++ lib.optional (cfg.pointer.socket != null) "pointer-token:${cfg.pointer.token}";
        SetCredential = map (n: "preset-${n}:none") (lib.attrNames cfg.presets); # when the file is missing
        User = user;
        Group = user;
        StateDirectory = "pebble-link";
        StateDirectoryMode = "0700";
        Restart = "always";
        RestartSec = 2;
        UMask = "0077";
        MemoryMax = "512M";
        ProtectSystem = "strict";
        ReadWritePaths = [
          "${run}/phone"
          "${run}/control"
        ];
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = "AF_UNIX";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictNamespaces = true;
        SystemCallFilter = [ "@system-service" ];
      };
    };

    # libpebble3 gives a wiped watch its apps and settings back, but not the
    # face and not the apps' own settings. This does, once per reset
    # (reapply in ./server/declared.py); at any other time it changes nothing.
    systemd.services.pebble-link-reapply = {
      description = "Put the last applied state back after a reset of the watch";
      # The timer also fires while pebble-link is down or restarts.
      # Stopped: this run is skipped, no failed unit. Starting: it waits.
      # Not `requires`, which would start a daemon that someone stopped.
      requisite = [ "pebble-link.service" ];
      after = [ "pebble-link.service" ];
      # The timer starts it. A deploy that did could be ahead of pebble-link.
      restartIfChanged = false;
      environment.PEBBLE_LINK_SOCKET = "${run}/control/control.sock";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe pebblectl} reapply";
        TimeoutStartSec = "30min";
        # Stopped along with pebble-link; the next run finishes the work.
        SuccessExitStatus = "SIGTERM";
        User = user;
        Group = user;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = "AF_UNIX";
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
      };
    };
    systemd.timers.pebble-link-reapply = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnActiveSec = "5min";
        OnUnitInactiveSec = "10min";
      };
    };

    # The daemon has no network: its reports about the phone's adb port go to a process of their own, one
    # per report, which holds the adb key and reaches nothing but cfg.adb.networks (./server/adb_recover.py).
    systemd.sockets.pebble-link-adb = lib.mkIf adb {
      description = "Reports of the phone's adb port";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${run}/adb/adb.sock" ];
      socketConfig = {
        Accept = true;
        MaxConnections = 1;
        SocketUser = user;
        SocketMode = "0600";
        DirectoryMode = "0755";
      };
    };
    systemd.services."pebble-link-adb@" = lib.mkIf adb {
      description = "Open adb on the phone's port 5555 again";
      serviceConfig = {
        ExecStart = adbRecover "%d/adbkey";
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        DynamicUser = true;
        LoadCredential = "adbkey:${cfg.adb.key}";
        RuntimeMaxSec = 100;
        MemoryMax = "256M";
        IPAddressDeny = "any";
        # loopback: between adb and the TLS check in front of it
        IPAddressAllow = [ "127.0.0.1" ] ++ cfg.adb.networks;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        UMask = "0077";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";
        LockPersonality = true;
        RestrictNamespaces = true;
        SystemCallFilter = [ "@system-service" ];
      };
    };

    services.nginx.appendHttpConfig = ''
      map $http_upgrade $pebble_link_connection { default upgrade; "" close; }
      limit_req_zone $binary_remote_addr zone=pebble_link:1m rate=5r/s;
    '';
    services.nginx.upstreams.pebble-link.servers."unix:${run}/phone/phone.sock" = { };
    services.nginx.virtualHosts.pebble-link = {
      serverName = cfg.host;
      onlySSL = true;
      sslCertificate = tls."cert.pem".path;
      sslCertificateKey = tls."key.pem".path;
      extraConfig = ''
        ssl_verify_client optional_no_ca;
        access_log off;
      '';
      locations."/" = {
        recommendedProxySettings = false;
        extraConfig = ''
          limit_req zone=pebble_link burst=20 nodelay;
          include ${./proxy.conf};
        '';
      };
    };
    # *.davhau.com points at edi; this name comes here (as lan-front's).
    hyper.porkbunRecords.records.${cfg.host} = {
      A = exposure.publicIPv4;
      AAAA.ipv6OnLink = {
        inherit (config.networking.publicIPv6) interface;
        suffix = config.networking.publicIPv6.token;
      };
    };

    # Signed with the clan key and listed at https://hermes.davhau.com/apps/;
    # the certificate and host name it carries are no secrets.
    services.hyperhermes.androidApps.apps.pebble-link = apk;
    # The app's build continues from this tree (./android/package.nix). Nothing
    # refers to it at runtime, so the store GC would drop it within hours and the
    # next app change would build all of upstream again. 1.2 GiB.
    system.extraDependencies = [ unstamped.base ];

    environment.systemPackages = [ pebblectl ] ++ lib.optional adb adbPair;
    hyper.infraSpace.agentTools.sockets.pebble-link = {
      port = 9145;
      inherit user;
      hostSocket = "${run}/control/control.sock";
      guestSocket = "${run}/control/control.sock";
      packages = [ pebblectl ];
    };
    # `pebblectl release-app` (./release.nix)
    hyper.infraSpace.agentTools.sockets.pebble-release = {
      port = 9146;
      user = "infra";
      hostSocket = "/run/pebble-release/release.sock";
      guestSocket = "/run/pebble-release/release.sock";
    };
  };
}
