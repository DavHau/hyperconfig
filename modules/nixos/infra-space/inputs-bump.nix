/*
  The weekly bump of every other flake input and followable pin of
  hyperconfig, run by the infra-space agent (./inputs-bump/SKILL.md, skill
  `inputs-bump`): every root input of flake.lock but nixpkgs and searxng
  (the nightly bump's, ./nixpkgs-bump.nix), and every pin outside the lock
  that ./inputs-bump/pins.json marks as followed (packages at a release
  with version + hash, Dave's own projects pinned by rev). Each run moves
  them, evaluates and builds what changed, bisects a breakage to the input
  or pin that caused it, fixes it or holds that one back (its old lock
  entry stays, a line in ~/inputs-bump/notes.md, retried next run), and
  lands the green rest on main after two reviews and the lock check. Never
  deploys: the next night's auto-deploy (Friday 04:30) rolls it out.
  Dave (2026-12-11): "next to bumping nixpkgs we should also have a job
  that bumps all the other inputs and dependencies. let's do all in one
  except the nixpkgs which stays a separate job."

  Weekly, Thursday 03:30 Asia/Bangkok, not nightly: moving ~37 inputs
  (clan-core, nix, hermes, afk/omp, agave, spaces) rebuilds most machines
  and their VM checks and restarts agents fleet-wide; on som (memory-tight,
  one heavy build at a time) that is hours, and Dave's and other teams'
  projects then change behaviour at most once a week, in one reviewed
  batch. Thursday is the free night of the 03:30 series (reviews Mon-Wed,
  hygiene Sat, audit Sun). It waits for the nightly bump's, the security
  nights' and the reviews' locks (and for the bump and cve-watch themselves) and holds
  /run/agent-jobs/inputs-bump.lock, which those jobs and job-doctor wait
  for when a run overruns into their night. auto-deploy (04:30) does not:
  it deploys main as every night (this unit survives a switch,
  restartIfChanged off, and ./agent-job.nix's follower resumes a turn a
  gateway restart cut off), and what this run merges rolls out the next
  night (Friday 04:30). Tonight's deploy beside this run is no second
  heavy build: it deploys main, which the nightly bump already built.

  Same mechanism as the nightly bump (./agent-job.nix: timer, oneshot
  client, verdict, OnFailure= notice and job-doctor trigger, registered in
  infraSpace.agentJobs for the morning brief) and the same tools: every
  nix command through nixpkgs-bump-nix (som's build caps), the gate
  nixpkgs-bump-eval, the no-overlap check ./nixpkgs-bump/busy.nix on this
  job's own sessions. Its own helper, deterministic and unit-tested at
  build time (./inputs-bump/test_pins.py):

    inputs-bump-pins inputs|list|check|set|audit|log|changed|guard
                    (./inputs-bump/pins.py header): the inputs to move, the
                    pins and their upstream's newest release, rewriting a
                    pin with its prefetched hash, the registry's coverage of
                    every fetcher in the repo, an input's commit log for the
                    changelog read, which attributes' drvPaths changed, and
                    the lock check before the push.
*/
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  user = "infra";
  home = "/home/${user}";
  logDir = "${home}/inputs-bump";
  lock = "/run/agent-jobs/inputs-bump.lock";

  pinsPy = ./inputs-bump/pins.py;
  pinsBin = pkgs.writers.writePython3Bin "inputs-bump-pins" {
    flakeIgnore = [
      "E501"
      "E731"
    ];
  } (
    builtins.readFile pinsPy
  );
  # Tested at build; carries its own PATH (git, jj, nix), so the agent's
  # environment cannot blind it.
  pinsTool =
    pkgs.runCommand "inputs-bump-pins-tested"
      {
        nativeBuildInputs = [
          pkgs.python3
          pkgs.git
          pkgs.makeWrapper
        ];
      }
      ''
        cp ${pinsPy} pins.py
        cp ${./inputs-bump/test_pins.py} test_pins.py
        HOME=$TMPDIR python3 -m unittest -v test_pins
        makeWrapper ${pinsBin}/bin/inputs-bump-pins $out/bin/inputs-bump-pins \
          --prefix PATH : ${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.git
              pkgs.jujutsu
              pkgs.openssh
              config.nix.package
            ]
          }
      '';

  busy = import ./nixpkgs-bump/busy.nix {
    inherit pkgs;
    stateDb = "${inputs.hyperhermes.lib.lockedHermesHome user}/state.db";
    cwd = logDir;
  };

  job = import ./agent-job.nix { inherit config inputs lib pkgs; } {
    name = "inputs-bump";
    description = "Weekly bump of hyperconfig's other inputs and pins by the infra agent";
    # Thursday 03:30 at Dave's (+07); the guest itself has no zone (UTC).
    calendar = "Thu *-*-* 03:30:00 Asia/Bangkok";
    prompt = ''
      This is the weekly inputs bump of hyperconfig, started by
      inputs-bump.timer on ${config.infraSpace.member}; nobody is watching.
      Follow the inputs-bump skill to the end: move every input but
      nixpkgs and searxng and every followed pin, keep main green, land
      the rest. Never deploy. End with the skill's INPUTS-BUMP line.
    '';
    busyCheck = "exec ${lib.getExe busy}";
    verdictTag = "INPUTS-BUMP";
    okVerdicts = [
      "quiet"
      "acted"
      # an earlier run was still going (busyCheck); twice in a row fails
      "skipped"
    ];
    quietVerdicts = [ "quiet" ];
    waitFor = [
      "/run/agent-jobs/nixpkgs-bump.lock"
      "/run/agent-jobs/security.lock"
      "/run/agent-jobs/review.lock"
    ];
    after = [
      "nixpkgs-bump.service"
      "cve-watch.service"
    ];
    sharedLock = lock;
    lockTimeout = 60; # only its own runs take it; keeps the sum below at 21 h
    # 16 h cut off two runs that were nearly done (2026-12-21, 2026-12-24: a
    # hermes minor's patch port alone took 5.7 h). 17 h plus the wait for
    # other jobs (./agent-job.nix, 4 h) is 21 h from Thursday 03:30 (+15 min
    # jitter): it ends before Friday's 01:30 nixpkgs bump, and within the
    # 24 h in which ./agent-job.nix resumes a cut-off run; a run that need
    # not wait has all 21 h. The run SLO in ../recurring-tasks/registry.nix
    # follows it.
    timeout = "17h";
    maxTurns = 3000;
    resumeNote = " Never deploy.";
  };
in
lib.mkMerge [
  {
    # /run/agent-jobs comes from ./security-jobs.nix
    systemd.tmpfiles.rules = [ "f ${lock} 0640 infra infra -" ];
    environment.systemPackages = [ pinsTool ];
  }
  job
]
