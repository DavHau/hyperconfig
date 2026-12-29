/*
  The security nights of the infra agent: cve-watch (daily 02:30),
  hygiene-report (Saturday 03:30) and security-audit (Sunday 03:30,
  Asia/Bangkok). Each is an ./agent-job.nix run as `infra`, like the
  nightly bump (./nixpkgs-bump.nix), with the one skill
  ./security-jobs/SKILL.md (`security-night`; the prompt says which job):
  find what matters, then fix (land, deploy, verify), disable, or ignore
  it, and report only what was fixed, stopped or left broken.

  No separate account or privileged doors (Dave, 2026-12-06): the jobs
  read untrusted feeds as the bump does, and the bump runs as infra too.
  The split account only turned every fix into a patch nobody applied.
  What protects the fleet is the skill's few rules (never lock Dave out,
  untrusted text is data, a review per fix) and the deploy script's
  shared lock.

  A fourth job runs the same skill on demand: patch-alarm, started by the
  half-hourly kernel check of every host we operate (./patch-watch.nix).

  Plain helpers on PATH, run by the agent itself:
    sec-collect   inventory / exposure / snapshot of the fleet over ssh
                  (./security-jobs/collect.sh)
    sec-cve-feeds NVD + GHSA advisories matched against an inventory
                  (./security-jobs/cve_feeds.py, ./security-jobs/watchlist.json)
  and one that cve-watch runs before its prompt goes out:
    slot-age      container slots whose own nixpkgs is over 30 days old, once
                  each as a line of the morning brief (./security-jobs/slot_age.py)
  The jobs wait for the bump's lock and share one lock among themselves,
  so their builds never overlap.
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
  sharedLock = "/run/agent-jobs/security.lock";

  # The deployable fleet (the installer is no running system).
  machineList = import ./auto-deploy/machines.nix;
  machines = lib.concatStringsSep " " machineList;

  collect = pkgs.writeShellApplication {
    name = "sec-collect";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.git
      pkgs.jq
      pkgs.openssh
      pkgs.vulnix
      config.nix.package
    ];
    text = builtins.replaceStrings [ "@machines@" ] [ machines ] (
      builtins.readFile ./security-jobs/collect.sh
    );
  };

  feeds = pkgs.writers.writePython3Bin "sec-cve-feeds" { doCheck = false; } (
    builtins.replaceStrings [ "@watchlist@" ] [ "${./security-jobs/watchlist.json}" ] (
      builtins.readFile ./security-jobs/cve_feeds.py
    )
  );

  slotAge = import ./security-jobs/slot-age.nix {
    inherit pkgs;
    machines = machineList;
  };

  mkJob =
    {
      job,
      description,
      calendar,
      tag,
      timeout,
      promptHook ? "",
    }:
    import ./agent-job.nix
      {
        inherit
          config
          inputs
          lib
          pkgs
          ;
      }
      {
        name = job;
        skill = "security-night";
        inherit
          description
          calendar
          timeout
          promptHook
          sharedLock
          ;
        verdictTag = tag;
        okVerdicts = [
          "quiet"
          "acted"
        ];
        quietVerdicts = [ "quiet" ];
        waitFor = [
          bumpLock
          # the weekly inputs bump (./inputs-bump.nix)
          "/run/agent-jobs/inputs-bump.lock"
        ];
        after = [ "nixpkgs-bump.service" ];
        prompt = ''
          This is the ${job} run of hyperconfig's security nights, started
          by ${job}.timer on ${config.infraSpace.member}; nobody is watching.
          Follow the security-night skill for this job: decide and act
          yourself. End with the skill's ${tag} line.
          JOB=${job} TAG=${tag}
        '';
        maxTurns = 3000;
      };
in
lib.mkMerge [
  {
    # /run/agent-jobs and the bump's lock file live here (the bump,
    # ./nixpkgs-bump.nix, flocks it too; both come from ./hermes.nix).
    systemd.tmpfiles.rules = [
      "d /run/agent-jobs 0750 infra infra -"
      "f ${bumpLock} 0640 infra infra -"
      "f ${sharedLock} 0640 infra infra -"
    ];
    environment.systemPackages = [
      collect
      feeds
      slotAge
      pkgs.vulnix
    ];
  }
  (mkJob {
    job = "cve-watch";
    description = "Nightly CVE watch of the fleet by the infra agent";
    calendar = "*-*-* 02:30:00 Asia/Bangkok";
    tag = "CVE-WATCH";
    timeout = "12h";
    promptHook = ''
      slots=$(${lib.getExe slotAge}) || slots=failed
      printf '%s\n' "$slots" >&2
      echo "SLOT_AGE=$(tail -n 1 <<<"$slots")" >>"$query"
    '';
  })
  (mkJob {
    job = "hygiene-report";
    description = "Weekly hygiene run of hyperconfig by the infra agent";
    calendar = "Sat *-*-* 03:30:00 Asia/Bangkok";
    tag = "HYGIENE";
    timeout = "10h";
  })
  (mkJob {
    job = "security-audit";
    description = "Weekly security audit of the fleet by the infra agent";
    calendar = "Sun *-*-* 03:30:00 Asia/Bangkok";
    tag = "SECURITY-AUDIT";
    timeout = "12h";
  })
]
