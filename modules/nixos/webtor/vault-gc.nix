# Removes films from Webtor's vault that nobody has played for
# `hyper.webtor.vaultUnwatchedDays` days (Dave, 2026-12-27: "anything that
# hasn't been watched for 30 days should be removed automatically"). The
# program is ./vault-gc/vault_gc.py; the rule, its gaps and how to get a film
# back: docs/webtor-vault-storage.md, "Films nobody watches".
#
#   - What counts as played: torrent-http-proxy's line per finished request
#     (podman-webtor's journal). Every player passes it: a person's Nuvio
#     add-on, the shared add-on, the browser. Webtor's own watch_history
#     only knows the browser. A dub plays from dubd's copy, so dubd logs a
#     line of its own (`played infohash=`), and `needs infohash=` while a
#     job still has to copy the film. A sitting (requests < 30 min apart)
#     counts from 3 min and 20 MB, from 60 MB, or from half of one video
#     file (a small episode is buffered in one go): well above a probe or a
#     subtitle lookup. Requests by this host's services and agents
#     (loopback, infra-space) do not count.
#   - A film the TV or phone streams from elsewhere ("Local torrent", its
#     own torrent engine) never passes Webtor. But Nuvio asks our add-on for
#     subtitles whenever its player opens, so ../nuvio-addon logs
#     `opened infohash=` for the vault's torrents of that title. That counts
#     at once: how long it was watched is not known here.
#   - webtor-vault-gc-track (every 10 min) moves that into
#     /var/lib/webtor-vault-gc/state.json before the journal rotates (~2
#     days on som): a time per film, never who.
#     Webtor may still be starting right after a boot: for 15 min a run that
#     gets no answer ends without a failure and records nothing; later it
#     fails the unit. A restart of Webtor is waited for (2 min).
#   - Between a film's release and its deletion a day later the same unit
#     takes it back when somebody wants it. In the last hour it tests the
#     record once more (last_look); what that reads counts in the same run.
#     In doubt the film stays: a test that fails or comes too late, an
#     outage over an hour. While a released film is at stake a failed or
#     killed run starts again after 5 s, slowing to a minute, also right
#     after a boot.
#   - webtor-vault-gc (daily) gives the pledge back over Webtor's API (the
#     agents' key). Points return at once; the film has no pledge left, so
#     web-ui's hourly `vault reap` deletes it after
#     VAULT_RESOURCE_ABANDONED_EXPIRE_PERIOD (24 h; the 7 days are for films
#     whose pledge lost its funding): rows and files, by the vault service.
#   - The units cannot touch a file of anyone: own uid, loopback only, and
#     of the host's data they see only the store, the journal and their own
#     state (no /vault, no Webtor directory, no database). What goes is
#     deleted by Webtor's vault service, which knows only its own bucket.
#   - A unit without any line is normal (a quiet one, its lines rotated
#     away). For a unit with nothing new the record keeps where the journal
#     ended and which of journald's files must still exist for no later line
#     to be lost (vault_gc.py, marker()). One of them gone: later lines may
#     be gone too, a gap, once; not while journald still has the unit's own
#     file. A gap too is a file that is damaged or not readable, which
#     journalctl leaves out with exit 0.
#   - Before each run webtor-vault-gc-keep (root) hard-links the recorded
#     users' journal files to /var/log/webtor-vault-gc-journal: when journald
#     rotates all files at once it may delete a quiet unit's first, unread
#     lines and all. A link goes when its lines were read; at most 2 GiB are held
#     beside the journal's own limit.
#   - In doubt nothing goes: a gap in the journal or a lost state file
#     starts every clock again; each run first requests 64 KiB of a film
#     through the public vhost and must find it in the record; at most a
#     quarter of the vault per run; half the vault due at once alerts and
#     waits three days first.
#     The clock counts tracked time, so a clock jump or a long outage makes
#     nothing due.
#   - Metrics webtor_vault_gc_* (../textfile-metrics.nix); alerts "Webtor
#     vault cleaner" (../monitoring-alerts.nix) and the daily run's age
#     (../recurring-tasks/registry.nix).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.webtor;
  gc = cfg.vaultGc;
  on = cfg.enable && cfg.vaultUnwatchedDays != null;
  user = "webtor-vault-gc";
  uid = 1242; # ../vault-ids.nix ladder
  stateDir = "/var/lib/${user}";
  metricsDir = "/run/${user}";
  # KEPT in vault_gc.py; on the journal's file system, for hard links
  keptDir = "/var/log/${user}-journal";

  # whose journal is the record
  recorded = [
    (if cfg.native then "webtor-torrent-http-proxy" else "podman-webtor")
  ]
  ++ lib.optional (config.hyper.dubbing.enable or false) "dubd"
  ++ lib.optional (config.hyper.nuvioAddon.enable or false) "nuvio-addon";

  program =
    pkgs.runCommand "webtor-vault-gc"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        meta.mainProgram = "webtor-vault-gc";
      }
      ''
        cp ${./vault-gc/vault_gc.py} vault_gc.py
        cp ${./vault-gc/test_vault_gc.py} test_vault_gc.py
        python3 -m unittest test_vault_gc
        install -Dm755 vault_gc.py $out/bin/webtor-vault-gc
        sed -i '1i #!${pkgs.python3}/bin/python3' $out/bin/webtor-vault-gc
      '';
  configFile = pkgs.writeText "webtor-vault-gc.json" (
    builtins.toJSON {
      days = cfg.vaultUnwatchedDays;
      api = "http://127.0.0.1:${toString cfg.port}";
      inherit (cfg) publicHost;
      inherit (gc) front;
      units = map (u: "${u}.service") recorded;
      # whose journal file each writes to
      uids = lib.listToAttrs (
        map (
          u:
          lib.nameValuePair "${u}.service"
            config.users.users.${config.systemd.services.${u}.serviceConfig.User or "root"}.uid
        ) recorded
      );
      inherit stateDir;
      metrics = "${metricsDir}/webtor-vault-gc.prom";
    }
  );
  environment = {
    VAULT_GC_CONFIG = configFile;
    # seconds after a boot (webtor-vault-gc-track, above)
    VAULT_GC_BOOT_GRACE = "900";
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  };
  serviceConfig = {
    User = user;
    Group = user;
    # reads the journal (all of it: systemd has no finer grant)
    SupplementaryGroups = [ "systemd-journal" ];
    LoadCredential = "key:${config.clan.core.vars.generators.webtor-api.files.key.path}";
    StateDirectory = user;
    StateDirectoryMode = "0700";
    UMask = "0077";
    # an empty root, not a deny list: /vault/* are automounts, which a list
    # would have to mount to hide. No ProtectSystem: "strict" brings the
    # host's whole tree back over it (systemd 262; ./native-test.nix looks)
    TemporaryFileSystem = "/:ro";
    BindReadOnlyPaths = [
      builtins.storeDir
      "/etc/machine-id"
      "-/var/log/journal"
      "-/run/log/journal"
      "-${keptDir}"
    ];
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_UNIX"
    ];
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    NoNewPrivileges = true;
    CapabilityBoundingSet = [ "" ];
    RestrictNamespaces = true;
    LockPersonality = true;
    SystemCallArchitectures = "native";
    MemoryMax = "1G";
    Nice = 10;
    TimeoutStartSec = "30min";
  };
  after = [ "webtor-provision.service" ];
  # links the journal files first; when it fails (an alert, as for any unit)
  # the tracker still runs, and a rotation can be a gap
  webtor-vault-gc-keep = {
    description = "Webtor vault: hold on to the journal files not read yet";
    inherit environment;
    # one mount for both directories: no hard links from one to another. So
    # not in the tracker's namespace either, which "+" does not leave
    unitConfig.RequiresMountsFor = [ keptDir ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe program} keep";
      ProtectSystem = "strict";
      ReadWritePaths = [ "/var/log" ];
      # root, for the journal's files; the state is another user's
      CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
      PrivateNetwork = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      NoNewPrivileges = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      MemoryMax = "256M";
      TimeoutStartSec = "2min";
    };
  };
  path = [ config.systemd.package ];

  webtor-vault-gc = {
    description = "Webtor vault: remove films not played for ${toString cfg.vaultUnwatchedDays} days";
    # killed, or a released film could not be taken back
    onFailure = [ "webtor-vault-gc-track.service" ];
    inherit after environment path;
    serviceConfig = serviceConfig // {
      Type = "oneshot";
      ExecStart = "${lib.getExe program} gc";
      BindPaths = [ stateDir ];
    };
  };
  # `systemctl start --wait webtor-vault-gc-dry-run`: what is due when,
  # counts and sizes in its journal; changes nothing
  webtor-vault-gc-dry-run = {
    description = "Webtor vault: list when films come due";
    inherit after path;
    environment = environment // {
      TZ = "Asia/Bangkok";
      TZDIR = "${pkgs.tzdata}/share/zoneinfo";
    };
    serviceConfig = serviceConfig // {
      Type = "oneshot";
      ExecStart = "${lib.getExe program} dry-run";
      BindReadOnlyPaths = serviceConfig.BindReadOnlyPaths ++ [ stateDir ];
    };
  };
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.webtor = {
    vaultUnwatchedDays = lib.mkOption {
      type = lib.types.nullOr (lib.types.ints.between 7 3650);
      default = 30;
      description = "Films in the vault that nobody has played for this many days are removed (one never played counts from the day it was stored, at the earliest from the day tracking began). A lower value takes effect after three days' notice. Null: films stay until someone removes them.";
    };
    vaultGc.front = lib.mkOption {
      type = lib.types.str;
      default = "https://127.0.0.1:443";
      internal = true;
      description = "This host's listener of the public vhost, for the daily test request (the VM test's differs).";
    };
  };

  config = lib.mkIf on {
    users.users.${user} = {
      inherit uid;
      isSystemUser = true;
      group = user;
    };
    users.groups.${user}.gid = uid;

    systemd.tmpfiles.settings.webtor-vault-gc.${keptDir}.d = {
      user = "root";
      group = "systemd-journal";
      mode = "0750";
    };

    hyper.textfileMetrics.webtor-vault-gc = {
      directory = metricsDir;
      unit = "webtor-vault-gc-track";
      # Webtor's reaper may run soon after a boot
      onBoot = "1min";
      interval = "10min";
      # and just before the reaper's full hour, so that a film opened again
      # is pledged again in time
      timerConfig = {
        OnCalendar = "*:59:20";
        AccuracySec = "1s";
      };
      keep = "webtor_vault_gc_.*";
      service = {
        description = "Webtor vault: note which films were played";
        inherit environment path;
        after = after ++ [ "webtor-vault-gc-keep.service" ];
        wants = [ "webtor-vault-gc-keep.service" ];
        serviceConfig = serviceConfig // {
          ExecStart = "${lib.getExe program} track";
          # killed, or failed (75, TRY_AGAIN) while a released film may
          # still be deleted: again at once, not at the next timer
          Restart = "on-abnormal";
          RestartForceExitStatus = 75;
          RestartSec = "5s";
          RestartSteps = 5;
          RestartMaxDelaySec = "1min";
          TimeoutStartSec = "15min";
          RuntimeDirectoryMode = "0755";
          BindPaths = [
            stateDir
            metricsDir
          ];
        };
      };
    };

    # journald keeps 100 files by default, all users' together. som has 43
    # users with one, and when the clock was set back after the boot of
    # 2026-12-29 all were rotated at once: dubd's and nuvio-addon's lines
    # were deleted, some perhaps unread, a gap that starts all clocks again.
    # Only when files are deleted changes, not the order marker() relies on.
    # SystemMaxUse (4G at most) still limits the size.
    services.journald.settings.Journal.SystemMaxFiles = lib.mkDefault 1000;

    # a dropped line would be a playback nobody recorded (0 would mean
    # journald's global limit, not none)
    systemd.services = lib.mkMerge [
      (lib.genAttrs recorded (_: {
        serviceConfig.LogRateLimitIntervalSec = "1s";
        serviceConfig.LogRateLimitBurst = 10000000;
      }))
      {
        inherit webtor-vault-gc webtor-vault-gc-dry-run webtor-vault-gc-keep;
      }
    ];
    systemd.timers.webtor-vault-gc = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 05:30:00 Asia/Bangkok";
        Persistent = true;
      };
    };
  };
}
