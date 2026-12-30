/*
  Borg backups that survive restarts: every borgbackup job of a machine
  (services.borgbackup.jobs) and every repo it serves
  (services.borgbackup.repos) resume after an interruption, so no deploy,
  reboot or network loss ever has to wait for a backup. Imported on every
  machine by ../common.nix; does nothing where no job or repo exists.

  Why: a reboot of som (2026-12-12/13) or of nas (2026-12-17/18) cut off
  som's nightly run, and nothing ran it again until the next night (its
  timer had already fired), so the deploy tools waited up to 3 h for
  running backups instead. That wait is gone
  (infra-space/auto-deploy/auto-deploy.sh); this module replaces it.

  Client side, per job <j> (unit borgbackup-job-<j>):
  - A run leaves /var/lib/borgbackup-resume/<j> behind (written first in
    ExecStartPre, removed by ExecStopPost only on success). Whatever ends
    the run early (reboot, a stop by chores-on-ac or bandwidth-saver, the
    target rebooting, network loss, an error) keeps it.
  - borgbackup-resume-<j>.timer (OnBootSec, then every pollSec) starts
    borgbackup-resume-<j>.service, which re-starts the job while a marker
    exists: at once after a reboot (a new boot id), otherwise after
    retryBaseSec, doubling per attempt up to retryMaxSec; at most
    maxAttempts resumes per marker, and none more than giveUpSec after the
    run was cut off (the next calendar run starts afresh; a run may itself
    have taken days until then). Never while the job
    runs (systemd runs a unit once; the check also keeps the attempt
    count honest) and never while the job's own timer is stopped (the
    laptops' chores-on-ac / bandwidth-saver gates: deferred, not
    dropped). Quiet (LogLevelMax=notice) unless it acts.
  - Persistent=true on every job timer (missed calendar runs catch up at
    boot); the clan borgbackup service sets it already, the default here
    covers any other job.
  - On a stop, ExecStop sends SIGINT to the borg process only: it commits
    a checkpoint archive first (borg's Ctrl-C path, over its still-open
    ssh link), so the resumed run re-sends nothing already stored.
    Network loss: borg's own checkpoints (every 30 min) and its chunk
    cache. TimeoutStopSec 3 min (the clan service sets infinity, which
    could hold a shutdown forever).
    After such a stop the job's script ends by SIGTERM instead of borg's
    exit status 2: a clean end for systemd (no failed unit, no alert), and
    still a cut run for the marker.
  - restartIfChanged = false: a switch leaves a running backup alone; the
    new unit takes effect at the next run.
  - ssh keepalive (ServerAliveInterval 15 x4) on job machines: a dead
    link to the repo ends the run within a minute, so it can resume.
  - --lock-wait 600 (default extraArgs): a run waits for a repo lock
    still held by a dying server process of the previous connection. It
    lands in the borg-job-<j> wrapper too: a command run by hand during a
    backup waits up to 10 min for the lock.
  - Stale locks in the job user's borg cache (lock.exclusive and
    lock.roster in ~/.cache/borg/<repo id>, or below the job's
    BORG_BASE_DIR) are removed at the start of a run, only while no borg
    process of that user uses the same cache. borg breaks a lock itself only if its host id
    (fqdn@MAC, the fqdn from DNS) matches and the pid is dead; after a
    reboot the pid may be reused or the fqdn resolve differently, and the
    job would then fail on every retry.
  - A client cache a power cut left damaged (its config empty or cut
    short, or the last run failed on a cache integrity error) is dropped
    at the next start; borg rebuilds it from the repo. Seen in the VM
    test: after a crash every resume failed with "does not look like a
    Borg cache".

  Server side, per repo (services.borgbackup.repos, nas):
  - sshd ClientAliveInterval 15 x4 for the repo users: the `borg serve`
    of a client that vanished (client reboot, network loss) ends within a
    minute and frees the repo lock, instead of after the kernel's 2 h TCP
    keepalive.
  - borgbackup-lock-sweep.timer (boot + every sweepSec): a repo lock
    (lock.exclusive, lock.roster) is broken only when none of the pids it
    names is alive and borg (any user: a repair root runs by hand keeps
    its lock) or a process of the repo's user working inside that repo
    (`borg serve` runs as `cd <repo> && borg serve`): ./lock-sweep.sh.
    A repo that is not there (an encrypted dataset still locked) is
    skipped; the sweep never creates anything.
  The reboot of a TARGET while a client pushes: the client's run fails
  (broken pipe), keeps its marker and is resumed by the client after
  retryBaseSec; the server's stale lock from the cut connection is broken
  by borg (dead pid) or by the sweep.

  VM test: ./test.nix (check `borgbackup-resume`).
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.borgbackupResume;
  jobs = config.services.borgbackup.jobs;
  repos = config.services.borgbackup.repos;
  stateDir = "/var/lib/borgbackup-resume";
  systemctl = "${config.systemd.package}/bin/systemctl";
  # the python process of a running borg: .../borgbackup-<v>/bin/.borg-wrapped
  borgProc = "borgbackup-[^ ]*/bin/[.]borg-wrapped";

  tools = lib.makeBinPath [
    pkgs.coreutils
    pkgs.gnugrep
    pkgs.gnused
    pkgs.procps
    pkgs.findutils
    config.systemd.package
  ];

  # ExecStartPre (root): marker, then the cache-lock sweep.
  startScript =
    name: job:
    pkgs.writeShellScript "borgbackup-resume-${name}-start" ''
      export PATH=${tools}
      m=${stateDir}/${name}
      now=$(date +%s)
      boot=$(cat /proc/sys/kernel/random/boot_id)
      # started by borgbackup-resume-${name} (it adds resume=1): the same
      # run goes on, its count stays; any other start (calendar, by hand)
      # is a new run
      dropcache=
      ! grep -q '^dropcache=1$' "$m" 2>/dev/null || dropcache=1
      last=$(sed -n 's/^last=//p' "$m" 2>/dev/null)
      case $last in "" | *[!0-9]*) last=0 ;; esac
      # resume=1 is honoured only right after the resume check set it (its
      # start job may have been dropped, e.g. the chores target stopped)
      if grep -q '^resume=1$' "$m" 2>/dev/null && [ $((now - last)) -le 600 ]; then
        grep -v '^resume=\|^dropcache=' "$m" > "$m.tmp" || true
      else
        printf 'since=%s\nattempts=0\nlast=%s\nboot=%s\n' "$now" "$now" "$boot" > "$m.tmp"
      fi
      mv "$m.tmp" "$m"
      base=${lib.escapeShellArg (job.environment.BORG_BASE_DIR or "")}
      cache=''${base:-${lib.escapeShellArg config.users.users.${job.user}.home}}/.cache/borg
      # a borg process of the user on the same cache
      in_use() {
        local p
        for p in $(pgrep -u ${lib.escapeShellArg job.user} -f '${borgProc}'); do
          [ "$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^BORG_BASE_DIR=//p')" != "$base" ] || return 0
        done
        return 1
      }
      if [ -d "$cache" ]; then
        if in_use; then
          echo "borgbackup-resume: a borg process of ${job.user} runs; its cache locks stay"
        else
          for l in "$cache"/*/lock.exclusive "$cache"/*/lock.roster; do
            [ -e "$l" ] || continue
            echo "borgbackup-resume: no borg process of ${job.user}: removing stale cache lock $l"
            rm -rf -- "$l"
          done
          # a cache a power cut left broken fails every run the same way:
          # borg rebuilds it from the repo (slower, never wrong)
          for c in "$cache"/*; do
            [ -d "$c" ] && [ ! -L "$c" ] && [ -e "$c/README" ] || continue
            why=
            [ -z "$dropcache" ] || why="the last run failed on its integrity"
            grep -q '^\[cache\]' "$c/config" 2>/dev/null && grep -q '^version = 1$' "$c/config" || why="its config is broken"
            if [ -n "$why" ]; then
              echo "borgbackup-resume: dropping the client cache $c ($why); borg rebuilds it"
              rm -rf -- "$c"
            fi
          done
        fi
      fi
    '';

  # ExecStop (root): a stop (reboot, chores gate, by hand) sends SIGINT to
  # the borg processes only, so borg commits a checkpoint archive over its
  # still-open ssh link (borg's ssh child ignores SIGINT, but a KillSignal
  # would reach every process of the cgroup, ssh too). Bounded; then
  # systemd's SIGTERM ends the rest. Also runs after a normal exit: then
  # no borg is left and it returns at once.
  stopBorg =
    name:
    pkgs.writeShellScript "borgbackup-resume-${name}-checkpoint" ''
      export PATH=${tools}
      cg=$(systemctl show -P ControlGroup borgbackup-job-${name}.service)
      [ -n "$cg" ] && [ -r "/sys/fs/cgroup$cg/cgroup.procs" ] || exit 0
      borgs() {
        local p
        for p in $(cat "/sys/fs/cgroup$cg/cgroup.procs" 2>/dev/null); do
          tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | grep -q '${borgProc}' && echo "$p"
        done
      }
      pids=$(borgs)
      [ -n "$pids" ] || exit 0
      echo "borgbackup-resume: stopping: SIGINT to borg ($pids) for a checkpoint"
      for p in $pids; do [ "''${p:-0}" -gt 1 ] && kill -INT "$p" 2>/dev/null; done
      for _ in $(seq 100); do
        [ -n "$(borgs)" ] || exit 0
        sleep 1
      done
      echo "borgbackup-resume: borg still runs after 100 s; systemd ends it"
    '';

  # ExecStopPost (root): only a run whose main process exited 0 clears the
  # marker. Not SERVICE_RESULT alone: a stop (reboot, switch, chores gate)
  # kills the script by SIGINT/SIGTERM, which systemd counts as a clean
  # exit, so the result reads "success" for a cut-off run.
  stopScript =
    name:
    pkgs.writeShellScript "borgbackup-resume-${name}-stop" ''
      if [ "$SERVICE_RESULT" = success ] && [ "$EXIT_CODE" = exited ] && [ "$EXIT_STATUS" = 0 ]; then
        ${pkgs.coreutils}/bin/rm -f ${stateDir}/${name}
      else
        # the backoff counts from the end of the cut run
        m=${stateDir}/${name}
        if [ -e "$m" ]; then
          ${pkgs.gnused}/bin/sed -i "s/^last=.*/last=$(${pkgs.coreutils}/bin/date +%s)/" "$m"
          # failed on a damaged client cache (a power cut mid-write): the
          # next run starts without it
          if [ -n "''${INVOCATION_ID:-}" ] && ${config.systemd.package}/bin/journalctl -q -o cat _SYSTEMD_INVOCATION_ID="$INVOCATION_ID" 2>/dev/null |
            ${pkgs.gnugrep}/bin/grep -q 'look like a Borg cache\|unexpected cache version\|integrity check: [^ ]*/[.]cache/borg/'; then
            echo dropcache=1 >> "$m"
          fi
        fi
        echo "borgbackup-resume: run ended early ($SERVICE_RESULT, $EXIT_CODE $EXIT_STATUS): borgbackup-resume-${name} starts it again"
      fi
    '';

  resumeScript =
    name:
    pkgs.writeShellScript "borgbackup-resume-${name}" ''
      export PATH=${tools}
      m=${stateDir}/${name}
      job=borgbackup-job-${name}
      # journald level 5 (notice) passes LogLevelMax; plain output is
      # dropped, so a check that finds nothing to do stays silent
      say() { echo "<5>$*"; }
      [ -e "$m" ] || exit 0
      if ! systemctl cat "$job.service" >/dev/null 2>&1; then
        say "$job.service no longer exists: marker removed"; rm -f "$m"; exit 0
      fi
      case $(systemctl show -P ActiveState "$job.service") in
        active | activating | deactivating | reloading) exit 0 ;;
      esac
      # the job's timer stopped (chores-on-ac off AC, bandwidth-saver on):
      # deferred until it runs again
      ${lib.optionalString (jobs.${name}.startAt != [ ]) ''
        systemctl is-active --quiet "$job.timer" || exit 0
      ''}
      get() { sed -n "s/^$1=//p" "$m"; }
      since=$(get since) attempts=$(get attempts) last=$(get last) mboot=$(get boot)
      grep -q '^gaveup=' "$m" && exit 0
      now=$(date +%s)
      boot=$(cat /proc/sys/kernel/random/boot_id)
      num() { case $1 in "" | *[!0-9]*) echo "$now" ;; *) echo "$1" ;; esac; }
      since=$(num "$since") attempts=$(num "$attempts") last=$(num "$last")
      [ "$attempts" -le 1000 ] || attempts=0
      if [ "$attempts" -ge ${toString cfg.maxAttempts} ] || [ $((now - last)) -gt ${toString cfg.giveUpSec} ]; then
        say "$job: not resumed again ($attempts resumes since $(date -d "@$since" '+%F %T')); the next scheduled run starts afresh"
        echo "gaveup=$now" >> "$m"
        exit 0
      fi
      if [ "$mboot" = "$boot" ]; then
        delay=${toString cfg.retryBaseSec} i=0
        while [ "$i" -lt "$attempts" ] && [ "$delay" -lt ${toString cfg.retryMaxSec} ]; do
          delay=$((delay * 2)) i=$((i + 1))
        done
        [ "$delay" -le ${toString cfg.retryMaxSec} ] || delay=${toString cfg.retryMaxSec}
        [ $((now - last)) -ge "$delay" ] || exit 0
        why="retry after ''${delay}s"
      else
        why="interrupted by a reboot"
      fi
      attempts=$((attempts + 1))
      printf 'since=%s\nattempts=%s\nlast=%s\nboot=%s\nresume=1\n' "$since" "$attempts" "$now" "$boot" > "$m.tmp"
      mv "$m.tmp" "$m"
      say "$job: resuming the run started $(date -d "@$since" '+%F %T') ($why, resume $attempts/${toString cfg.maxAttempts})"
      systemctl start --no-block "$job.service"
    '';

  # One pass over every served repo (./lock-sweep.sh).
  sweep = pkgs.writeShellScript "borgbackup-lock-sweep" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.jq ]}
    exec ${pkgs.bash}/bin/bash ${./lock-sweep.sh} ${
      lib.escapeShellArgs (lib.concatMap (r: [ r.user r.path ]) (lib.attrValues repos))
    }
  '';
  repoUsers = lib.unique (lib.mapAttrsToList (_: r: r.user) repos);
in
{
  options.hyper.borgbackupResume = {
    bootDelaySec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds after boot before an interrupted backup is resumed (network and mesh up).";
    };
    pollSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "How often the resume check runs while the machine is up.";
    };
    retryBaseSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Wait before the first resume within one boot; doubled per further attempt.";
    };
    retryMaxSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7200;
      description = "Longest wait between two resumes.";
    };
    maxAttempts = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "Resumes per interrupted run; then the next scheduled run starts afresh.";
    };
    giveUpSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 72000;
      description = "No resume for a run cut off longer ago than this (20 h: the next nightly run is near); after a power cut its start counts.";
    };
    sweepSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "How often a borg server breaks repo locks no process holds.";
    };
  };

  # Defaults every job gets (a job's own setting wins).
  options.services.borgbackup.jobs = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          config = {
            persistentTimer = lib.mkDefault true;
            extraArgs = lib.mkDefault "--lock-wait 600";
            # runs in the script's EXIT trap; "deactivating" = being stopped,
            # as this is still the main process
            postHook = lib.mkAfter ''
              if [ "$exitStatus" != 0 ] &&
                [ "$(${systemctl} show -P ActiveState borgbackup-job-${name}.service)" = deactivating ]; then
                trap - EXIT
                kill -TERM $$
              fi
            '';
          };
        }
      )
    );
  };

  config = lib.mkMerge [
    (lib.mkIf (jobs != { }) {
      # a dead link to the repo (target crashed, network gone) ends the
      # run within a minute instead of the kernel's TCP timeout, so it can
      # be resumed. som and amy have the same values from ../ssh.nix
      # already (ssh_config takes the first); this covers any other job
      # machine
      programs.ssh.extraConfig = lib.mkAfter ''
        Host *
          ServerAliveInterval 15
          ServerAliveCountMax 4
      '';
      systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root - -" ];
      systemd.services = lib.mkMerge (
        lib.mapAttrsToList (name: job: {
          "borgbackup-job-${name}" = {
            restartIfChanged = false;
            # stopped before the network at shutdown, so a cut run can
            # still commit its checkpoint to a remote repo
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            serviceConfig = {
              ExecStartPre = lib.mkBefore [ "+${startScript name job}" ];
              ExecStop = [ "+${stopBorg name}" ];
              ExecStopPost = [ "+${stopScript name}" ];
              TimeoutStopSec = lib.mkForce "3min";
            };
          };
          "borgbackup-resume-${name}" = {
            description = "Resume borgbackup-job-${name} after an interruption";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = resumeScript name;
              LogLevelMax = "notice";
              SyslogLevelPrefix = true;
            };
          };
        }) jobs
      );
      systemd.timers = lib.mapAttrs' (
        name: _:
        lib.nameValuePair "borgbackup-resume-${name}" {
          description = "Resume borgbackup-job-${name} after an interruption";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = cfg.bootDelaySec;
            # also when the timer starts later (the first switch to it)
            OnActiveSec = cfg.pollSec;
            OnUnitInactiveSec = cfg.pollSec;
            AccuracySec = "30s";
          };
        }
      ) jobs;
    })
    (lib.mkIf (repos != { }) {
      services.openssh.extraConfig = lib.mkAfter ''
        Match User ${lib.concatStringsSep "," repoUsers}
          ClientAliveInterval 15
          ClientAliveCountMax 4
        Match all
      '';
      systemd.services.borgbackup-lock-sweep = {
        description = "Break borg repo locks no process holds";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = sweep;
          LogLevelMax = "notice";
          SyslogLevelPrefix = true;
        };
      };
      systemd.timers.borgbackup-lock-sweep = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = cfg.sweepSec;
          OnActiveSec = cfg.sweepSec;
          OnUnitInactiveSec = cfg.sweepSec;
          AccuracySec = "30s";
        };
      };
    })
  ];
}
