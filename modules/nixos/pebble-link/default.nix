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

  python = pkgs.python3.withPackages (p: [
    p.aiohttp
    p.cryptography
  ]);
  server = pkgs.runCommand "pebble-link-server" { nativeBuildInputs = [ python ]; } ''
    cp ${./server}/*.py .
    python3 -W ignore test_linkd.py
    python3 test_declared.py
    install -Dt $out/lib pebble_linkd.py pebblectl.py declared.py
  '';
  pebblectl = pkgs.writeShellScriptBin "pebblectl" ''
    ${lib.optionalString (cfg.watch != null) "export PEBBLE_WATCH=\"\${PEBBLE_WATCH-${cfg.watch}}\""}
    exec ${pkgs.python3}/bin/python3 ${server}/lib/pebblectl.py "$@"
  '';

  unstamped = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-link-apk;
  apk =
    pkgs.runCommand "pebble-link-stamped"
      {
        nativeBuildInputs = [ pkgs.zip ];
        inherit (unstamped) pname version;
        config = builtins.toJSON {
          inherit (cfg) host;
          port = 443;
          certificates = [ tls."cert.pem".value ];
        };
        passthru.apk = unstamped.apk;
      }
      ''
        mkdir $out
        export PATH=$PATH:${unstamped.buildTools}
        printf %s "$config" | bash ${./stamp-apk.sh} ${unstamped}/${unstamped.apk} $out/${unstamped.apk}
      '';
in
{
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
      serviceConfig = {
        ExecStart = "${python}/bin/python3 ${server}/lib/pebble_linkd.py --state /var/lib/pebble-link --phone-socket ${run}/phone/phone.sock --control-socket ${run}/control/control.sock";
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
      after = [ "pebble-link.service" ];
      environment.PEBBLE_LINK_SOCKET = "${run}/control/control.sock";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe pebblectl} reapply";
        TimeoutStartSec = "30min";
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

    environment.systemPackages = [ pebblectl ];
    hyper.infraSpace.agentTools.sockets.pebble-link = {
      port = 9145;
      inherit user;
      hostSocket = "${run}/control/control.sock";
      guestSocket = "${run}/control/control.sock";
      packages = [ pebblectl ];
    };
  };
}
