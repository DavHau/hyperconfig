/*
  Every flake input main locks, in som's store, so that no source host has
  to be up for an evaluation. On 2026-12-28 codeberg answered 504 for hours
  and nothing that needed nix-housing's source could be evaluated.

  nix looks for a locked input by its narHash, in the store and at the
  substituters, before it asks the input's source, whatever kind of source
  that is. som's harmonia serves its store to every machine (ncro,
  ../../clan/nix-cache), so an input that is valid here is enough for all.

  ./flake-inputs/flake-inputs.py, every half hour: reads every flake.lock
  on origin/main, gets what is missing (from a cache, else its source) one by
  one, so that a dead host costs only its own input, and holds each with a
  link in ~/flake-inputs/gcroots, which ../guest-gcroots honours. It
  registers them again every day. An input main no longer locks is let go
  after 7 days. The unit fails, and job-doctor looks, when one could not be
  had for 12 h or the host does not keep it; once a day for the same one.

  Not in any system's closure: that would make each evaluation fetch all
  inputs. Not covered: an input newer than the last run (a bump fetches
  those itself), a machine that reaches neither som nor the source, and what
  a flake fetches during its evaluation without a lock.

  Test: ./flake-inputs/test.nix. A guest module of ./hermes.nix (som only).
*/
{ config, pkgs, ... }:
let
  home = "/home/infra";
in
{
  systemd.services.flake-inputs = {
    description = "Keep main's flake inputs in this host's store";
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "infra-space-secrets.service"
    ];
    unitConfig.ConditionPathExists = "${home}/hyperconfig/.git";
    restartIfChanged = false;
    # nix itself, not the wrapper of ./nix-slots.nix: fetching takes little
    # memory, and a deploy may be waiting for the input
    path = [
      config.nix.package
      pkgs.git
      pkgs.openssh
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "infra";
      Group = "infra";
      WorkingDirectory = home;
      ExecStart = "${pkgs.python3}/bin/python3 -P ${./flake-inputs/flake-inputs.py} ${home}/hyperconfig ${home}/flake-inputs /run/infra-space-gcroots/links.json";
      TimeoutStartSec = "3h";
      MemoryMax = "3G";
      Nice = 10;
    };
  };
  systemd.timers.flake-inputs = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "30min";
    };
  };
}
