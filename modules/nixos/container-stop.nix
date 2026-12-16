# Bounded stops for the nspawn containers, so a reboot of a host with many
# of them (som: ~15) does not wait minutes for one slow guest.
#
# systemd-nspawn turns the unit's SIGTERM into a shutdown of the guest's
# own systemd, which stops the guest's units with THEIR timeouts (asof's
# asofd: 120 s); the host unit's TimeoutStopSec (systemd's default 90 s,
# nixpkgs sets none) is the only bound on the whole guest. On som
# 2026-12-16 the asof slot took 61 s (its daemon kept retrying network
# calls while the host was already going down), and with KillMode=mixed
# the host's SIGKILL after the timeout ends whatever is left of the guest
# (a database then recovers from its WAL; asofd keeps unflushed rows in
# its WAL too). 30 s is enough for a guest that stops cleanly (most took
# 1-7 s that night, thaiger's postgres ~1 s) and for hermes inside a
# container, whose own stop is capped to its
# services.hyperhermes.shutdownStopBudget (20 s) during any guest
# shutdown.
#
# The same bound applies to a deploy that restarts a container: that is a
# guest shutdown too, so hermes inside gets the 20 s budget there (not the
# 90 s drain a host-unit restart gets); its interrupted chat turns
# continue after the start as after any timed-out drain. A guest that
# needs longer sets its own
# `systemd.services."container@<name>".serviceConfig.TimeoutStopSec`
# (this is mkDefault) and says why.
{
  config,
  lib,
  ...
}:
let
  cfg = config.hyper.containerStop;
  # systemd time spans as NixOS writes them: an int (seconds), "<n>",
  # "<n>s", "<n>min" or "<n>min <m>s"; anything else fails with this name.
  seconds =
    v:
    if builtins.isInt v then
      v
    else
      let
        m = builtins.match "([0-9]+)min ?([0-9]+)?s?|([0-9]+)s?" (toString v);
      in
      if m == null then
        throw "container-stop.nix: cannot read TimeoutStopSec \"${toString v}\" (use seconds)"
      else if builtins.elemAt m 2 != null then
        lib.toInt (builtins.elemAt m 2)
      else
        60 * lib.toInt (builtins.elemAt m 0)
        + (if builtins.elemAt m 1 == null then 0 else lib.toInt (builtins.elemAt m 1));
in
{
  options.hyper.containerStop = {
    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds a declarative container's unit (container@<name>) may take to stop before systemd kills what is left of the guest.";
    };
    seconds = lib.mkOption {
      type = lib.types.functionTo lib.types.int;
      default = seconds;
      readOnly = true;
      internal = true;
      description = "Parses a TimeoutStopSec value (for checks).";
    };
  };

  config = lib.mkIf (config.containers != { }) {
    systemd.services = lib.mapAttrs' (
      name: _:
      lib.nameValuePair "container@${name}" {
        serviceConfig.TimeoutStopSec = lib.mkDefault cfg.timeout;
      }
    ) config.containers;

    assertions =
      let
        stop = n: seconds config.systemd.services."container@${n}".serviceConfig.TimeoutStopSec;
        # the guest's hermes (if any) must fit its stop into the container's;
        # a container built from a path (no `config`) is skipped
        guestBudget =
          n:
          let
            r = builtins.tryEval (config.containers.${n}.config.services.hyperhermes.shutdownStopBudget or null);
          in
          if r.success then r.value else null;
      in
      lib.concatLists (
        lib.mapAttrsToList (n: _: [
          {
            assertion = stop n <= 120;
            message = "container@${n}: TimeoutStopSec ${toString (stop n)} s is above 120 s: one guest would hold every reboot of this host (./container-stop.nix).";
          }
          {
            assertion = guestBudget n == null || guestBudget n < stop n;
            message = "container ${n}: its services.hyperhermes.shutdownStopBudget (${toString (guestBudget n)} s) must stay below the container's TimeoutStopSec (${toString (stop n)} s).";
          }
        ]) config.containers
      );
  };
}
