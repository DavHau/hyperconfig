/*
  fleet-deploy-guard: two deployers (Hermes' infra agent and Dave's Agave,
  docs/agave.md "Two deployers") deploy the fleet side by side, and neither
  may roll back what the other deployed. Imported by ./../common.nix, so
  every machine but the installer carries it; the rule lives ON the
  machine, whichever tool deploys.

  1. Every deploy tool claims the machine before it writes anything to it
     (`fleet-deploy-guard claim TOPLEVEL REV HOLDER`, ./fleet-deploy-guard.sh):
     REV must be on GitHub's main (a treeless fetch of the public repo, so
     no unpushed tree is ever deployed) and descend from the last revision
     claimed here (high-water mark, /var/lib/fleet-deploy-guard); after a
     force-push of main that dropped it, only main's tip. A lease keeps a
     second deployer off the machine while the first one's vars upload and
     switch run (exit 75: try later). Claimers: auto-deploy (Hermes' nightly
     run and its server reboots), deploy-parallel.sh (Hermes' interactive
     deploys), and Agave's `clan machines update`
     (../spaces/agave-fleet-deploy.nix), which runs the same auto-deploy.
  2. The pre-switch check (system.preSwitchChecks, run by every
     `switch-to-configuration switch|boot|test` of a system built from this
     module on) refuses any system other than the running one unless a
     claim named it and nothing newer was claimed since. So a stale tree, a
     bare `clan machines update` or an older revision never activates, even
     from a tool that skips step 1.
  Escapes, for a person who means it: `fleet-deploy-guard allow TOPLEVEL
  REASON` (one hour), or NIXOS_NO_CHECK=1 (skips every pre-switch check,
  as self-heal's own rollback does). A system built before this module has
  no check of its own: only step 1 stops a deploy of one (the tools never
  deploy anything but main). The first deploy onto a machine whose running
  system predates the guard is allowed (nothing claimed it yet).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.fleetDeployGuard;
  tool = pkgs.writeShellApplication {
    name = "fleet-deploy-guard";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.util-linux
    ];
    # failures are handled case by case
    bashOptions = [ ];
    text = builtins.replaceStrings [ "@remote@" ] [ cfg.remote ] (
      builtins.readFile ./fleet-deploy-guard.sh
    );
  };
in
{
  options.hyper.fleetDeployGuard = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Refuse deploys of anything but a claimed revision of main that is not older than the last one (./default.nix).";
    };
    remote = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/DavHau/hyperconfig.git";
      description = "The repository whose main is the fleet's truth (public: fetched without a key).";
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = tool;
      description = "The fleet-deploy-guard CLI.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ tool ];
    system.preSwitchChecks.fleet-deploy-guard = ''
      ${tool}/bin/fleet-deploy-guard check "$1" "$2"
    '';
    systemd.tmpfiles.rules = [
      "d /var/lib/fleet-deploy-guard 0700 root root -"
      "d /run/fleet-deploy-guard 0700 root root -"
    ];
  };
}
