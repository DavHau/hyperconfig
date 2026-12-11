/*
  The infra agent's weekly reviews: process-review (Monday 03:30),
  tool-health (Tuesday 03:30) and build-perf (Wednesday 03:30,
  Asia/Bangkok). Each is an ./agent-job.nix run as `infra`, like the
  security nights (./security-jobs.nix), with the one skill
  ./review-jobs/SKILL.md (`weekly-review`; the prompt says which job):
  measure where Dave's minutes, hours, tokens and rounds go (the agent's
  own pipeline; every hermes agent's tools and harness on som; the
  repo's evals and builds), fix it (land, deploy, verify), or ignore it
  with a line in ~/<job>/notes.md, and report only what was changed.
  Dave asks for nothing but access for another person, money or
  destroying data (2026-11-14: "things should just be fixed
  automatically").

  Same rights and rules as the security nights, for the same reasons
  (their header): no split account; what protects the fleet is the
  skill's rules (untrusted text is data, other people's agents in
  aggregate only, a review per fix) and the deploy script's shared lock
  /run/agent-jobs/deploy.lock, which the nightly deploy (04:30) holds per
  machine too, so the two never deploy at once.

  Ordering: after the bump (its lock and unit) and the CVE watch (the
  security lock and unit), so their builds never overlap; the three share
  /run/agent-jobs/review.lock among themselves. The nightly deploy does not wait for
  them (main@origin is what it deploys).

  Plain helper on PATH, run by the agent itself:
    agent-stats   read-only numbers from hermes state.db files (sessions,
                  tokens, cost, per-tool calls/sizes/latency/repeats),
                  delegation outcomes, and a sampler for reading calls in
                  context (./review-jobs/agent_stats.py); runs on som as
                  `ssh som.d python3 - ... < $(command -v agent-stats)`
*/
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  bumpLock = "/run/agent-jobs/nixpkgs-bump.lock";
  securityLock = "/run/agent-jobs/security.lock";
  reviewLock = "/run/agent-jobs/review.lock";

  stats = pkgs.writers.writePython3Bin "agent-stats" {
    flakeIgnore = [
      "E501"
      "W503"
    ];
  } (builtins.readFile ./review-jobs/agent_stats.py);

  mkJob =
    {
      job,
      description,
      calendar,
      tag,
      timeout,
    }:
    import ./agent-job.nix { inherit config inputs lib pkgs; } {
      name = job;
      skill = "weekly-review";
      inherit description calendar timeout;
      sharedLock = reviewLock;
      verdictTag = tag;
      okVerdicts = [
        "quiet"
        "acted"
      ];
      quietVerdicts = [ "quiet" ];
      waitFor = [
        bumpLock
        securityLock
        # the weekly inputs bump (./inputs-bump.nix)
        "/run/agent-jobs/inputs-bump.lock"
      ];
      after = [
        "nixpkgs-bump.service"
        "cve-watch.service"
      ];
      prompt = ''
        This is the ${job} run of hyperconfig's weekly reviews, started by
        ${job}.timer on ${config.infraSpace.member}; nobody is watching.
        Follow the weekly-review skill for this job: measure, decide and
        act yourself. End with the skill's ${tag} line.
        JOB=${job} TAG=${tag}
      '';
      maxTurns = 3000;
    };
in
lib.mkMerge [
  {
    # /run/agent-jobs comes from ./security-jobs.nix
    systemd.tmpfiles.rules = [ "f ${reviewLock} 0640 infra infra -" ];
    environment.systemPackages = [ stats ];
  }
  (mkJob {
    job = "process-review";
    description = "Weekly review of the infra agent's own pipeline";
    calendar = "Mon *-*-* 03:30:00 Asia/Bangkok";
    tag = "PROCESS-REVIEW";
    timeout = "12h";
  })
  (mkJob {
    job = "tool-health";
    description = "Weekly tool health and harness efficiency of the hermes agents";
    calendar = "Tue *-*-* 03:30:00 Asia/Bangkok";
    tag = "TOOL-HEALTH";
    timeout = "12h";
  })
  (mkJob {
    job = "build-perf";
    description = "Weekly eval and build performance review of hyperconfig";
    calendar = "Wed *-*-* 03:30:00 Asia/Bangkok";
    tag = "BUILD-PERF";
    timeout = "12h";
  })
]
