/*
  A run of a job in this guest whose start was asked for but which never
  began: noticed, and made up for once. Shared by every ./agent-job.nix job
  and by ./decisions.nix (./agent-job-lost.sh says how a start gets lost).

  `import ./agent-job-lost.nix { inherit config lib pkgs; } { name = ...; }`:

    name      the unit (and timer) the runs belong to
    logDir    the job's directory; holds .started and .requested
    checkout  a path the unit's own condition wants; nothing counts as lost
              before it exists
    marker    a file that says a run was cut off and goes on at the next
              start (./agent-job.nix, Restarts)
    why       what the brief's line says of the run
    soon      the timer fires again within this many seconds: that run is
              the catch-up
    unfinished  a script, run when a run ended ($EXIT_STATUS as in
              ExecStopPost=): exit 0 means that it still counts as not
              begun, so a shutdown that drops its retry (Restart=) loses
              nothing

  returns

    lost         <name>-lost: is a run lost?
    markStarted  the job runs this once its run counts as begun
    stopPost     for ExecStopPost=
    resume       the <name>-resume service

  Who starts such a job from a script, not from its timer, and notes that
  start as done, touches <logDir>/.requested BEFORE `systemctl start`
  (./job-doctor/jobdoctor.py, ./patch-watch/patch_watch.py): touched after
  it, the request could look newer than the run it led to.
*/
{
  config,
  lib,
  pkgs,
}:
{
  name,
  logDir,
  checkout ? "/",
  marker ? null,
  why ? "never started (its start was dropped)",
  soon ? 1200,
  unfinished ? null,
  user ? "infra",
}:
let
  stamp = "/var/lib/systemd/timers/stamp-${name}.timer";
  systemctl = "${config.systemd.package}/bin/systemctl";
in
rec {
  lost = pkgs.writeShellApplication {
    name = "${name}-lost";
    runtimeInputs = [
      pkgs.coreutils
      config.systemd.package
    ];
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text =
      builtins.replaceStrings
        [
          "@stamp@"
          "@logDir@"
          "@name@"
          "@checkout@"
          "@soon@"
        ]
        [
          stamp
          logDir
          name
          checkout
          (toString soon)
        ]
        (builtins.readFile ./agent-job-lost.sh);
  };

  # The run started (or ended): it stands for every start asked for so far,
  # also when the clock was set back since.
  markStarted = pkgs.writeShellScript "${name}-mark-started" ''
    ${pkgs.coreutils}/bin/touch ${logDir}/.started || exit 1
    for asked in ${stamp} ${logDir}/.requested; do
      [ ! "$asked" -nt ${logDir}/.started ] || ${pkgs.coreutils}/bin/touch -r "$asked" ${logDir}/.started || exit 1
    done
  '';

  # stopped by hand, timed out or done: nothing to make up for, unless
  # `unfinished` says so (then `touch <logDir>/.started` gives it up); stopped by a
  # shutdown (container restart, reboot): everything stays as the run left it
  stopPost = pkgs.writeShellScript "${name}-stop-post" ''
    [ "$(${systemctl} is-system-running 2>/dev/null)" != stopping ] || exit 0
    ${lib.optionalString (marker != null) "${pkgs.coreutils}/bin/rm -f ${marker}"}
    ${lib.optionalString (unfinished != null) "! ${unfinished} || exit 0"}
    # (a mark that cannot be written fails the unit: somebody has to look)
    [ ! -d ${logDir} ] || ${markStarted}
  '';

  # At the container's start and at every switch (it is inactive then, so
  # its target starts it): a run the restart or reboot cut off goes on
  # (marker), a start it dropped is made up for, but only once the guest has
  # finished booting. The guest's systemd reports READY to the host when its
  # job queue is empty, and a running oneshot is a queued job, --no-block or
  # not: started during the boot, the run (hours) kept container@infra-space
  # "activating" until its TimeoutStartSec (5 min), which killed the
  # container and the run, three boots in a row (2026-12-25 03:09-03:24).
  # Type=exec, so that this wait is no queued job itself.
  resume = {
    description = "Start ${name} if a restart cut its last run off or dropped its start";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "exec";
      ExecStart = pkgs.writeShellScript "${name}-resume" ''
        # non-zero when some unit failed (degraded): booted all the same
        # (a wait that itself failed starts the run early, better than never)
        ${systemctl} is-system-running --wait || true
        # the job's own timer may have run it meanwhile
        if ${if marker == null then "true" else "[ ! -e ${marker} ]"}; then
          as() { ${pkgs.util-linux}/bin/setpriv --reuid ${user} --regid ${user} --init-groups "$@"; }
          asked=$(as ${lib.getExe lost}) || exit 0
          ${systemctl} start --no-block ${name}.service
          at=$(TZDIR=${pkgs.tzdata}/share/zoneinfo TZ=Asia/Bangkok ${pkgs.coreutils}/bin/date -d "@$asked" '+%F %H:%M')
          echo "${name}: the run due $at ${why}; started now"
          as ${pkgs.coreutils}/bin/timeout 60 /run/current-system/sw/bin/decision --by ${name} notice --source ${name} \
            "${name}: the run due $at ${why}; started now" ||
            echo "${name}: the brief's notice failed" >&2
          exit 0
        fi
        exec ${systemctl} start --no-block ${name}.service
      '';
    };
  };
}
