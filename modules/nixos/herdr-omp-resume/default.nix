/*
  afk/omp sessions come back after a restart, through herdr.

  Dave runs afk in herdr panes on his spaces (his desktop's herdr attaches
  to the guest's herdr server over ssh, ../spaces/client.nix) and on his
  desktops. A container restart or a reboot kills that server and every
  pane in it. herdr saves its layout (workspaces, tabs, panes, their cwd)
  and each pane's omp session file (reported by the agent-state extension,
  ../herdr-omp-agent-state) in ~/.config/herdr/session.json, and recreates
  the panes when its server starts again; with `[session]
  resume_agents_on_restore` (`resumeAgents`, pinned by ../herdr-jj.nix) it
  also types the agent's resume command into each restored pane. For omp
  that command is patched (../herdr-package.nix) to `omp-resume
  <session.jsonl>` (./omp_resume.py, its header has the rules), no input
  needed anywhere: idle sessions (finished, or stopped by Dave) come back
  loaded and idle (`--resume`, no prompt); busy ones go on working: a
  restart notice listing what was running is sent as a prompt (a new model
  turn), and their interrupted tool calls are re-run by omp itself
  (`--restore`) only when every one of them is read-only: a bash, eval,
  edit, ... is never run again blindly, the model checks the state first
  and re-runs what is still needed.

  - `resumeAgents`: on only where `bootUsers` is set (the spaces' guests).
    Off on Dave's desktops: there herdr would resume every other agent
    (claude, codex, ...) as its bare binary, outside its wrappers (sbox).
  - `bootUsers` (the spaces' users): lingering, and the user service
    `herdr-resume` starts their herdr server at boot / container start
    (unless an attach started it first), so interrupted work goes on before
    anyone attaches. herdr starts restored agents headless (its default
    132x41 until a client brings its size), one every `startupDelayMs`.
  - Misses: `omp-resume check` per guest user, read by the host's
    recurring-tasks exporter (../recurring-tasks, `guestOmpUsers`), metric
    `afk_resume_missed` (alert "afk session not resumed after a restart",
    ../monitoring-alerts.nix) and `afk_resume_unrecoverable` (session file
    or pane directory gone; not alerting).
  VM test: ../spaces/test.nix ("afk sessions come back after a restart").
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.ompResume;
in
{
  options.hyper.ompResume = {
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalMD "omp-resume from ./package.nix";
      description = "omp-resume (the command herdr runs for a restored omp pane) and herdr-resume.";
    };
    bootUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Users whose herdr server (and so their restored afk sessions) starts at boot, not only at their next attach.";
    };
    resumeAgents = lib.mkOption {
      type = lib.types.bool;
      default = cfg.bootUsers != [ ];
      defaultText = lib.literalExpression "config.hyper.ompResume.bootUsers != [ ]";
      description = ''
        herdr's `[session] resume_agents_on_restore`, pinned by ../herdr-jj.nix:
        restored agent panes run their resume command. On where omp-resume
        brings back afk sessions (the spaces' guests); off elsewhere, where
        herdr would resume other agents as bare binaries outside their
        wrappers.
      '';
    };
    startupDelayMs = lib.mkOption {
      type = lib.types.ints.between 0 60000;
      default = 4000;
      description = ''
        herdr's `[session] startup_per_agent_delay_ms` where `resumeAgents` is
        on: restored panes run their resume command one at a time, this far
        apart, so a guest's busy sessions do not all load their transcripts
        and call the model at once (som is memory-tight).
      '';
    };
  };

  config = lib.mkMerge [
    { environment.systemPackages = [ cfg.package ]; }
    (lib.mkIf (cfg.bootUsers != [ ]) {
      users.users = lib.genAttrs cfg.bootUsers (_: {
        linger = true;
      });
      systemd.user.services.herdr-resume = {
        description = "herdr's server, so the afk sessions it restores resume";
        wantedBy = [ "default.target" ];
        # No After=network-online.target: a user manager cannot order itself
        # after the system manager's units (that target lives there). The
        # lingering user@ starts after systemd-user-sessions, past
        # network.target; a busy session whose first model call comes before
        # the network is up gets omp's provider retry, and the restart notice
        # waits for that turn, so nothing is lost.
        unitConfig = {
          # one of `bootUsers` with a saved herdr session
          ConditionUser = map (u: "|${u}") cfg.bootUsers;
          ConditionPathExists = "%h/.config/herdr/session.json";
          # A server that keeps crashing would restore (and start its busy
          # sessions) on every start: two tries per 15 min, then it stays
          # failed (the miss check reports it) until Dave attaches.
          StartLimitIntervalSec = "15min";
          StartLimitBurst = 2;
        };
        serviceConfig = {
          Type = "exec";
          # a login shell's environment, as when Dave's ssh attach starts it
          # (the panes inherit it): PATH with the wrapped herdr
          # (../herdr-jj.nix) and afk, the session variables
          ExecStart = "${pkgs.bashInteractive}/bin/bash -lc 'exec ${cfg.package}/bin/herdr-resume'";
          # SIGTERM reaches herdr and the panes' agents alike: herdr saves its
          # session, omp records its exit (both what the restore reads)
          TimeoutStopSec = "30s";
          # a crashed server comes back with its panes like after a restart
          Restart = "on-failure";
          RestartSec = "5s";
          # The server and every pane in it run in this unit's cgroup, for
          # the whole working day after a restart, not only the restore (a
          # server an attach started instead runs in that ssh session). So
          # no MemoryHigh (it would throttle Dave's day-to-day work in the
          # panes) and OOMPolicy=continue: an OOM kill ends the one process
          # that grew, never the server with every pane (with `stop`,
          # Restart would then restore and start the busy sessions again).
          # MemoryMax only guards against a runaway: 20G, far above
          # geninf-space's whole container peak (~7 GB for ~30 panes; an idle
          # resumed omp holds ~320 MB RSS, measured on som), below
          # what som can spare (60 GB). The memory controller is delegated
          # down to the user managers in the spaces' containers (checked on
          # som in geninf-space: memory is in cgroup.controllers of
          # user@<uid>.service and its app.slice), so the limit applies.
          OOMPolicy = "continue";
          MemoryMax = "20G";
        };
      };
    })
  ];
}
