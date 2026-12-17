# The `auto-deploy` tool (./auto-deploy.sh) for one deployer. Hermes'
# infra-space builds it in ../auto-deploy.nix; Dave's Agave in
# ../../spaces/agave-fleet-deploy.nix, with its own fleet checkout, git
# remote, host names (the tunnels' `<m>`, not the mesh's `<m>.d`) and
# lock. Both claim each machine through its fleet-deploy-guard first.
{
  pkgs,
  lib,
  nix,
  machines,
  steps,
  lock,
  repo ? "/home/infra/hyperconfig",
  remote ? "origin",
  hostSuffix ? ".d",
  holder ? "hermes",
  clan ? "/run/current-system/sw/bin/clan",
  agentJobs ? [ ],
}:
pkgs.writeShellApplication {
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
      [
        "@lock@"
        "@nix@"
        "@machines@"
        "@steps@"
        "@restartNeeded@"
        "@canAutoUnlock@"
        "@agentJobs@"
        "@verifyClosure@"
        "@repo@"
        "@remote@"
        "@hostSuffix@"
        "@holder@"
        "@clan@"
      ]
      [
        lock
        "${nix}/bin/nix"
        (lib.concatStringsSep " " machines)
        steps
        # the fleet's one reboot rule and the unlock check, run on targets
        "${../../restart-needed/restart-needed.sh}"
        "${../../restart-needed/can-auto-unlock.sh}"
        # infra-space's agent jobs: som's detached reboot waits for them
        (lib.concatStringsSep "," agentJobs)
        # store verification of the new closure, run on targets (part 7)
        "${../../self-heal/verify-closure.sh}"
        repo
        remote
        hostSuffix
        holder
        clan
      ]
      (builtins.readFile ./auto-deploy.sh);
}
