# A service that runs whenever a path changes, also when that happens while
# it is running: the service, its path unit, a second look `<name>-again`,
# and a timer (about hourly).
#
# Why PathChanged= alone is not enough: a path unit drops its inotify watch
# while the service it starts is active, and does not look at what happened
# meanwhile when it watches again (systemd, src/core/path.c). A change
# between the service's last look and its end was lost until the next one.
# So:
#   - every run of the service, failed or not, is followed by <name>-again,
#     which does the same work. systemd sets the watch up again before it
#     starts that unit, and the path unit does not wait for it: what comes
#     after its look triggers the service as usual.
#   - the service also runs at boot, on every NixOS switch (a target that
#     is started again starts what it wants and is not active) and when the
#     path unit is started: nothing watches just before.
#   - a timer runs it about hourly, for the one gap nothing announces: a
#     daemon-reload outside a switch rebuilds the watch, and a change in
#     those milliseconds goes unseen.
# <name>-again is started by the service's end alone and the service waits
# for it, so the two never overlap. A start of -again while it is active
# would only join that run.
#
# The service must be a oneshot without RemainAfterExit, cheap, and
# idempotent: a run with nothing to do must not change the watched path, or
# it triggers itself for ever. Not needed for the conditions systemd checks
# again by itself (PathExists=, PathExistsGlob=, DirectoryNotEmpty=).
#
# { name, paths, service, description?, wantedBy? } -> { services, paths,
# timers } for systemd.<the same>; wantedBy is the path unit's.
{ lib }:
{
  name,
  paths,
  service,
  description ? "Watch for ${name}",
  wantedBy ? [ "paths.target" ],
}:
let
  again = "${name}-again";
  # A start limit would drop changes, and fail the path unit with it.
  # Without a timeout (a oneshot's default) a hung run would end the
  # watching unnoticed, and hold up the boot and every switch.
  base = service // {
    serviceConfig = {
      TimeoutStartSec = "5min";
    }
    // service.serviceConfig;
    unitConfig = (service.unitConfig or { }) // {
      StartLimitIntervalSec = 0;
    };
  };
in
{
  services = {
    ${name} = base // {
      # Not paths.target: an ordering cycle.
      wantedBy = (service.wantedBy or [ ]) ++ [ "multi-user.target" ];
      after = (service.after or [ ]) ++ [ "${again}.service" ];
      onSuccess = (service.onSuccess or [ ]) ++ [ "${again}.service" ];
      onFailure = (service.onFailure or [ ]) ++ [ "${again}.service" ];
    };
    ${again} = removeAttrs base [ "wantedBy" "onSuccess" "onFailure" ] // {
      description = "${service.description or name} (again, for changes during the last run)";
    };
  };
  paths.${name} = {
    inherit description wantedBy;
    # Path units are ordered before their service by default.
    wants = [ "${name}.service" ];
    pathConfig = {
      PathChanged = paths;
      Unit = "${name}.service";
      # Past the default limit (200 in 2 s) it would stop watching.
      TriggerLimitIntervalSec = 0;
    };
  };
  timers.${name} = {
    description = "${description} (about hourly)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "30min";
    };
  };
}
