/*
  Daily age-out of afk/omp worktrees: every user's ~/.omp/wt and
  ~/.omp/profiles/<p>/wt entries untouched (newest ctime in the tree) for
  `hyper.afk.worktreeMaxAgeDays` (15) are deleted whole, git worktree
  metadata of PR checkouts pruned (./age-out.sh has what is kept and why).
  Dave (2026-12-05): worktrees and workspaces idle for 15 days always go;
  the same number as ~/scratch (../entity-storage scratchMaxAgeDays).

  Imported by ../afk.nix, so it runs wherever afk is installed: the
  desktops (amy, som, vit) and inside every space guest (../spaces/afk.nix),
  where the space's user, its git repos and its afk processes live; the
  host never deletes in a guest's home. `afk-worktree-age-out --dry-run`
  lists; each deletion is in the journal under
  SYSLOG_IDENTIFIER=afk-worktree-age-out.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  days = config.hyper.afk.worktreeMaxAgeDays;
  ageOut = pkgs.writeShellApplication {
    name = "afk-worktree-age-out";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.getent
      pkgs.git
      pkgs.gnused
      pkgs.jq
      pkgs.util-linux
    ];
    runtimeEnv.AFK_WORKTREE_MAX_AGE_DAYS = toString (if days == null then 15 else days);
    text =
      builtins.readFile ../entity-storage/age-out-lib.sh + builtins.readFile ./age-out.sh;
  };
in
{
  options.hyper.afk.worktreeMaxAgeDays = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    default = 15;
    description = ''
      Daily, delete each afk/omp worktree (~/.omp/wt, ~/.omp/profiles/*/wt)
      of every user once nothing in its tree changed for this many days
      (./age-out.sh). null: never.
    '';
  };

  config = {
    environment.systemPackages = [ ageOut ];

    systemd.services.afk-worktree-age-out = lib.mkIf (days != null) {
      description = "Delete afk worktrees untouched for ${toString days} days";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe ageOut;
        SyslogIdentifier = "afk-worktree-age-out";
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "idle";
        TimeoutStartSec = "6h";
      };
    };
    systemd.timers.afk-worktree-age-out = lib.mkIf (days != null) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };
  };
}
