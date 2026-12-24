/*
  Freshness of the fleet's recurring tasks: a registry (./registry.nix:
  per task its host, unit, how long since its last successful run may
  be, and how old its result may get) and, on each host with tasks, an
  exporter writing that to a textfile for Alloy -> Mimir, in
  ../textfile-metrics.nix (timer -> .prom.tmp -> mv). Why:
  failed or silently stuck jobs went unseen for a week (the nightly bump:
  7 failed nights; units in the infra-space guest have no exporter, and
  nothing measured whether a "successful" job's outcome moved).

  Imported on every monitoring client (../../flake-parts/nixosConfigurations.nix);
  does nothing on a host without tasks (registry `host` = networking.hostName).

  Two units per host (./recurring_tasks.py, unit-tested at build by
  ./test_recurring_tasks.py):
    - recurring-tasks-probe, hourly, DynamicUser with network: each
      task's `result.command` (prints the unix time the current result
      was made: when main's nixpkgs fell behind its channel, ...) into
      /run/recurring-tasks-probe/results.json.
    - recurring-tasks-metrics, every 5 min, root (it reads the journal and
      the agents' cron state): last successful run per unit from PID 1's
      own "Deactivated successfully" journal entry and the unit's state;
      `container` units are read from the host (`journalctl -M`,
      `systemctl -M`), which closes the guest's exporter gap. Plus each
      hermes agent's count of enabled and failing cron jobs (all
      profiles' jobs.json, read by a forked child running as the agent's
      user, at most 1 MiB each), no alert on those yet.
  Metrics (/run/recurring-tasks/tasks.prom): recurring_task_last_success_seconds,
  recurring_task_result_age_seconds, recurring_task_slo_seconds{kind=run|result},
  recurring_tasks_exporter_last_run_seconds, hermes_cron_jobs_{enabled,failing},
  hermes_resume_missed_{total,recent}{agent,profile,kind=turn|subagent|startup}
  (hermes_resume_read_ok{agent}: 0 when an agent's state could not be read):
  work a restart interrupted that was not resumed (hermes' own
  logs/resume-misses.jsonl of every profile, plus an independent check of
  stale turn markers and parked or lost subagents; recurring_tasks.py
  resume_misses), read as the agent (guest agents through their guest,
  guestHermesHomes). With resumeInbox, an agent with a recent miss also
  files a decision-registry work item (once a day).
  afk_resume_{sessions,missed,unrecoverable}{machine,user}
  (afk_resume_read_ok): afk sessions in a guest user's herdr panes, those
  not running again 10 min after herdr's server started, and those whose
  file or directory is gone (`omp-resume check` of ../herdr-omp-resume, run
  in the guest as the user, all guests in parallel, 30 s each; a guest that
  is not running is skipped; guestOmpUsers).

  Alerts (../monitoring-alerts.nix, PromQL in ./promql.nix): one generic
  "Recurring task stale" warning per task (the 09:00 brief/digest), and a
  dead man's switch paging when an exporter host's timestamp stops for an
  hour; it is evaluated on edi, so it does not depend on som.
  VM test: ./test.nix (check `recurring-tasks`).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.recurringTasks;
  host = config.networking.hostName;
  mine = lib.filterAttrs (_: t: t.host == host) cfg.tasks;
  withResult = lib.filterAttrs (_: t: t.result != null) mine;
  dir = "/run/recurring-tasks";
  probeDir = "/run/recurring-tasks-probe";

  script = pkgs.writers.writePython3Bin "recurring-tasks" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./recurring_tasks.py
  );
  tested = pkgs.runCommand "recurring-tasks-tested" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    cp ${./recurring_tasks.py} recurring_tasks.py
    cp ${./test_recurring_tasks.py} test_recurring_tasks.py
    python3 -m unittest -v test_recurring_tasks
    ln -s ${script} $out
  '';
  bin = "${tested}/bin/recurring-tasks";

  exportConfig = pkgs.writeText "recurring-tasks-export.json" (
    builtins.toJSON {
      tasks = lib.mapAttrsToList (name: t: {
        inherit name;
        unit = t.unit;
        machine = t.container;
        run_slo = t.runSlo;
        result_slo = if t.result == null then null else t.result.slo;
      }) mine;
      probe = "${probeDir}/results.json";
      out = "${dir}/tasks.prom";
      hermes_homes = cfg.hermesHomes;
      inherit host;
      hermes_resume =
        lib.mapAttrsToList (agent: home: { inherit agent home; }) cfg.hermesHomes
        ++ lib.mapAttrsToList (agent: a: {
          inherit agent;
          inherit (a) home machine;
          user = if a.user == null then agent else a.user;
          inherit bin;
        }) cfg.guestHermesHomes;
      resume_inbox = cfg.resumeInbox;
      omp_resume = map (u: {
        inherit (u) machine user home;
        omp_resume = "${u.package}/bin/omp-resume";
      }) cfg.guestOmpUsers;
      inherit bin;
    }
  );
  probeConfig = pkgs.writeText "recurring-tasks-probe.json" (
    builtins.toJSON {
      tasks = lib.mapAttrsToList (name: t: {
        inherit name;
        inherit (t.result) command;
      }) withResult;
      out = "${probeDir}/results.json";
    }
  );

  task = lib.types.submodule {
    options = {
      host = lib.mkOption {
        type = lib.types.str;
        description = "Machine whose exporter reports the task.";
      };
      unit = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "systemd unit whose successful runs count.";
      };
      container = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "nspawn guest of `host` the unit runs in.";
      };
      runSlo = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Max seconds since the unit's last successful run.";
      };
      result = lib.mkOption {
        default = null;
        type = lib.types.nullOr (
          lib.types.submodule {
            options = {
              command = lib.mkOption {
                type = lib.types.str;
                description = "bash printing the unix time the current result was made (unprivileged, network).";
              };
              slo = lib.mkOption {
                type = lib.types.ints.positive;
                description = "Max age of the result in seconds.";
              };
              what = lib.mkOption {
                type = lib.types.str;
                description = "The result, in a few words (for the brief).";
              };
            };
          }
        );
      };
      repair = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Skill that repairs the task; null = by hand.";
      };
      owner = lib.mkOption {
        type = lib.types.str;
        default = "infra";
      };
    };
  };

  agents = config.services.hyperhermes.agents or { };

  # For `status` (the brief, on the monitoring server): every host's tasks.
  registryJson = pkgs.writeText "recurring-tasks-registry.json" (
    builtins.toJSON (
      lib.mapAttrs (_: t: {
        inherit (t) host repair;
        run_slo = t.runSlo;
        result_slo = if t.result == null then null else t.result.slo;
        result_what = if t.result == null then null else t.result.what;
      }) cfg.tasks
    )
  );
in
{
  imports = [ ../textfile-metrics.nix ];

  options.hyper.recurringTasks = {
    tasks = lib.mkOption {
      type = lib.types.attrsOf task;
      default = import ./registry.nix;
      defaultText = lib.literalExpression "import ./registry.nix";
      description = "The fleet's recurring tasks (all hosts; each host exports its own).";
    };
    hermesHomes = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      # as ../hermes-agents-backup finds them
      default = lib.mapAttrs (
        a: c: if c.lockedConfig or false then "/var/lib/hermes/${a}/home" else "/var/lib/hermes/${a}/state/.hermes"
      ) agents;
      defaultText = lib.literalMD "every `services.hyperhermes.agents` entry's HERMES_HOME";
      description = "Hermes agents whose cron jobs are counted (agent -> HERMES_HOME); the name is the agent's user, whose rights the files are read with.";
    };
    guestHermesHomes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            machine = lib.mkOption {
              type = lib.types.str;
              description = "The nspawn guest the agent runs in.";
            };
            home = lib.mkOption {
              type = lib.types.str;
              description = "Its HERMES_HOME inside the guest.";
            };
            user = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "The guest user it runs as (default: the agent's name).";
            };
          };
        }
      );
      default = { };
      description = "Hermes agents inside a guest (own user namespace) whose resume misses are counted; read in the guest as its user.";
    };
    guestOmpUsers = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            machine = lib.mkOption {
              type = lib.types.str;
              description = "The nspawn guest.";
            };
            user = lib.mkOption {
              type = lib.types.str;
              description = "The guest user whose herdr holds afk sessions.";
            };
            home = lib.mkOption {
              type = lib.types.str;
              description = "Its home in the guest.";
            };
            package = lib.mkOption {
              type = lib.types.package;
              description = "omp-resume (../herdr-omp-resume) as the guest has it; its store path runs in the guest.";
            };
          };
        }
      );
      default = [ ];
      description = "Guest users whose afk sessions in herdr panes must come back after a restart (../herdr-omp-resume): afk_resume_missed, checked in the guest as the user.";
    };
    resumeInbox = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            path = lib.mkOption {
              type = lib.types.str;
              description = "The inbox file (in the guest when machine is set). It must exist.";
            };
            machine = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "The nspawn guest the registry lives in; the line is appended there as user.";
            };
            user = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "The guest user owning the inbox.";
            };
          };
        }
      );
      default = null;
      example = {
        path = "/home/infra/decisions/inbox.jsonl";
        machine = "infra-space";
        user = "infra";
      };
      description = "The decision registry's inbox: an agent with a recent resume miss files a work item there, once a day.";
    };
    statusCommand = lib.mkOption {
      type = lib.types.functionTo lib.types.str;
      readOnly = true;
      default = url: "${bin} status --registry ${registryJson} --url ${lib.escapeShellArg url}";
      defaultText = lib.literalMD "`recurring-tasks status` of the whole registry";
      description = "Given Mimir's Prometheus API URL: a command printing every task's freshness as JSON (the morning brief's section).";
    };
  };

  config = lib.mkIf (mine != { } || cfg.hermesHomes != { } || cfg.guestOmpUsers != [ ]) {
    assertions = lib.mapAttrsToList (name: t: {
      assertion = (t.unit != null) == (t.runSlo != null) && (t.unit != null || t.result != null);
      message = "recurring task ${name}: unit and runSlo go together, and it needs one of them or a result";
    }) mine;

    hyper.textfileMetrics.recurring-tasks = {
      directory = dir;
      unit = "recurring-tasks-metrics";
      onBoot = "2min";
      interval = "5min";
      keep = "recurring_tasks?_.*|hermes_cron_jobs_.*|hermes_resume_(missed_.*|read_ok)|afk_resume_(sessions|missed|unrecoverable|read_ok)";
      # The exporter renames tasks.prom into place itself.
      service = {
        description = "Write recurring tasks' freshness for Alloy";
        path = [ config.systemd.package ];
        serviceConfig = {
          ExecStart = "${bin} export --config ${exportConfig}";
          # per agent up to 30 s (60 s and 90 s for a guest's; the afk checks
          # run in parallel, 30 s at most): stays below the 5 min interval
          TimeoutStartSec = "4min 30s";
          ProtectSystem = "strict";
          # the registry's inbox: one appended line a day per agent with a miss
          # (a host inbox only; a guest's is appended in the guest, as its owner)
          ReadWritePaths = lib.optional (
            cfg.resumeInbox != null && cfg.resumeInbox.machine == null
          ) "-${dirOf cfg.resumeInbox.path}";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          # it parses files the agents write
          MemoryMax = "512M";
        };
      };
    };

    systemd.services.recurring-tasks-probe = lib.mkIf (withResult != { }) {
      description = "Measure recurring tasks' result age";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      path = [
        pkgs.bash
        pkgs.coreutils
        pkgs.curl
        pkgs.gnused
        pkgs.jq
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${bin} probe --config ${probeConfig}";
        DynamicUser = true;
        RuntimeDirectory = "recurring-tasks-probe";
        RuntimeDirectoryPreserve = true;
        RuntimeDirectoryMode = "0755";
        TimeoutStartSec = "10min";
        ProtectHome = true;
        PrivateDevices = true;
        CapabilityBoundingSet = "";
        SystemCallFilter = [ "@system-service" ];
      };
    };
    systemd.timers.recurring-tasks-probe = lib.mkIf (withResult != { }) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = "1h";
        RandomizedDelaySec = "5min";
      };
    };
  };
}
