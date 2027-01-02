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
# The same record holds a planned start (--at, --in): a transient timer starts
# the job, and the resume service sets that timer again after a restart, or
# starts the job at once if its time passed meanwhile. (2027-01-02: a check
# planned with `systemd-run --user --on-calendar` was gone after som's restart,
# and nobody heard of it. An agent's own systemd-run now says so:
# ./agent-config.nix, timerHint.)
#
# One job must not end the others': each has a memory limit (`memory` below),
# beyond which it alone ends, its log and --list saying why. (2027-01-01: one
# evaluation took 33 GiB, and the OOM killer ended another agent's test too.)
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
  # as agent-run.py reads it
  size = lib.types.strMatching "[0-9]+[KMGT]";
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

  options.services.hyperhermes.longJobs.memory = {
    max = lib.mkOption {
      type = size;
      default = "24G";
      description = ''
        Memory limit (MemoryMax=) of a job of `agent-run` that names none,
        and of each command an agent's terminal tool or execute_code runs in
        a scope of its own (there it also replaces a limit hermes sets,
        TERMINAL_LOCAL_MEMORY_MAX_MB for one). Not under it, because they
        run in the unit of the gateway or dashboard: pty commands of a
        dashboard chat, and MCP servers.
        The biggest of som's agents' peaked at 19.1 GiB (20 days to
        2027-01-01, 180 jobs), so it ends a runaway only.
      '';
    };
    swapMax = lib.mkOption {
      type = size;
      default = "4G";
      description = "Likewise its MemorySwapMax=: one job must not fill the swap either.";
    };
    most = lib.mkOption {
      type = lib.types.nullOr size;
      default = null;
      example = "24G";
      description = "The most `agent-run --memory` may ask for, where all jobs share a limit that one could use up; null: anything.";
    };
  };

  config = lib.mkIf (config.services.hyperhermes.agents != { }) (
    lib.mkMerge [
      (import ./long-jobs/unit.nix args)
      { services.hyperhermes.skillDirs = [ "${skill}/share/skills" ]; }
    ]
  );
}
