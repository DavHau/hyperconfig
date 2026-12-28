# cronJobs (services.hyperhermes.agents.<name>.cronJobs): an agent's
# scheduled jobs declared in Nix, e.g. a maintenance pass on another model
# than the agent's chat model. Written into the agent's own cron store by
# ./cron-jobs.py before every gateway start (as the agent, through hermes'
# own job API); hermes' scheduler in the gateway runs them like any job.
# Matched by name: a declared job is created or brought back to its
# declaration, one no longer declared is removed, jobs the agent or its
# owner made are never touched. Not for lockedConfig agents (their cron
# store is the agent's, but the declared model needs its credentials in the
# agent's .env as for any job).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  withJobs = lib.filterAttrs (_: a: a.cronJobs != { }) cfg.agents;
  jobType = lib.types.submodule {
    options = {
      prompt = lib.mkOption {
        type = lib.types.str;
        description = "The job's self-contained prompt.";
      };
      schedule = lib.mkOption {
        type = lib.types.str;
        example = "30 3 * * *";
        description = "Any schedule hermes' cronjob tool takes (cron syntax, \"every day at 3am\", \"every 2h\").";
      };
      model = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Model id pinned to the job (null: the agent's main model).";
      };
      provider = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Provider of `model` (e.g. anthropic).";
      };
      reasoningEffort = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Reasoning effort pinned to the job (none, low, medium, high).";
      };
      skills = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Skills loaded before the prompt.";
      };
      toolsets = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = "Toolsets the job's agent gets (null: the agent's cron defaults).";
      };
      deliver = lib.mkOption {
        type = lib.types.str;
        default = "local";
        description = "Where the job's final answer goes (hermes' deliver grammar; local: kept in the cron output only).";
      };
    };
  };
in
{
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.cronJobs = lib.mkOption {
          type = lib.types.attrsOf jobType;
          default = { };
          description = "Scheduled jobs of this agent, by name (./cron-jobs.nix).";
        };
      }
    );
  };

  config = lib.mkIf (withJobs != { }) {
    assertions = lib.mapAttrsToList (user: a: {
      assertion = !a.lockedConfig;
      message = "services.hyperhermes.agents.${user}: cronJobs needs an agent without lockedConfig.";
    }) withJobs;
    systemd.services = lib.mapAttrs' (
      user: a:
      let
        spec = pkgs.writeText "hermes-cron-jobs-${user}.json" (
          builtins.toJSON (
            lib.mapAttrs (_: j: {
              inherit (j)
                prompt
                schedule
                model
                provider
                skills
                deliver
                ;
              reasoning_effort = j.reasoningEffort;
              enabled_toolsets = j.toolsets;
            }) a.cronJobs
          )
        );
      in
      lib.nameValuePair "hermes-agent-${user}" {
        # As the agent (the unit's User=), after core's preStart made the home.
        preStart = lib.mkOrder 1900 ''
          HERMES_HOME=${hlib.stateDir user}/.hermes ${pkgs.coreutils}/bin/timeout 30s \
            ${cfg.package.hermesVenv}/bin/python3 -P ${./cron-jobs.py} ${spec} \
            || echo "hermes: declaring the cron jobs failed; starting anyway" >&2
        '';
      }
    ) withJobs;
  };
}
