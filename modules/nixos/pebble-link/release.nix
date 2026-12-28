# Signs an update of the phone app without a deploy of this host: whoever may
# open the socket names a commit (or nothing: main's tip) and gets the signed
# app back; `pebblectl release-app` does that and updates the phone.
#
# The caller chooses the commit and nothing else. ./release/release.py checks
# that it is on main (fleet-deploy-guard's own check), builds the attribute that
# a deploy of this host would sign, looks into the APK (applicationId, server
# address and certificate must be this host's, versionCode must not fall) and
# makes it a release of services.hyperhermes.androidApps, whose
# android-apps-sign.service signs it: the same unit, key and bytes as after a
# deploy, and a deploy of an older commit keeps the newer app.
#
# Who holds what: the key is only in android-apps-sign. Network, evaluation and
# APK parsing are in units with a throwaway user each. The process that decides
# is root (it links the release and starts units) and has neither.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.pebbleLink;
  guard = config.hyper.fleetDeployGuard;
  apps = config.services.hyperhermes.androidApps;
  attribute = "nixosConfigurations.${config.networking.hostName}.config.services.hyperhermes.androidApps.apps.pebble-link";

  # argv that runs a command as a unit of its own.
  step =
    properties: command:
    [
      "${config.systemd.package}/bin/systemd-run"
      "--quiet"
      "--collect"
      "--pipe"
      "--wait"
      "--service-type=exec"
    ]
    ++ lib.mapAttrsToList (n: v: "--property=${n}=${v}") (
      {
        DynamicUser = "yes";
        UMask = "0077";
        ProtectSystem = "strict";
        ProtectHome = "yes";
        PrivateTmp = "yes";
        PrivateDevices = "yes";
        NoNewPrivileges = "yes";
        CapabilityBoundingSet = "";
        ProtectKernelTunables = "yes";
        ProtectKernelModules = "yes";
        ProtectKernelLogs = "yes";
        ProtectControlGroups = "yes";
        ProtectProc = "invisible";
        LockPersonality = "yes";
        RestrictNamespaces = "yes";
        RestrictAddressFamilies = "AF_UNIX AF_INET AF_INET6";
        SystemCallFilter = "@system-service";
      }
      // properties
    )
    ++ [ "${command}" ];

  resolve = pkgs.writeShellScript "pebble-release-resolve" ''
    export HOME=$STATE_DIRECTORY FLEET_DEPLOY_GUARD_STATE=$STATE_DIRECTORY FLEET_DEPLOY_GUARD_RUN=$RUNTIME_DIRECTORY
    exec ${lib.getExe guard.package} on-main "$@"
  '';
  build = pkgs.writeShellScript "pebble-release-build" ''
    # The link keeps the package from the store GC until it is a release.
    export HOME=$CACHE_DIRECTORY XDG_CACHE_HOME=$CACHE_DIRECTORY NIX_REMOTE=daemon
    export PATH=${lib.makeBinPath [ pkgs.git ]}
    exec ${lib.getExe' config.nix.package "nix"} --extra-experimental-features 'nix-command flakes' \
      build --out-link "$CACHE_DIRECTORY/result" --print-out-paths --no-update-lock-file --option accept-flake-config false "$1"
  '';
  inspect = pkgs.writeShellScript "pebble-release-inspect" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.aapt
        pkgs.apksigner
        # for apksigner's wrapper
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnused
      ]
    }
    exec ${pkgs.python3}/bin/python3 -P ${./release/inspect_apk.py} "$@"
  '';

  scheme = lib.optionalString (!lib.hasPrefix "git:" guard.remote) "git+";
  settings = pkgs.writeText "pebble-release.json" (
    builtins.toJSON {
      flake = "${scheme}${guard.remote}?ref=main&rev=@commit@&shallow=1#${attribute}";
      inherit (cfg.release) signer;
      appId = "com.davhau.pebblelink";
      inherit (apps.apps.pebble-link) stamp;
      releases = "${apps.releasesDir}/pebble-link";
      signed = "/var/lib/android-apps";
      lock = "/run/pebble-release/lock";
      steps = {
        resolve = step {
          StateDirectory = "pebble-release-main";
          RuntimeDirectory = "pebble-release-main";
          RuntimeMaxSec = "300";
          MemoryMax = "1G";
        } resolve;
        build = step {
          CacheDirectory = "pebble-release-build";
          RuntimeMaxSec = "5400";
          MemoryMax = "8G";
        } build;
        inspect = step {
          PrivateNetwork = "yes";
          RestrictAddressFamilies = "AF_UNIX";
          RuntimeMaxSec = "120";
          MemoryMax = "1G";
        } inspect;
        sign = [
          "${config.systemd.package}/bin/systemctl"
          "restart"
          "android-apps-sign.service"
        ];
      };
    }
  );
  program = pkgs.runCommand "pebble-release" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    cp ${./release}/*.py .
    python3 -W error test_release.py
    install -D release.py $out/release.py
  '';
in
{
  options.hyper.pebbleLink.release.signer = lib.mkOption {
    type = lib.types.strMatching "[0-9a-f]{64}";
    description = ''
      SHA-256 of the certificate the phone app is signed with (`apksigner verify --print-certs`);
      an app signed with another one is not handed out.
    '';
  };

  config = lib.mkIf cfg.enable {
    systemd.sockets.pebble-release = {
      description = "Requests for a signed build of the Pebble phone app";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/run/pebble-release/release.sock" ];
      socketConfig = {
        Accept = true;
        MaxConnections = 4;
        # The infra agent's identity on this host (../infra-space/agent-tools.nix).
        SocketUser = "infra";
        SocketMode = "0600";
        DirectoryMode = "0755";
      };
    };
    systemd.services."pebble-release@" = {
      description = "Build and sign the Pebble phone app of a commit on main";
      # A deploy meanwhile does not cut it off.
      restartIfChanged = false;
      # A refused request is no failed unit.
      unitConfig.CollectMode = "inactive-or-failed";
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${program}/release.py ${settings}";
        StandardInput = "socket";
        StandardOutput = "journal";
        StandardError = "journal";
        # The lock: flock works on a descriptor that can only read.
        UMask = "0077";
        RuntimeMaxSec = 7200;
        MemoryMax = "1G";
        ProtectSystem = "strict";
        ReadWritePaths = [
          "/run/pebble-release"
          "${apps.releasesDir}/pebble-link"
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
  };
}
