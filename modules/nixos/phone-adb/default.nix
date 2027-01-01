# adb to people's phones that opens itself again after a restart of the phone
# and needs no address: our Android app logs in to the phone's own adbd and
# keeps one outgoing connection to this host. One instance per person:
# `hyper.phoneAdb.instances.<person>`. ./README.md: design, setup, tests.
#
# Instances share the code and nothing else: each has its own host name, server
# key (the app of one refuses the server of another), user, state, approved
# phones and sockets. Who may use which phone is decided by where the two
# sockets go (`space`); `phoneadb` is the same everywhere and knows one phone.
#
# Who can do what, per instance:
#   - the phone's way in, https://<host>/ on 443: nginx only talks to clients
#     that prove a TLS key (./proxy.conf), ./server/phone_adbd.py only to
#     approved ones; everybody else gets a 403 and nothing more. No pocket-id
#     there: an app in the background cannot log in, its key (Android Keystore,
#     not exportable) is stronger.
#   - the server's certificate is self-signed from clan vars and pinned in the
#     app, so no CA can stand in for this host. It is not in ACME for that
#     reason.
#   - control socket (status, approve and revoke a phone) and adb socket (the
#     bytes to port 5555 of the phone, where adbd still wants a key it knows):
#     0700 directories of the service's user. They go to one agent: the infra
#     agent (hyper.infraSpace.agentTools.sockets) or, with `space`, one account
#     of that space (hyper.spaces.<name>.hostSockets), and to root here. Its adb
#     server is that account's alone, too, and its agents get ./skill.
#   - the daemon has no network and can ask the app for one thing only: a
#     connection to 127.0.0.1:5555 on the phone.
#
# A mechanism of its own beside ../pebble-link, which it resembles: another app
# with other rights, and that daemon's protocol is about a watch.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  instances = config.hyper.phoneAdb.instances;
  exposure = config.services.hyperhermes.exposure;
  unstamped = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.phone-adb-apk;

  # adb last: an agent that has one already must not run two versions, which
  # would end each other's server.
  phoneadb = pkgs.writeShellScriptBin "phoneadb" ''
    export PATH="$PATH:${pkgs.android-tools}/bin"
    exec ${pkgs.python3}/bin/python3 -P ${./server/phoneadb.py} "$@"
  '';

  # For an adb server that serves the tunnel only. Otherwise it takes every USB device with adb on this machine, and
  # emulators on local ports, away from who works with them. adb starts its server by itself, which inherits this.
  tunnelOnly = "export ADB_USB=0 ADB_EMU=0 ADB_MDNS=0";

  # In a space: the usual adb server listens on a port there and would serve the phone to every account. In the home,
  # the one place where an Agave's sandbox may write and no other account looks.
  phoneadbInSpace = pkgs.writeShellScriptBin "phoneadb" ''
    dir=$HOME/.android/phoneadb
    ${pkgs.coreutils}/bin/mkdir -p "$dir" && ${pkgs.coreutils}/bin/chmod 0700 "$dir" || exit 1
    export ADB_SERVER_SOCKET=localfilesystem:$dir/server.sock
    ${tunnelOnly}
    exec ${lib.getExe phoneadb} "$@"
  '';

  instance =
    name: cfg:
    let
      user = cfg.id;
      run = "/run/${cfg.id}";
      rootServer = "localfilesystem:${run}/root/adb-server.sock";
      zone = lib.replaceStrings [ "-" ] [ "_" ] cfg.id;
      tls = config.clan.core.vars.generators."${cfg.id}-tls".files;
      proxyConf = pkgs.writeText "${cfg.id}-proxy.conf" (
        lib.replaceStrings [ "http://phone-adb;" ] [ "http://${cfg.id};" ] (builtins.readFile ./proxy.conf)
      );
      # Root's here, with an adb server that only root reaches: the usual one
      # listens on a port of this host and would serve this phone to every
      # account, once root's key is allowed on it.
      onHost = pkgs.writeShellScriptBin "phoneadb-${name}" ''
        export ADB_SERVER_SOCKET=${rootServer}
        ${tunnelOnly}
        export PHONE_ADB_CONTROL=${run}/control/control.sock PHONE_ADB_SOCKET=${run}/adb/adb.sock
        exec ${lib.getExe phoneadb} "$@"
      '';
      # /apps/ serves every app in one directory: the file carries the id.
      apkName = cfg.id + lib.removePrefix "phone-adb" unstamped.apk;
      apk =
        pkgs.runCommand "phone-adb-stamped"
          {
            nativeBuildInputs = [ pkgs.zip ];
            inherit (unstamped) version;
            pname = cfg.id;
            config = builtins.toJSON {
              inherit (cfg) host;
              port = 443;
              certificates = [ tls."cert.pem".value ];
            };
            passthru = {
              inherit (unstamped) versionCode;
              apk = apkName;
            };
          }
          ''
            mkdir $out
            export PATH=$PATH:${unstamped.buildTools}
            printf %s "$config" | bash ${./stamp-apk.sh} ${unstamped}/${unstamped.apk} $out/${apkName}
          '';
      sockets = {
        control = "${run}/control/control.sock";
        adb = "${run}/adb/adb.sock";
      };
    in
    {
      users.users.${user} = {
        isSystemUser = true;
        inherit (cfg) uid;
        group = user;
      };
      users.groups.${user}.gid = cfg.uid;

      clan.core.vars.generators."${cfg.id}-tls" = {
        files."key.pem" = {
          owner = config.services.nginx.user;
          restartUnits = [ "nginx.service" ];
        };
        files."cert.pem".secret = false;
        runtimeInputs = [ pkgs.openssl ];
        script = ''
          openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
            -subj /CN=phone-adb -keyout "$out/key.pem" -out "$out/cert.pem"
        '';
      };

      systemd.tmpfiles.rules = [
        "d ${run} 0755 root root -"
        "d ${run}/phone 0750 ${user} ${config.services.nginx.group} -"
        "d ${run}/control 0700 ${user} ${user} -"
        "d ${run}/adb 0700 ${user} ${user} -"
        "d ${run}/root 0700 root root -"
      ];

      systemd.services.${cfg.id} = {
        description = "adb tunnel of a phone";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-tmpfiles-setup.service" ];
        startLimitIntervalSec = 1800;
        startLimitBurst = 10;
        # A deploy restarts it at its end, a second or two. The default would
        # keep it down for the whole activation (minutes).
        stopIfChanged = false;
        serviceConfig = {
          # started = all sockets listen
          Type = "notify";
          # Root's adb server (`onHost`) goes with its connections, which end here anyway: one that an earlier version
          # started would keep that version's settings for as long as it runs. Starts none.
          ExecStartPre = "-+${pkgs.coreutils}/bin/timeout 10 ${pkgs.android-tools}/bin/adb -L ${rootServer} kill-server";
          ExecStart = "${pkgs.python3}/bin/python3 -P ${./server/phone_adbd.py} --state /var/lib/${cfg.id} --phone ${run}/phone/phone.sock --control ${sockets.control} --adb ${sockets.adb}";
          User = user;
          Group = user;
          StateDirectory = cfg.id;
          StateDirectoryMode = "0700";
          Restart = "always";
          RestartSec = 2;
          RestartSteps = 5;
          RestartMaxDelaySec = 45;
          UMask = "0077";
          MemoryMax = "256M";
          MemorySwapMax = "64M";
          # Strangers can cause lines at will: they must not push out what others logged.
          LogRateLimitIntervalSec = "30s";
          LogRateLimitBurst = 100;
          ProtectSystem = "strict";
          ReadWritePaths = [
            "${run}/phone"
            "${run}/control"
            "${run}/adb"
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

      # Per IPv4 address or IPv6 /64. Another key needs another zone name: a running nginx refuses the reload
      # otherwise, and with it every later change of the host's nginx.
      services.nginx.additionalModules = [ pkgs.nginxModules.njs ];
      services.nginx.appendHttpConfig = ''
        js_import ${zone}_ratelimit from ${../../../hyperhermes/modules/dashboards/ratelimit.js};
        js_set ''$${zone}_client ${zone}_ratelimit.clientNet;
        limit_req_zone ''$${zone}_client zone=${zone}_net:1m rate=5r/s;
      '';
      services.nginx.upstreams.${cfg.id}.servers."unix:${run}/phone/phone.sock" = { };
      services.nginx.virtualHosts.${cfg.id} = {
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
            limit_req zone=${zone}_net burst=20 nodelay;
            include ${proxyConf};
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
      services.hyperhermes.androidApps.apps.${cfg.id} = apk;
      environment.systemPackages = [ onHost ];

      hyper.infraSpace = lib.mkIf (cfg.space == null) {
        agentTools.sockets = {
          phone-adb-control = {
            port = 9147;
            inherit user;
            hostSocket = sockets.control;
            guestSocket = "/run/phone-adb/control/control.sock";
            packages = [ phoneadb ];
          };
          phone-adb = {
            port = 9148;
            inherit user;
            hostSocket = sockets.adb;
            guestSocket = "/run/phone-adb/adb/adb.sock";
          };
        };
      };
      hyper.spaces = lib.mkIf (cfg.space != null) {
        ${cfg.space.name} = {
          hostSockets = {
            phone-adb-control = {
              inherit user;
              socket = sockets.control;
              guestSocket = "/run/phone-adb/control/control.sock";
              guestUser = cfg.space.user;
            };
            phone-adb = {
              inherit user;
              socket = sockets.adb;
              guestSocket = "/run/phone-adb/adb/adb.sock";
              guestUser = cfg.space.user;
            };
          };
          guestModules = [
            { environment.systemPackages = [ phoneadbInSpace ]; }
            (import ../spaces/linked-skill.nix {
              unit = "phone-adb";
              name = "phone-adb";
              source = ./skill;
            })
          ];
        };
      };
    };

  parts = lib.mapAttrsToList instance instances;
  # Option by option: what this module defines may not depend on the instances
  # themselves, so the names stand here and not only in `instance`.
  merged = names: path: lib.genAttrs names (n: lib.mkMerge (map (p: (path p).${n} or { }) parts));
in
{
  options.hyper.phoneAdb.instances = lib.mkOption {
    default = { };
    description = "adb to a phone through the phone's own connection to this host, one per person.";
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }: {
          options = {
            id = lib.mkOption {
              type = lib.types.strMatching "phone-adb-[a-z]+";
              default = "phone-adb-${name}";
              defaultText = lib.literalExpression ''"phone-adb-<name>"'';
              readOnly = true;
              description = "Name of its unit, user, state directory, clan vars and app file.";
            };
            uid = lib.mkOption {
              type = lib.types.int;
              description = "uid and gid of its user (ladder: ../vault-ids.nix).";
            };
            space = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.submodule {
                  options = {
                    name = lib.mkOption {
                      type = lib.types.str;
                      description = "The space (../spaces/registry.nix) that gets `phoneadb` and the two sockets.";
                    };
                    user = lib.mkOption {
                      type = lib.types.str;
                      description = "Account in the space that may use them.";
                    };
                  };
                }
              );
              default = null;
              description = "Whose agent uses this phone. null: the infra agent, which has one phone.";
            };
            host = lib.mkOption {
              type = lib.types.str;
              example = "phone.example.com";
              description = "Public name the phone connects to; built into the app.";
            };
          };
        }
      )
    );
  };

  config = lib.mkMerge [
    (merged [
      "clan"
      "environment"
      "services"
      "systemd"
      "users"
    ] (p: p))
    {
      hyper = merged [
        "infraSpace"
        "porkbunRecords"
        "spaces"
      ] (p: p.hyper);
    }
    {
      assertions = [
        {
          assertion = lib.count (i: i.space == null) (lib.attrValues instances) <= 1;
          message = "hyper.phoneAdb: the infra agent's phoneadb means one phone; the others need `space`";
        }
        {
          assertion = lib.allUnique (
            map (i: i.space.name) (lib.filter (i: i.space != null) (lib.attrValues instances))
          );
          message = "hyper.phoneAdb: a space's phoneadb means one phone";
        }
        {
          assertion = lib.allUnique (
            lib.concatMap (i: [
              i.host
              (toString i.uid)
            ]) (lib.attrValues instances)
          );
          message = "hyper.phoneAdb: two instances share a host or a uid";
        }
      ];
    }
  ];
}
