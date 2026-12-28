# Self-heal part 9: restart when ext4 or XFS has stopped the root file system
# (docs/self-heal.md). A disk that answers with errors blocks no task, so
# ./hang.nix never fires: the journal aborts, ext4 refuses every write
# ("emergency_ro" in the mount options) and the machine stays up, broken.
# XFS shuts down (its log can't be written): it refuses reads as well.
# Only the root counts: a fault of another file system or pool (bam's vault)
# never restarts the machine.
#
# Not the mount option errors=panic: that also panics on a single unreadable
# metadata block, which a restart doesn't cure, and it has no limit. By the
# time this unit acts the file system has already stopped writing, so what
# the root would still get is lost either way (what else a restart costs: the
# docs).
#
# Limit: `selfheal root-watch arm` keeps a record on the disk that only a
# clean stop closes. After a boot that ended any other way the watcher acts
# only from `retryAfter` of uptime on: a disk that stays broken gets one
# restart a day, like the runtime watchdog's cap (./watchdog.nix).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.selfHeal;
  rootFs = config.fileSystems."/".fsType or null;
  known = lib.elem rootFs [
    "ext4"
    "xfs"
  ];
  rcfg = cfg.rootErrors;
  tangPeers = map (
    p: p.address + lib.optionalString (p.dev != null) "%${p.dev}"
  ) cfg.bootHealth.tangPeers;
  watcher = pkgs.runCommandCC "selfheal-root-watch" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Wextra -Werror -o $out/bin/selfheal-root-watch ${./root-watch.c}
  '';
in
{
  options.hyper.selfHeal.rootErrors = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enable && cfg.unattendedReboot && known;
      defaultText = lib.literalMD "self-heal on, unattended reboots allowed, root on ext4 or XFS";
      description = "Panic and reboot when ext4 or XFS has stopped the root file system after errors.";
    };
    grace = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds between the kernel log line and the panic, so that the log can leave the machine.";
    };
    peerWait = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3600;
      description = "Seconds the restart waits for a silent Tang peer (bootHealth.tangPeers) that answered shortly before the failure or later. One that didn't holds it without limit.";
    };
    retryAfter = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24 * 3600;
      description = "Uptime in seconds from which the watcher acts when the previous boot did not end cleanly.";
    };
  };

  config = lib.mkIf (cfg.enable && rcfg.enable) {
    assertions = [
      {
        assertion = cfg.unattendedReboot;
        message = "hyper.selfHeal.rootErrors reboots the machine, but hyper.selfHeal.unattendedReboot is off.";
      }
      {
        assertion = known;
        message = "hyper.selfHeal.rootErrors knows only how ext4 and XFS report a stopped file system.";
      }
    ];

    hyper.selfHeal.extraCliConfig.rootRetryAfter = rcfg.retryAfter;

    # a panicked kernel otherwise stays where it is (./hang.nix sets it, too)
    boot.kernel.sysctl."kernel.panic" = lib.mkDefault 10;

    systemd.services.selfheal-root-watch = {
      description = "selfheal: restart when the root file system has stopped after errors";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        # writes NOT_BEFORE; the file is read again for ExecStart
        ExecStartPre = "${cfg.package}/bin/selfheal root-watch arm";
        EnvironmentFile = "-/run/selfheal/root-watch.env";
        ExecStart = lib.escapeShellArgs (
          map (lib.replaceStrings [ "%" ] [ "%%" ]) (
            [
              "${watcher}/bin/selfheal-root-watch"
              rootFs
              (toString rcfg.grace)
              (toString rcfg.peerWait)
            ]
            ++ tangPeers
          )
        );
        ExecStop = "${cfg.package}/bin/selfheal root-watch close";
        Restart = "on-failure";
        RestartSec = 10;
        OOMScoreAdjust = -1000;
        LimitMEMLOCK = "infinity";
        MemorySwapMax = 0;
      };
    };
  };
}
