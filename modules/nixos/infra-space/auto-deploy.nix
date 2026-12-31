/*
  The nightly deploy: the infra agent with ./auto-deploy/SKILL.md (goal:
  every machine runs main@origin by morning, healthy; a change of the
  boot parts (kernel, initrd, kernel modules such as NVIDIA's, params:
  ../restart-needed's one rule) gets `boot` + a clean reboot on servers
  that unlock on their own, one machine at a time, som last; laptops are switched
  only, never rebooted (disk passphrase at boot; ../restart-needed shows
  "Restart Needed" in their taskbar instead), and what a live switch
  refuses becomes their next boot (`apply <laptop> boot`); whatever breaks, the
  agent fixes, rolls back or disables, and only tells Dave what it stopped or left broken, as brief
  notices). Dave 2026-12-06: simple and agentic like the bump, no
  pipeline. A guest module of ./hermes.nix (som only); the unit is
  ./agent-job.nix's.

  Why a timer, not hermes' cron: ./nixpkgs-bump.nix's header (cron jobs
  are agent-editable state).

  `auto-deploy` (./auto-deploy/auto-deploy.sh) does the mechanics the
  same way each time (plan, apply switch|reboot|boot, the reboot wait, health
  diff, selfheal confirm); each apply builds and copies first, then holds
  the fleet deploy lock ${lock}. The same lock is taken by the interactive sessions'
  deploy-parallel.sh (the fleet-change-delegation skill), which the
  security nights deploy through too: two deploys from different trees roll each other back.

  Starts at 04:30 +07, after the bump (01:30) and the CVE watch (02:30):
  it waits for both, but only until 06:00. Then it deploys main as it is
  (the prompt says BUSY=); what they still land rolls out the next night.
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
  # the fleet's machines (Agave's deploy takes the same list)
  machines = import ./auto-deploy/machines.nix;

  tool = import ./auto-deploy/package.nix {
    inherit pkgs lib machines lock;
    nix = config.nix.package;
    steps = "${logDir}/steps";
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
    startBy = "06:00";
    timeout = "8h";
    # a run som's switch or reboot cut off is resumed after it
    # (./agent-job.nix, Restarts): it checks som, never applies it twice
    resumeNote = " Deploy only through auto-deploy; som last. If som was applied already (its pending record in ~/auto-deploy/steps, fleet-deploy-guard status on som), never apply it again: read its verdict (journalctl -u auto-deploy-collect) and finish the report.";
  };
in
lib.mkMerge [
  {
    environment.systemPackages = [ tool ];
    # /run/agent-jobs itself comes from ./security-jobs.nix
    systemd.tmpfiles.rules = [
      "f ${lock} 0640 infra infra -"
      # who deploys at all, shared (./auto-deploy/common.sh, run_enter)
      "f ${lib.removeSuffix ".lock" lock}.runs 0640 infra infra -"
    ];
    # A detached som apply (`apply som switch|reboot --detach`, by this
    # job or deploy-parallel.sh) ends before its switch, which may restart
    # this container and kill whoever started it (2026-12-19 22:14: a
    # deploy's status line, post-checks and done marker never came). Its
    # verdict is collected here instead: at every start of the container
    # (after the restart the switch did, or the reboot), from the record
    # the apply left in
    # ${logDir}/steps/pending; collected once (moved to pending-done/), so a
    # second start finds nothing. When the switch only reloads this guest,
    # the caller's own `auto-deploy collect` (deploy-parallel) gives it.
    # restartIfChanged off: the switch that reloads this guest must not kill
    # a collect waiting for it. The nightly job's records end up in this
    # unit's journal (journalctl -M infra-space -u auto-deploy-collect).
    systemd.services.auto-deploy-collect = {
      description = "Verdict of a detached som deploy (auto-deploy collect --pending)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "infra-space-secrets.service"
      ];
      restartIfChanged = false;
      unitConfig.ConditionDirectoryNotEmpty = "${logDir}/steps/pending";
      path = [ pkgs.coreutils ];
      serviceConfig = {
        # not oneshot: a guest switch that starts it (its first deploy)
        # must not wait for it while it waits for that very switch
        Type = "exec";
        User = "infra";
        Group = "infra";
        WorkingDirectory = "/home/infra";
        Environment = [ "HOME=/home/infra" ];
        ExecStart = "${tool}/bin/auto-deploy collect --pending";
        # a reboot's record waits up to ~4 h, a switch's ~1 h
        RuntimeMaxSec = "5h";
        SuccessExitStatus = [ 3 ];
      };
    };
  }
  job
]
