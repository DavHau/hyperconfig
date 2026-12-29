/*
  A read-only page with the system prompts and tool definitions the infra
  agent sends to its model (./prompt_page.py), to show people how such a
  prompt works. At <dashboard>/prompts, behind the dashboard's login
  (../dashboard.nix).

  Made from hermes' state database when it is opened, so no prompt text is
  in this repo and the page is always current; a finished page is reused for
  a minute. It shows no messages, tasks or tool results, and masks what looks
  like a credential.

  One short-lived process per request (socket activation). It runs as infra,
  the only user who may read the database, but in a root directory of its own
  (`confinement`) that holds nothing but its program and the database's three
  files, read-only, and without a network: the request arrives on the socket
  it is handed. (`TemporaryFileSystem=/` is no substitute: systemd leaves the
  real root in place.) A
  process per request also binds the -wal and -shm files that exist now;
  hermes may delete and recreate them, which a long-running service's mounts
  would miss. SQLite reads a WAL database through a read-only -shm as long as
  the writer's files are there.

  Inside the guest only root may dial the port (../root-only-ports.nix), and
  the page answers the host's veth address only.
*/
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.infraSpace.promptPage;
  db = "${inputs.hyperhermes.lib.lockedHermesHome "infra"}/state.db";
  cacheDir = "/run/prompt-page";
in
{
  options.infraSpace.promptPage = {
    enable = lib.mkEnableOption "the page showing the agent's system prompts, behind the dashboard's login";
    listenAddress = lib.mkOption {
      type = lib.types.str;
      description = "The guest's veth address the host's nginx dials.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 9125;
      description = "Port on listenAddress.";
    };
  };

  config = lib.mkIf cfg.enable {
    infraSpace.rootOnlyPorts = [ cfg.port ];

    systemd.tmpfiles.settings.prompt-page.${cacheDir}.d = {
      user = "infra";
      group = "infra";
      mode = "0700";
    };

    systemd.sockets.prompt-page = {
      description = "The agent's prompts as a page, for the host's nginx";
      wantedBy = [ "multi-user.target" ];
      # not among the early sockets: the gate comes first, after the firewall
      after = [ "root-only-ports.service" ];
      before = [ "shutdown.target" ];
      conflicts = [ "shutdown.target" ];
      unitConfig.DefaultDependencies = false;
      listenStreams = [ "${cfg.listenAddress}:${toString cfg.port}" ];
      socketConfig = {
        Accept = true;
        FreeBind = true;
        MaxConnections = 8;
        # a burst of requests must not take the socket down for good
        TriggerLimitIntervalSec = 0;
      };
    };

    systemd.services."prompt-page@" = {
      description = "Show the agent's prompts";
      # one instance per connection: a failed one must not stay listed
      unitConfig.CollectMode = "inactive-or-failed";
      environment = {
        HOME = "/nonexistent";
        PYTHONDONTWRITEBYTECODE = "1";
        TZDIR = "${pkgs.tzdata}/share/zoneinfo";
      }
      // lib.optionalAttrs (config.time.timeZone != null) { TZ = config.time.timeZone; };
      confinement = {
        enable = true;
        binSh = null;
        packages = [ pkgs.tzdata ];
      };
      serviceConfig = {
        User = "infra";
        Group = "infra";
        # hermes' own python: the page uses its code for the request's form
        ExecStart = lib.concatStringsSep " " [
          "${config.services.hyperhermes.package.hermesVenv}/bin/python3 -P ${./prompt_page.py}"
          "--serve-stdin --db ${db} --peer ${config.space.hostAddress} --cache ${cacheDir}/page.html"
        ];
        StandardInput = "socket";
        StandardOutput = "journal";
        StandardError = "journal";
        RuntimeMaxSec = 60;
        MemoryMax = "1G";
        UMask = "0077";
        LimitCORE = 0;

        BindReadOnlyPaths = [
          "-${db}"
          "-${db}-wal"
          "-${db}-shm"
          # the local time where the guest sets no zone of its own
          "-/etc/localtime"
        ];
        # the finished page
        BindPaths = [ cacheDir ];
        ReadWritePaths = [ "+${cacheDir}" ];
        PrivateNetwork = true;
        PrivateIPC = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectProc = "invisible";
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        LockPersonality = true;
        RestrictAddressFamilies = "none";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        # it runs as infra: no signals to infra's processes, no look into them
        SystemCallFilter = [
          "@system-service"
          "~@privileged @resources"
          "~kill tkill pidfd_open pidfd_getfd pidfd_send_signal process_vm_readv process_vm_writev ptrace"
        ];
        SystemCallErrorNumber = "EPERM";
      };
    };
  };
}
