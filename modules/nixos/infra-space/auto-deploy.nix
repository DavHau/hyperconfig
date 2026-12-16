/*
  The nightly deploy: the infra agent with ./auto-deploy/SKILL.md (goal:
  every machine runs main@origin by morning, healthy; a change of the
  boot parts (kernel, initrd, kernel modules such as NVIDIA's, params:
  ../restart-needed's one rule) gets `boot` + a clean reboot on servers
  that unlock on their own, one machine at a time, som last; laptops are switched
  only, never rebooted (disk passphrase at boot; ../restart-needed shows
  "Restart Needed" in their taskbar instead); whatever breaks, the
  agent fixes, rolls back or disables, and only tells Dave what it stopped or left broken, as brief
  notices). Dave 2026-12-06: simple and agentic like the bump, no
  pipeline. A guest module of ./hermes.nix (som only); the unit is
  ./agent-job.nix's.

  Why a timer, not hermes' cron: ./nixpkgs-bump.nix's header (cron jobs
  are agent-editable state).

  `auto-deploy` (./auto-deploy/auto-deploy.sh) does the mechanics the
  same way each time (plan, apply switch|reboot, the reboot wait, health
  diff, selfheal confirm) and holds the fleet deploy lock ${lock} for
  each apply. The same lock is taken by the interactive sessions'
  deploy-parallel.sh (the fleet-change-delegation skill), which the
  security nights deploy through too: two deploys from different trees roll each other back.

  Starts at 04:30 +07, after the bump (01:30) and the CVE watch (02:30):
  it waits for both their locks and is ordered after both units.
*/
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  lock = "/run/agent-jobs/deploy.lock";
  logDir = "/home/infra/auto-deploy";
  machines = [
    "amy"
    "bam"
    "cm-pi"
    "edi"
    "joy"
    "nas"
    "sgp"
    "som"
    "vit"
  ];

  tool = pkgs.writeShellApplication {
    name = "auto-deploy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gnutar
      pkgs.gzip
      pkgs.openssh
      pkgs.util-linux
    ];
    # the remote scripts are single-quoted on purpose (they expand on the
    # target)
    excludeShellChecks = [ "SC2016" ];
    # failures are handled step by step
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text =
      builtins.replaceStrings
        [ "@lock@" "@nix@" "@machines@" "@steps@" "@restartNeeded@" "@canAutoUnlock@" "@agentJobs@" "@verifyClosure@" ]
        [
          lock
          "${config.nix.package}/bin/nix"
          (lib.concatStringsSep " " machines)
          "${logDir}/steps"
          # the fleet's one reboot rule and the unlock check, run on targets
          "${../restart-needed/restart-needed.sh}"
          "${../restart-needed/can-auto-unlock.sh}"
          # this container's agent jobs: som's detached reboot waits for them
          (lib.concatStringsSep "," (lib.attrNames config.infraSpace.agentJobs))
          # store verification of the new closure, run on targets (part 7)
          "${../self-heal/verify-closure.sh}"
        ]
        (builtins.readFile ./auto-deploy/auto-deploy.sh);
  };

  job = import ./agent-job.nix { inherit config inputs lib pkgs; } {
    name = "auto-deploy";
    description = "Nightly deploy of main@origin to the fleet by the infra agent";
    calendar = "*-*-* 04:30:00 Asia/Bangkok";
    prompt = ''
      This is the nightly deploy of the fleet, started by
      auto-deploy.timer on ${config.infraSpace.member}; nobody is
      watching. Follow the auto-deploy skill to the end: every machine on
      main@origin by morning, som last. End with the skill's AUTO-DEPLOY
      line.
    '';
    verdictTag = "AUTO-DEPLOY";
    okVerdicts = [
      "done"
      "unchanged"
    ];
    quietVerdicts = [ "unchanged" ];
    waitFor = [
      "/run/agent-jobs/nixpkgs-bump.lock"
      "/run/agent-jobs/security.lock"
      # not the weekly inputs bump's (./inputs-bump.nix): it runs for
      # hours from 03:30, and waiting would push som's deploy into Dave's
      # morning. Its unit survives a switch (restartIfChanged off) and
      # resumes a turn a gateway restart cut off (./agent-job.nix); what
      # it merges rolls out the next night.
    ];
    after = [
      "nixpkgs-bump.service"
      "cve-watch.service"
    ];
    timeout = "8h";
    resumeNote = " Deploy only through auto-deploy; som last.";
  };
in
lib.mkMerge [
  {
    environment.systemPackages = [ tool ];
    # /run/agent-jobs itself comes from ./security-jobs.nix
    systemd.tmpfiles.rules = [ "f ${lock} 0640 infra infra -" ];
  }
  job
]
