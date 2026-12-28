# Self-heal part 8: reboot out of a hang, not out of a slow disk
# (docs/self-heal.md). The kernel panics when a task has been blocked for
# `timeout` seconds, and a panic reboots after 10 s. A slow disk must stay
# below that limit, so the data a sync has to wait for is bounded as well.
# Data written meanwhile lengthens a sync: 3.4 times the bound in the first
# run of ./hang-test.nix. By that measure 512 MiB in 600 s needs about
# 3 MB/s.
#
# vit panicked twice (2026-12-16 and 2026-12-28) with a limit of 120 s and
# 13 GB of unwritten data: tuned's throughput-performance profile allows
# 40 % of the RAM, and the syncfs of switch-to-configuration waited for it.
#
# The bound is set twice: as a sysctl, and in the tuned profiles, because
# tuned starts after systemd-sysctl and writes its own values over it.
{
  config,
  lib,
  ...
}:
let
  cfg = config.hyper.selfHeal;
  hcfg = cfg.hang;
  tuned = config.services.tuned;
  tunedProfiles = lib.unique (
    lib.attrValues tuned.ppdSettings.profiles ++ lib.attrValues tuned.ppdSettings.battery
  );
in
{
  options.hyper.selfHeal.hang = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Panic and reboot when a task stays blocked for `timeout` seconds or a CPU locks up, with unwritten data bounded so that a slow disk stays below that limit.";
    };
    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = "Seconds a task may be blocked before the kernel panics.";
    };
    dirtyBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512 * 1024 * 1024;
      description = "Unwritten file data (vm.dirty_bytes) at which writers have to wait for the disk. Writeback starts at a quarter of it.";
    };
  };

  config = lib.mkIf (cfg.enable && hcfg.enable) {
    assertions = [
      {
        assertion = cfg.unattendedReboot;
        message = "hyper.selfHeal.hang reboots the machine, but hyper.selfHeal.unattendedReboot is off.";
      }
    ];

    boot.kernel.sysctl = {
      "kernel.hung_task_timeout_secs" = hcfg.timeout;
      # The default looks only once per timeout: up to twice as long.
      "kernel.hung_task_check_interval_secs" = lib.min 60 hcfg.timeout;
      "kernel.hung_task_panic" = 1;
      "kernel.hardlockup_panic" = 1;
      "kernel.softlockup_panic" = 1;
      "kernel.panic" = 10;
      "vm.dirty_bytes" = hcfg.dirtyBytes;
      "vm.dirty_background_bytes" = hcfg.dirtyBytes / 4;
    };

    # Same name as the shipped profile: tuned takes this file first and
    # `include` then loads the shipped one below it.
    services.tuned.profiles = lib.mkIf tuned.enable (
      lib.genAttrs tunedProfiles (name: {
        main.include = name;
        vm = {
          dirty_bytes = hcfg.dirtyBytes;
          dirty_background_bytes = hcfg.dirtyBytes / 4;
        };
      })
    );
    # tuned reads its profiles only at start.
    systemd.services.tuned = lib.mkIf tuned.enable {
      restartTriggers = map (n: config.environment.etc."tuned/profiles/${n}/tuned.conf".source) tunedProfiles;
    };
  };
}
