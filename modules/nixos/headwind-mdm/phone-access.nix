# `hyper.headwindMdm.devices.<number>.space`: one account of a space (a person's own Agave) manages this one phone.
#
#   mdmctl in the space (./phone_client.py) -> ../spaces/host-sockets.nix -> /run/headwind-mdm-phone/<number>.sock
#   -> headwind-mdm-phone-<number>@ here (./phone_access.py), one process per request
#
# Boundary:
#   - The number is in this unit's settings. A request can't name a phone, a configuration, a path or an address; each
#     command has its fixed fields (FIELDS there). No lock, wipe, password or location, and status shows what mdmctl shows.
#   - Who connects: the socket is headwind-mdm's, 0600, and the service checks the peer's uid. The space reaches it only
#     through its own socket file, which belongs to that one account.
#   - Apps are per configuration in Headwind, so the phone gets one of its own (`ownConfiguration`, ./server.nix); a change
#     is refused while another phone is on it. An app gets no permission from the MDM: the phone asks the person.
#   - An APK is parsed by headwind-mdm-apk-check@, with a throwaway user, no network and no database.
#   - Nothing runs as root. The service has the MDM's database, as Tomcat has.
# Every request is one line in the journal: journalctl -t headwind-mdm-phone.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  user = "headwind-mdm";
  run = "/run/headwind-mdm-phone";
  checker = "${run}/apk-check.sock";
  files = "${cfg.stateDir}/work/files";
  phones = lib.filterAttrs (_: d: d.space != null) cfg.devices;
  server = pkgs.runCommand "headwind-mdm-phone-access" { } ''
    install -Dt $out ${./mdmctl.py} ${./phone_access.py} ${./apk_check.py}
    cd $out
    for f in *-mdmctl.py *-phone_access.py *-apk_check.py; do mv "$f" "''${f#*-}"; done
  '';
  client = pkgs.writeShellScriptBin "mdmctl" ''
    exec ${pkgs.python3}/bin/python3 -P ${./phone_client.py} "$@"
  '';
  unit = number: "headwind-mdm-phone-${number}";
  settings =
    number:
    pkgs.writeText "${unit number}.json" (
      builtins.toJSON {
        inherit number files checker;
        configuration = "phone-${number}"; # ./server.nix, `ownConfiguration`
        url = "https://${cfg.publicHost}/files";
        reserveMiB = cfg.apkReserveMiB;
        managed = lib.attrNames (cfg.apps // cfg.signedApps);
        reported = lib.unique (
          lib.concatMap (c: lib.attrNames c.reportApps) (lib.attrValues cfg.configurations)
        );
      }
    );
  socket = path: max: {
    wantedBy = [ "sockets.target" ];
    listenStreams = [ path ];
    socketConfig = {
      Accept = true;
      MaxConnections = max;
      SocketUser = user;
      SocketMode = "0600";
      DirectoryMode = "0755";
    };
  };
  confined = {
    StandardInput = "socket";
    StandardOutput = "null";
    StandardError = "journal";
    RuntimeMaxSec = 300;
    PrivateNetwork = true;
    RestrictAddressFamilies = "AF_UNIX";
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
    ProtectClock = true;
    ProtectHostname = true;
    ProtectProc = "invisible";
    LockPersonality = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
    UMask = "0077";
    TasksMax = 32;
  };
in
{
  options.hyper.headwindMdm.apkReserveMiB = lib.mkOption {
    type = lib.types.ints.positive;
    default = 4096;
    description = "Free space on the state's dataset below which no APK is taken from a phone's agent: the database's.";
  };
  options.hyper.headwindMdm.devices = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          options.space = lib.mkOption {
            default = null;
            description = "Whose agent manages this phone, and no other: gets `mdmctl` and its skill. null: root here only.";
            type = lib.types.nullOr (
              lib.types.submodule {
                options.name = lib.mkOption {
                  type = lib.types.str;
                  example = "agave-roman";
                  description = "The space (../spaces/registry.nix).";
                };
                options.user = lib.mkOption {
                  type = lib.types.str;
                  description = "Account in the space that may use it.";
                };
              }
            );
          };
          config.ownConfiguration = lib.mkIf (config.space != null) true;
        }
      )
    );
  };

  config = lib.mkIf (cfg.enable && phones != { }) {
    assertions = [
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: d: d.space.name) phones);
        message = "hyper.headwindMdm.devices: a space's mdmctl means one phone";
      }
      {
        # in unit names, and before "_" in the names of its files (./phone_access.py)
        assertion = lib.all (n: builtins.match "[a-z0-9-]+" n != null) (lib.attrNames phones);
        message = "hyper.headwindMdm.devices: the number of a phone with `space` is of a-z, 0-9 and -";
      }
    ];

    systemd.sockets =
      lib.mapAttrs' (number: _: lib.nameValuePair (unit number) (socket "${run}/${number}.sock" 4)) phones
      // {
        headwind-mdm-apk-check = socket checker 2;
      };

    systemd.services =
      lib.mapAttrs' (
        number: _:
        lib.nameValuePair "${unit number}@" {
          description = "Request for the phone ${number} from its person's agent";
          # What a client sends must not leave a failed unit, which alerts.
          unitConfig.CollectMode = "inactive-or-failed";
          environment.MDMCTL_PSQL = cfg.psql;
          serviceConfig = confined // {
            ExecStart = "${pkgs.python3}/bin/python3 ${server}/phone_access.py ${settings number}";
            SyslogIdentifier = "headwind-mdm-phone";
            User = user;
            Group = user;
            ReadWritePaths = [ files ];
            # The server's secrets belong to this user, too.
            InaccessiblePaths = [ "-/run/secrets" ];
            MemoryMax = "256M";
          };
        }
      ) phones
      // {
        "headwind-mdm-apk-check@" = {
          description = "Look into an APK that an agent sent";
          unitConfig.CollectMode = "inactive-or-failed";
          path = [
            pkgs.aapt
            pkgs.apksigner
          ];
          serviceConfig = confined // {
            ExecStart = "${pkgs.python3}/bin/python3 ${server}/apk_check.py";
            DynamicUser = true;
            # It inherits its one connection and needs nothing of this host's.
            RestrictAddressFamilies = "none";
            InaccessiblePaths = [
              "-/run/secrets"
              "-/run/dbus"
              "-/nix/var"
              "-/var/lib"
            ];
            MemoryMax = "1536M";
            TasksMax = 512; # Java: some threads per processor
            CPUWeight = 50;
          };
        };
      };

    hyper.spaces = lib.mapAttrs' (
      number: d:
      lib.nameValuePair d.space.name {
        hostSockets.headwind-mdm-phone = {
          inherit user;
          socket = "${run}/${number}.sock";
          guestSocket = "/run/headwind-mdm/phone.sock";
          guestUser = d.space.user;
        };
        guestModules = [
          { environment.systemPackages = [ client ]; }
          (import ../spaces/linked-skill.nix {
            unit = "phone-management";
            name = "phone-management";
            source = ./phone-skill;
          })
        ];
      }
    ) phones;
  };
}
