# `hyper.headwindMdm.ownServers.<number>`: a phone's owner gets a Headwind server of their own, inside their space
# (../spaces), instead of access to this host's. This host keeps the TLS front and the signing of the agent.
#
#   phone -> https://<host> (nginx here, ./web.nix's rules, no admin UI) -> Tomcat in the space (./server.nix there)
#   the agent's own APK -> this host's server, where it is signed (./agent-sign.nix)
#   mdmctl in the space -> ./phone-service.nix in the space, no socket of this host
#
# The new server must share the hash secret (it is built into the installed agent); every other secret is its own.
# So who has the space's root can sign requests for every phone with this agent: enroll no second person's phone here
# without an agent build of its own secret. Nobody knows the admin password there, and the front serves no admin UI.
#
# The move, one deploy each (docs/headwind-mdm.md):
#   1. ownServers.<number>: the server runs and knows the phone
#   2. devices.<number>.moveTo = "https://<host>"; then the phone restarts, or it still asks this server for messages
#   3. active = true, devices.<number>: space = null, ownConfiguration = true: the space's mdmctl uses its own server
#   4. devices.<number> goes from this host, its number into `removedDevices`
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  servers = cfg.ownServers;
  exposure = config.services.hyperhermes.exposure;
  each = f: lib.mkMerge (lib.mapAttrsToList f servers);
  generator = s: "space-${s.space}-headwind-mdm";
  guestAddress = s: config.containers.${s.space}.localAddress;
  hostAddress = s: config.containers.${s.space}.hostAddress;
  secrets = [
    "admin-password-hash"
    "db-password"
    "device-password"
    "hash-secret"
    "jwt-secret"
  ];
  credential = n: "headwind-mdm-${n}";
  # run in the space, whose /nix/store is this host's
  export = pkgs.writeShellScript "headwind-mdm-export" ''
    set -eu
    /run/current-system/sw/bin/systemctl start headwind-mdm-pgdump.service
    exec ${pkgs.gnutar}/bin/tar -c --numeric-owner -C ${cfg.stateDir} dump work/files
  '';
  web =
    backend:
    import ./web.nix { inherit lib; } {
      inherit backend;
      apkGateInclude = "/run/headwind-mdm-nginx/apk-gate*.conf";
      apkFile = cfg.agent.file;
      agentJson = "${cfg.stateDir}/agent/agent.json";
      enrollDir = "/var/empty";
    };
in
{
  options.hyper.headwindMdm.ownServers = lib.mkOption {
    default = { };
    description = "Device number -> the server its owner has in a space.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          space = lib.mkOption {
            type = lib.types.str;
            example = "agave-roman";
            description = "The space (../spaces/registry.nix) the server runs in.";
          };
          user = lib.mkOption {
            type = lib.types.str;
            description = "Account in the space that may use `mdmctl`.";
          };
          host = lib.mkOption {
            type = lib.types.str;
            example = "mdm.example.org";
            description = "Public name of the server; its record and certificate are made here.";
          };
          moveTo = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "The way back: this server sends the phone to that address (`devices.<number>.moveTo` there).";
          };
          active = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "The space's `mdmctl` uses this server. Only once the phone reports there.";
          };
        };
      }
    );
  };

  config = lib.mkIf (cfg.enable && servers != { }) {
    assertions = lib.mapAttrsToList (number: s: {
      assertion = !s.active || (cfg.devices.${number}.space or null) == null;
      message = "hyper.headwindMdm.ownServers.${number}.active: devices.${number}.space must be null, the space has one `mdmctl`.";
    }) servers;

    clan.core.vars.generators = each (
      _: s: {
        ${generator s} = {
          dependencies = [ "headwind-mdm" ];
          files = lib.genAttrs secrets (_: {
            restartUnits = [ "container@${s.space}.service" ];
          });
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          script = ''
            set -eu
            rand() { openssl rand -hex "$1" | tr -d '\n'; }
            cat "$in/headwind-mdm/hash-secret" > "$out/hash-secret"
            # of no password: nobody logs in
            rand 20 | tr a-f A-F > "$out/admin-password-hash"
            rand 24 > "$out/db-password"
            rand 32 > "$out/jwt-secret"
            rand 6 > "$out/device-password"
          '';
        };
      }
    );

    hyper.spaces = each (
      number: s: {
        ${s.space} = {
          # nginx, and no other account here but root (../spaces/host.nix)
          frontPorts = [ cfg.port ];
          systemCredentials = lib.listToAttrs (
            map (n: {
              name = credential n;
              value = config.clan.core.vars.generators.${generator s}.files.${n}.path;
            }) secrets
          );
          guestModules = [
            {
              imports = [
                ./server.nix
                ./phone-service.nix
              ];
              hyper.headwindMdm = {
                enable = true;
                publicHost = s.host;
                inherit (cfg) port dbPort;
                listenAddress = guestAddress s;
                frontAddress = hostAddress s;
                loopbackGate = false;
                rootCommand = false; # one `mdmctl` there, its owner's
                phoneSocketUser = s.user;
                secrets = lib.genAttrs secrets (n: "/run/credentials/@system/${credential n}");
                agent = { inherit (cfg.agent) version versionCode file; };
                apps = import ./apps.nix;
                configurations.agent-mode.apps = [
                  "org.fdroid.fdroid"
                  "com.aurora.store"
                ];
                devices.${number} = {
                  configuration = "agent-mode";
                  inherit (s) moveTo;
                  space = {
                    name = s.space;
                    inherit (s) user;
                  };
                };
              };
              # The host waits for every start job of the space, 5 min at most, then kills it, his Agave too. A first
              # start of the server can take longer: it begins once the space is up.
              systemd.services.headwind-mdm.wantedBy = lib.mkForce [ ];
              # Again and again: a start that PostgreSQL's failure cancelled is not repeated by systemd and leaves no
              # failed unit, and this is the phone's only server.
              systemd.services.headwind-mdm-start = {
                description = "Start the MDM server once the space is up, and when it is down";
                serviceConfig.Type = "exec"; # its own start job must end, or the wait below never does
                script = ''
                  systemctl is-system-running --wait >/dev/null || true
                  exec systemctl start --no-block headwind-mdm.service
                '';
              };
              systemd.timers.headwind-mdm-start = {
                wantedBy = [ "timers.target" ];
                timerConfig = {
                  OnActiveSec = "1s";
                  OnUnitInactiveSec = "1min";
                  AccuracySec = "5s";
                };
              };
            }
          ]
          ++ lib.optionals s.active [
            {
              environment.systemPackages = [
                (pkgs.writeShellScriptBin "mdmctl" ''
                  export MDMCTL_SOCKET=/run/headwind-mdm-phone/${number}.sock
                  exec ${pkgs.python3}/bin/python3 -P ${./phone_client.py} "$@"
                '')
              ];
            }
            (import ../spaces/linked-skill.nix {
              unit = "phone-management";
              name = "phone-management";
              source = ./phone-skill;
            })
          ];
        };
      }
    );

    services.nginx.virtualHosts = each (
      number: s: {
        "headwind-mdm-${number}" = exposure.virtualHost s.host // {
          serverName = s.host;
          locations =
            removeAttrs (web "${guestAddress s}:${toString cfg.port}").publicLocations [ "^~ /enroll/" ]
            // {
              # signed here, so served from here
              "= /files/${cfg.agent.file}" =
                (web "127.0.0.1:${toString cfg.port}").publicLocations."= /files/${cfg.agent.file}";
              "/".return = "404";
            };
        };
      }
    );
    security.acme.certs = each (_: s: { ${s.host} = exposure.acmeCert s.host; });
    hyper.porkbunRecords.records = each (
      _: s: {
        ${s.host} = {
          A = exposure.publicIPv4;
          AAAA.ipv6OnLink = {
            inherit (config.networking.publicIPv6) interface;
            suffix = config.networking.publicIPv6.token;
          };
        };
      }
    );

    # Its state lives in the space; the nightly copy is made here, as ../spaces/agave does it for Agave's.
    systemd.services = each (
      number: s: {
        "headwind-mdm-backup-${number}" = {
          description = "Export of the MDM server in ${s.space} for the backup";
          path = [
            config.systemd.package
            pkgs.coreutils
          ];
          serviceConfig = {
            Type = "oneshot";
            UMask = "0077";
            Nice = 19;
            IOSchedulingClass = "idle";
            TimeoutStartSec = "15min";
          };
          script = ''
            set -euo pipefail
            d=/var/backup/headwind-mdm/${number}
            install -d -m 0700 /var/backup/headwind-mdm "$d"
            trap 'rm -f "$d/state.tar.new"' EXIT
            max=$((10 * 1024 * 1024 * 1024))
            timeout 800 systemd-run -M ${s.space} --wait --pipe --quiet --collect -p RuntimeMaxSec=780 \
              ${export} </dev/null |
              timeout 810 head -c "$max" > "$d/state.tar.new"
            [ -s "$d/state.tar.new" ] || { echo "empty export: not kept" >&2; exit 1; }
            [ "$(stat -c %s "$d/state.tar.new")" -lt "$max" ] || { echo "the export reached $max bytes: not kept" >&2; exit 1; }
            mv "$d/state.tar.new" "$d/state.tar"
          '';
        };
      }
    );
    clan.core.state = each (
      number: _: {
        "headwind-mdm-${number}" = {
          folders = [ "/var/backup/headwind-mdm/${number}" ];
          preBackupScript = "${config.systemd.package}/bin/systemctl start headwind-mdm-backup-${number}.service || true";
        };
      }
    );
  };
}
