# Agents' long jobs across a restart of the host or container: `agent-run`
# (./long-jobs/agent-run.py) and the skill `long-jobs` for every agent.
#
# A `systemd-run --user` job outlives the agent's own restarts, but not the
# host's or container's: it was gone without a line in its log, and whoever
# polled its status file waited for ever (2026-12-28: infra-space restarted,
# a dozen queued checks were started again by hand). agent-run writes the job
# down; at the next start of the user manager agent-run-resume.service starts
# those marked --repeat again (3 times, within 2 days) and writes "cut off by
# a restart" into the logs of the others.
#
# Not for unattended agent runs (infra-space's agent-job.nix), which continue
# their session instead of starting over. Test: ../../checks/long-jobs.
{
  config,
  lib,
  pkgs,
  ...
}@args:
let
  skill = import ../../lib/agent-skill.nix pkgs {
    name = "long-jobs";
    src = lib.fileset.toSource {
      root = ./long-jobs;
      fileset = ./long-jobs/SKILL.md;
    };
  };
in
{
  options.services.hyperhermes.longJobs.skill = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    internal = true;
    default = skill;
    description = "The long-jobs skill package (every agent's skill roots carry it).";
  };

  config = lib.mkIf (config.services.hyperhermes.agents != { }) (
    lib.mkMerge [
      (import ./long-jobs/unit.nix args)
      { services.hyperhermes.skillDirs = [ "${skill}/share/skills" ]; }
    ]
  );
}
