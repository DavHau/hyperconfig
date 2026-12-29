/*
  One unattended agent job of the infra-space agent: a systemd timer and
  oneshot in the guest that start `hermes chat -Q -s <skill>` through the
  agent's shim, with a log per run and a verdict taken from the report's
  last line. The mechanism of the nightly bump (./nixpkgs-bump.nix) and the
  security nights (./security-jobs.nix); its header says why a timer and not
  hermes' cron, and why the unit does not own the run (stopping it kills
  the client only; the turn goes on in the gateway).

  A function, not a module: `import ./agent-job.nix { inherit config
  inputs lib pkgs; } { name = ...; ... }` returns the module fragment (unit, timer).

    name         unit name; also the skill's verdict prefix's default
    skill        the skill preloaded with -s
    description  the unit's
    calendar     OnCalendar, with an explicit time zone (the guest is UTC);
                 null: no timer, another unit starts it (./patch-watch.nix)
    prompt       text of the query (the rule about claims, `claimRule`, is added)
    promptHook   shell run before the query is written; may append lines
                 to "$query" (the bump's CM_PI_BUILD)
    busyCheck    shell run first (after the client lock): exit 0 means an
                 earlier run is still going, and this one starts nothing.
                 It writes a log ending `<verdictTag>: skipped` (put
                 `skipped` in okVerdicts) and exits 0 the first time; skipped again the next run
                 (the earlier one hangs), the unit fails, so the brief and
                 OnFailure= say so. The bump's: an earlier run's turn still
                 in the gateway
    verdictTag   the report's last line is `<verdictTag>: <word>`, maybe
                 followed by a space and a reason
    okVerdicts   words that count as a good run (anything else fails)
    quietVerdicts  good words that mean "nothing to tell Dave": the run's
                 session is archived (hidden from the dashboard's list,
                 still in `hermes sessions list --source oneshot`), so a
                 quiet night sends nothing; the log stays
    waitFor      lock files of other jobs to wait for before starting, so
                 two jobs' builds never overlap; the waiting client holds
                 nothing
    after        units to wait for likewise, from their start to their end
                 (also one whose timer is due within 20 min: missed nights'
                 Persistent= timers fire together at boot), so a job never
                 checks a lock before its holder took it. Waited for in the
                 run's script (./agent-job-wait.sh), never with systemd's
                 After=, which has no deadline
    waitTimeout  how long the run waits for `after` and `waitFor` together.
                 Whatever is busy then: the run starts anyway and the prompt
                 says `BUSY=<unit or lock>...` (the skill then builds nothing
                 heavy)
    startBy      "HH:MM" at +07: the same wait ends then at the latest, and
                 a run started later in the day does not wait at all
    sharedLock   a lock several jobs hold while they run (one of them at a
                 time); waited for up to lockTimeout (waitTimeout) more,
                 else the run fails
    timeout      the run's longest time; TimeoutStartSec is this plus
                 waitTimeout and, with a sharedLock, lockTimeout
    maxTurns     --max-turns
    keepLogs     logs kept
    toolsets     the run's -t, from an allowlist (`allowedToolsets`
                 below: terminal, file, todo, delegation; `no_mcp` is
                 always added): no skills or memory toolset, and no
                 composite one that includes them (hermes-cli and the
                 other bundles), so a run steered by what it reads has no
                 skill or memory tool and no MCP server. Its terminal and
                 file tools can still write files as the infra user (the
                 tools run in the gateway's process, outside this unit):
                 no skill/memory tools, not "cannot persist".
                 Delegated children inherit it. The -s skill is preloaded
                 at session creation and needs no skills toolset
                 (decisions-curate runs the same way, ./decisions.nix)

  Restarts: a run that a container restart or reboot cuts off (a som
  deploy; never held off for a running job, Dave 2026-12-20) is resumed
  when the container is back: the run keeps a marker <logDir>/.running
  while its prompt is out (removed when it ends, or when the unit is
  stopped outside a shutdown), `<name>-resume.service` starts the unit
  once the boot has finished when the marker is there, and the run then continues the cut-off
  session through the follower (./agent-job-interrupted.sh decides which
  session; at most 3 container-level resumes in a row without ten minutes of
  work in between, 20 in all, then it fails) into the same log, holding its shared lock again. Nothing else re-runs it:
  the timer already fired, and the gateway's restart continue leaves
  unattended turns alone.

  A start that was still queued when the container stopped is gone
  without a trace, although the timer counts it as done. The run touches
  <logDir>/.started when it starts and when it ends; a timer stamp newer
  than that is a lost run (./agent-job-lost.sh). `<name>-resume.service`
  looks at every boot and every switch, starts it once and leaves a line
  for the brief; ./job-doctor.nix's scan reports one that is still lost.

  Failures: the unit fails (journal, `systemctl --failed` in the guest;
  a stale recurring task once ../recurring-tasks/registry.nix lists it,
  read from som's host), OnFailure= files `decision notice "<name> failed, see <log>"`
  for the 09:00 brief (and ./job-doctor.nix adds its debounced trigger,
  which has the agent repair it), and the job registers itself in
  `infraSpace.agentJobs` (log dir, verdict tag, ok verdicts), from which
  the brief also reports a failed or crashed last run (./decisions.nix).

  The log is <logDir>/<UTC date>T<HHMM>Z.log (umask 077); the verdict
  helper `<name>-verdict <log>` prints the last non-empty line (hermes'
  trailing `session_id:` aside) and exits 0 for an ok verdict.
*/
{
  config,
  lib,
  pkgs,
  inputs,
}:
{
  name,
  skill ? name,
  description,
  calendar,
  prompt,
  promptHook ? "",
  busyCheck ? null,
  verdictTag,
  okVerdicts,
  quietVerdicts ? [ ],
  waitFor ? [ ],
  sharedLock ? null,
  after ? [ ],
  waitTimeout ? 4 * 3600,
  startBy ? null,
  lockTimeout ? waitTimeout,
  timeout ? "16h",
  maxTurns ? 3000,
  keepLogs ? 60,
  # appended to the follower's continue message (./agent-job-follow.sh)
  resumeNote ? "",
  user ? "infra",
  toolsets ? [
    "terminal"
    "file"
    "todo"
    "delegation"
  ],
}:
let
  home = "/home/${user}";
  checkout = "${home}/hyperconfig";
  logDir = "${home}/${name}";
  promptFile = pkgs.writeText "${name}-prompt" (prompt + claimRule);
  # Every job gets it, so that no skill can miss it: on 2026-12-29 the
  # nightly deploy and the interactive session repaired one unit side by side
  # for two hours, and one of the two repairs conflicted with the other.
  claimRule = ''

    Before you repair a fault (you or a subagent, before the first edit,
    restart or workspace), claim it. Other sessions repair things too:
      P=/var/lib/hermes/infra/home/skills/infra-space/fleet-change-delegation/scripts/promise.py
      python3 $P claim --what "<fault>" --on <unit> --on <file you will change> --notes <your notes or log>
    Name the unit AND every file you will really change (one --on each),
    never a directory that others work in too, such as
    hyperhermes/modules/core/patches: that blocks everybody's work there.
    More files later: claim those as well. Read the other live claims it
    prints.
    Exit 3 (TAKEN): a live session is at it. Don't repair it and don't wait
    for it: put it into your report ("<unit>: being repaired by <who>") and
    go on with the rest of your work. Only an outage that harms people or
    machines right now is repaired all the same: add --urgent "<why>", which
    tells the other side. A claim ends when your session does or after 6 h;
    claim again if you need longer, and `python3 $P unclaim <id>` once the
    repair is landed or given up. Give the id to subagents that work on it.
    Any other failure of the command: go on without it and say so.
  '';
  tz = "TZDIR=${pkgs.tzdata}/share/zoneinfo TZ=Asia/Bangkok";
  # An allowlist, not a denylist: a composite toolset (hermes-cli,
  # hermes-cron, ...) includes skills and memory under another name.
  allowedToolsets = [
    "terminal"
    "file"
    "todo"
    "delegation"
  ];
  notAllowed = lib.subtractLists allowedToolsets toolsets;
  # no_mcp: hermes' sentinel that drops every configured MCP server
  # from the session (hermes_cli/tools_config.py _merge_mcp_servers)
  runToolsets = toolsets ++ [ "no_mcp" ];

  # OnFailure=: one line for the next morning brief, with the newest log
  failedNotice = pkgs.writeShellScript "${name}-failed-notice" ''
    log=$(ls -1t ${logDir}/*.log 2>/dev/null | head -n 1)
    /run/current-system/sw/bin/decision --by ${name} notice --source ${name} \
      "${name} failed on $(${tz} date '+%F %H:%M'), see ''${log:-${logDir}} in infra-space"
  '';

  # `<tag>: <word>`, alone or followed by a space and a reason: the
  # skills' reports add one ("CVE-WATCH: acted (Firefox ... left
  # unpatched)", 2026-12-16), and that good run was judged failed.
  verdictCase =
    words:
    lib.concatMapStringsSep " | " (
      v: "${lib.escapeShellArg "${verdictTag}: ${v}"} | ${lib.escapeShellArg "${verdictTag}: ${v} "}*"
    ) words;

  verdict = pkgs.writeShellApplication {
    name = "${name}-verdict";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      [ $# = 1 ] || { echo "usage: ${name}-verdict <log>" >&2; exit 2; }
      last=$(grep -v -e '^[[:space:]]*$' -e '^session_id: [^ ]*$' "$1" | tail -n 1 || true)
      echo "''${last:-none}"
      case "$last" in
        ${verdictCase okVerdicts}) exit 0 ;;
      esac
      exit 1
    '';
  };

  # The client is only a viewer of the turn (see ./nixpkgs-bump.nix's
  # header): it ends with "Gateway disconnected; turn outcome is unknown"
  # when the gateway drops its websocket (keepalive ping timeout under
  # load) or restarts, while the turn goes on, or is cut off by the
  # restart and never re-run. Then the unit follows the session itself
  # (./agent-job-follow.sh): it waits for the turn in the agent's
  # state.db, takes the report from the session, or resumes the session
  # (`hermes chat --resume`) when the turn was cut off. The unit stays
  # active all the while (its locks held).
  follow = pkgs.writeShellApplication {
    name = "${name}-follow";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.sqlite
      config.systemd.package
    ];
    # No errexit: a failed resume or discard must not end the follower
    # (it retries). The script's SQL holds the (validated) session id in
    # single quotes.
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text =
      builtins.replaceStrings
        [
          "@hermesHome@"
          "@gatewayUnit@"
          "@maxResumes@"
          "@maxPlanned@"
          "@maxQuick@"
          "@backoff@"
          "@pollSec@"
          "@maxDbErrors@"
          "@verdict@"
          "@name@"
          "@skill@"
          "@verdictTag@"
          "@resumeNote@"
        ]
        [
          (inputs.hyperhermes.lib.lockedHermesHome user)
          "hermes-agent-${user}.service"
          "3"
          "20"
          "4"
          "30 60 120 300 300 300"
          "30"
          "20"
          (lib.getExe verdict)
          name
          skill
          verdictTag
          resumeNote
        ]
        (builtins.readFile ./agent-job-follow.sh);
  };

  quietCase = verdictCase quietVerdicts;

  marker = "${logDir}/.running";
  stamp = "/var/lib/systemd/timers/stamp-${name}.timer";
  # The run started (or ended): it stands for every time the timer fired so
  # far, also when the clock was set back since.
  markStarted = pkgs.writeShellScript "${name}-mark-started" ''
    ${pkgs.coreutils}/bin/touch ${logDir}/.started
    [ ! ${stamp} -nt ${logDir}/.started ] || ${pkgs.coreutils}/bin/touch -r ${stamp} ${logDir}/.started
  '';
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
        ]
        [
          stamp
          logDir
          name
          checkout
        ]
        (builtins.readFile ./agent-job-lost.sh);
  };
  interrupted = pkgs.writeShellApplication {
    name = "${name}-interrupted";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.sqlite
    ];
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text =
      builtins.replaceStrings
        [
          "@logDir@"
          "@stateDb@"
          "@name@"
          "@maxResumes@"
          "@maxTotal@"
          "@window@"
        ]
        [
          logDir
          "${inputs.hyperhermes.lib.lockedHermesHome user}/state.db"
          name
          "3"
          "20"
          # a marker older than the unit's longest run is stale
          "86400"
        ]
        (builtins.readFile ./agent-job-interrupted.sh);
  };

  wait = pkgs.writeShellApplication {
    name = "${name}-wait";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux # flock
      config.systemd.package
    ];
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text = builtins.replaceStrings [ "@name@" ] [ name ] (builtins.readFile ./agent-job-wait.sh);
  };

  run = pkgs.writeShellScript name ''
    set -uo pipefail
    umask 077
    mkdir -p ${logDir}
    # One client at a time, also when started by hand during a run.
    exec 9>${logDir}/.lock
    if ! flock -n 9; then
      echo "${name}: another run holds ${logDir}/.lock" >&2
      exit 1
    fi
    # A run a container restart or reboot cut off (header, Restarts):
    # continue its session into its own log, nothing else first.
    resume=$(${lib.getExe interrupted})
    irc=$?
    # A run cut off while it still waits (locks, the `after` units): its
    # marker names no session yet, so the start at boot is a fresh run.
    # Every exit before the prompt goes out removes it again.
    if [ "$irc" = 1 ]; then
      printf 'start=%s\nlog=%s\nresumes=0\n' "$(date +%s)" "${logDir}/waiting.log" >${marker}.tmp && mv ${marker}.tmp ${marker}
    fi
    # It started (header, Restarts). Only after the marker: a run cut off
    # in between is started again by either of the two.
    ${markStarted}
    case $irc in
      0) ;;
      1) resume= ;;
      *) echo "${name}: the interrupted run is not resumed (above); failed" >&2; rm -f ${marker}; exit 1 ;;
    esac
    if [ -n "$resume" ]; then
      read -r sid log rstart <<<"$resume"
      ${lib.optionalString (sharedLock != null) ''
        exec 8>${sharedLock}
        if ! flock -w ${toString lockTimeout} 8; then
          echo "${name}: ${sharedLock} still held after ${toString lockTimeout}s, not resuming" >&2
          rm -f ${marker}
          exit 1
        fi
      ''}
      start=$(date -u -d "@$rstart" +%FT%H:%M:%S)
      echo "${name}: resuming session $sid, cut off by a container restart or reboot (report in $log)" | tee -a "$log" >&2
      FOLLOW_GATEWAY_INVOCATION= ${lib.getExe follow} "$sid" "$log"
      last=$(${lib.getExe verdict} "$log")
      ok=$?
      rc=resumed
    else
    ${lib.optionalString (busyCheck != null) ''
      if why=$(${pkgs.writeShellScript "${name}-busy" busyCheck}); then
        echo "${name}: an earlier run is still going ($why): not starting" >&2
        prev=$(ls -1t ${logDir}/*.log 2>/dev/null | head -n 1)
        printf '%s\n%s\n' "an earlier run is still going: $why" "${verdictTag}: skipped" >${logDir}/$(date -u +%FT%H%MZ).log
        if [ -n "$prev" ] && grep -qx '${verdictTag}: skipped' "$prev"; then
          echo "${name}: skipped twice in a row: the earlier run looks stuck" >&2
          rm -f ${marker}
          exit 1
        fi
        rm -f ${marker}
        exit 0
      fi
    ''}
    deadline=$(( $(date +%s) + ${toString waitTimeout} ))
    ${lib.optionalString (startBy != null) ''
      by=$(${tz} date -d ${lib.escapeShellArg startBy} +%s)
      [ "$by" -ge "$deadline" ] || deadline=$by
    ''}
    busy=$(${lib.getExe wait} "$deadline" ${lib.escapeShellArg (toString after)} ${lib.escapeShellArg (toString waitFor)})
    ${lib.optionalString (sharedLock != null) ''
      exec 8>${sharedLock}
      if ! flock -w ${toString lockTimeout} 8; then
        echo "${name}: ${sharedLock} still held after ${toString lockTimeout}s, not starting" >&2
        rm -f ${marker}
        exit 1
      fi
    ''}
    start=$(date -u +%FT%H:%M:%S)
    log=${logDir}/$(date -u +%FT%H%MZ).log
    echo "${name}: report in $log"
    # Logs of the last ${toString keepLogs} runs (before this one's).
    ls -1t ${logDir}/*.log 2>/dev/null | tail -n +${toString (keepLogs + 1)} | xargs -r rm -f
    query=${logDir}/last-prompt
    cat ${promptFile} >"$query"
    echo "LOCAL_DATE=$(${tz} date +%F) WEEKDAY=$(${tz} date +%u) LOG=$log" >>"$query"
    [ -z "$busy" ] || echo "BUSY=$busy" >>"$query"
    ${promptHook}
    # The agent's shim (core's agents.nix): HERMES_HOME and the gateway's
    # environment, as in Dave's sessions. --in is the job's own directory:
    # the session's cwd, by which the quiet-run archive below finds it.
    # Exit 75 (EX_TEMPFAIL, hyperhermes' hermes-restart-durability-v1
    # patch): the gateway dropped the turn (restart, lost connection), no
    # model failure. With a session_id in the log the follower below
    # takes over; without one the gateway never admitted the prompt, so
    # the run is started again once the gateway is back (nothing ran).
    # The gateway instance the prompt went to: the follower waits for the
    # gateway's own restart continue only when it restarted since.
    gateway_invocation=$(systemctl show -p InvocationID --value hermes-agent-${user}.service 2>/dev/null || true)
    # The marker (header, Restarts): written before the prompt goes out
    printf 'start=%s\nlog=%s\nresumes=0\n' "$(date +%s)" "$log" >${marker}.tmp && mv ${marker}.tmp ${marker}
    for attempt in 1 2 3; do
      /run/current-system/sw/bin/hermes chat -Q -s ${skill} -t ${lib.concatStringsSep "," runToolsets} \
        --max-turns ${toString maxTurns} --in ${logDir} --query-file "$query" 2>&1 | tee -a "$log"
      rc=''${PIPESTATUS[0]}
      [ "$rc" = 75 ] && ! grep -q '^session_id: ' "$log" && [ "$attempt" -lt 3 ] || break
      echo "${name}: the gateway dropped the prompt before taking it (exit 75); retrying ($attempt/3)" | tee -a "$log" >&2
      for _ in $(seq 600); do
        systemctl is-active -q hermes-agent-${user}.service && break
        sleep 1
      done
      sleep 1
    done
    last=$(${lib.getExe verdict} "$log")
    ok=$?
    # No report at all: the client lost the turn (see `follow` above), or
    # the turn was cut off. Wait for the session, resume it if it was cut
    # off, and judge the report it ends with. A report with any verdict
    # is the run's verdict as it stands.
    if [ "$ok" != 0 ] || [ "$rc" != 0 ]; then
      sid=$(grep -o '^session_id: [A-Za-z0-9_-]*$' "$log" | tail -n 1 | cut -d' ' -f2 || true)
      case "$last" in ${lib.escapeShellArg "${verdictTag}: "}*) sid= ;; esac
      if [ -n "$sid" ]; then
        FOLLOW_GATEWAY_INVOCATION=$gateway_invocation ${lib.getExe follow} "$sid" "$log"
        last=$(${lib.getExe verdict} "$log")
        ok=$?
        rc=resumed
      fi
    fi
    fi
    # the run ended on its own: nothing to resume, and the timer firing
    # meanwhile meant this run
    ${markStarted}
    rm -f ${marker}
    ${lib.optionalString (quietVerdicts != [ ]) ''
      # Nothing to tell Dave: hide this run's session from the dashboard's
      # list (archived, not deleted; the log keeps the report).
      case "$last" in
        ${quietCase})
          /run/current-system/sw/bin/hermes sessions archive --source oneshot --cwd ${logDir} \
            --after "$start" --include-open --yes >&2 || echo "${name}: archiving the quiet run's session failed" >&2
          ;;
      esac
    ''}
    [ "$ok" = 0 ] && { [ "$rc" = 0 ] || [ "$rc" = resumed ]; } && exit 0
    echo "${name}: failed (hermes exit $rc, last line: $last); see $log" >&2
    exit 1
  '';
in
{
  assertions = [
    {
      assertion = notAllowed == [ ];
      message = "agent-job ${name}: toolsets ${toString notAllowed} are not in the allowlist (${toString allowedToolsets}): an unattended run gets no skill or memory tools, composite toolsets included";
    }
  ];

  environment.systemPackages = [
    verdict
    follow
    interrupted
    lost
  ];

  infraSpace.agentJobs.${name} = {
    inherit logDir verdictTag okVerdicts;
    lost = lib.getExe lost;
  };

  systemd.services."${name}-failed-notice" = {
    description = "Morning-brief notice that ${name} failed";
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = user;
      ExecStart = failedNotice;
    };
    path = [
      pkgs.coreutils
    ];
  };

  systemd.services.${name} = {
    inherit description;
    # wants, not requires: a gateway restart must not restart (re-run) the
    # job. Nor does a switch start one.
    wants = [ "hermes-agent-${user}.service" ];
    # not `after`: its units are waited for by the script, with a deadline
    after = [ "hermes-agent-${user}.service" ];
    onFailure = [ "${name}-failed-notice.service" ];
    restartIfChanged = false;
    # The repository is cloned at boot once GitHub answers (./guest.nix).
    unitConfig.ConditionPathExists = checkout;
    path = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.util-linux # flock
      pkgs.systemd # systemctl
    ];
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = user;
      WorkingDirectory = home;
      ExecStart = run;
      # stopped by hand or timed out: nothing to resume; stopped by a
      # shutdown (container restart, reboot): the marker stays (Restarts)
      ExecStopPost = pkgs.writeShellScript "${name}-stop-post" ''
        [ "$(${config.systemd.package}/bin/systemctl is-system-running 2>/dev/null)" != stopping ] || exit 0
        ${pkgs.coreutils}/bin/rm -f ${marker}
        [ ! -d ${logDir} ] || ${markStarted}
      '';
      # the wait for other jobs is not taken off the run's own time
      TimeoutStartSec = "${timeout} ${
        toString (waitTimeout + (if sharedLock != null then lockTimeout else 0))
      }s";
    };
  };

  # At the container's start and at every switch (it is inactive then, so
  # its target starts it): a run the restart or reboot cut off goes on, a
  # start it dropped is made up for (header, Restarts), but only once the
  # guest has finished booting. The guest's systemd reports READY to the
  # host when its job queue is empty, and a running oneshot is a queued job, --no-block or not: started
  # during the boot, the run (hours) kept container@infra-space
  # "activating" until its TimeoutStartSec (5 min), which killed the
  # container and the run, three boots in a row (2026-12-25 03:09-03:24).
  # Type=exec, so that this wait is no queued job itself.
  systemd.services."${name}-resume" = {
    description = "Resume ${name} if a restart cut its last run off or dropped its start";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "exec";
      ExecStart = pkgs.writeShellScript "${name}-resume" ''
        # non-zero when some unit failed (degraded): booted all the same
        # (a wait that itself failed starts the run early, better than never)
        ${config.systemd.package}/bin/systemctl is-system-running --wait || true
        # the job's own timer may have run it meanwhile
        if [ ! -e ${marker} ]; then
          as() { ${pkgs.util-linux}/bin/setpriv --reuid ${user} --regid ${user} --init-groups "$@"; }
          fired=$(as ${lib.getExe lost}) || exit 0
          at=$(${tz} ${pkgs.coreutils}/bin/date -d "@$fired" '+%F %H:%M')
          echo "${name}: the run due $at never started: starting it now"
          as ${pkgs.coreutils}/bin/timeout 60 /run/current-system/sw/bin/decision --by ${name} notice --source ${name} \
            "${name}: the run due $at never started (its start was dropped); starting it now" ||
            echo "${name}: the brief's notice failed" >&2
        fi
        exec ${config.systemd.package}/bin/systemctl start --no-block ${name}.service
      '';
    };
  };

  systemd.timers.${name} = lib.mkIf (calendar != null) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = calendar;
      # A night som was down runs at the next boot.
      Persistent = true;
      RandomizedDelaySec = "15min";
    };
  };
}
