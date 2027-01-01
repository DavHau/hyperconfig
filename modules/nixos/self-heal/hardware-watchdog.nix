# Self-heal part 2: the hardware watchdog (docs/self-heal.md). systemd
# (PID 1) pings /dev/watchdog from its main loop every RuntimeWatchdogSec/4
# to /2; if PID 1 or the kernel hangs for longer than RuntimeWatchdogSec,
# the board resets the machine. This catches full hangs only (a stuck
# kernel, a wedged PID 1), never "sshd stopped": that is the deploy
# guard's and the runtime watchdog's job.
#
# Where no watchdog device exists (sgp: no device; a VM without one) systemd
# logs that it can't open /dev/watchdog and carries on, so the setting is
# safe fleet-wide. Devices seen live (2026-11-20, read-only): bam and som
# SP5100 TCO, edi iTCO_wdt, cm-pi StarFive (max 357 s), vit iTCO; amy, joy
# and nas were offline, decided from their hardware configs (see the
# per-machine table in docs/self-heal.md).
#
# PID 1 can't ping while it re-execs or reloads (daemon-reload during a
# switch). On som (4600 units, ZFS root, high load) a switch spent 25 s in
# startup after the re-exec and 21 s in the reload (2026-11-19), so som
# runs 2 min (machines/som/self-heal.nix); elsewhere these steps take
# <= 3.3 s.
#
# RebootWatchdogSec=10min is systemd's default (already live); pinned here
# so it is explicit. It covers a restart from the end of the units' stop to
# the kernel's own restart (the drivers here stop the watchdog there, unless
# `restartDriver` is set), not a poweroff. systemd-shutdown pings it at most
# once per umount/detach round, and not during the sync and the up to 2 x 90 s
# of killing before the first round, nor after the last one.
#
# A device that refuses a timeout is switched off by systemd, not left at
# the old one: until 2026-12-29 cm-pi (max 357 s) restarted without any
# watchdog. selfheal-hardware-watchdog fails when that happens: from the
# device's limit (iTCO's driver doesn't tell it: 613 s), or from the log of
# the last restart, for other drivers that don't tell it. That second way
# misses it after a boot that ended without a restart (crash, power cut).
#
# restartDriver: on 2026-12-31 bam stood still for 9 h after an orderly
# shutdown, somewhere between the kernel's restart and the next start, where
# nothing watched it. With it the watchdog core leaves the timer running
# (watchdog.stop_on_reboot=0), so a hang while the kernel shuts its devices
# down ends after RebootWatchdogSec. Whether the timer also outlives the reset
# and covers the firmware depends on the board and is not known. If it does,
# it must not run out while the initrd waits for an unlock: hence the driver
# in the initrd, which stops the timer when it loads. The initrd itself isn't
# watched (its PID 1 finds a device that appears after it only 5 to 15 s
# later). The real PID 1 is, from its first moment: where it needs longer than
# RuntimeWatchdogSec to load its units, the machine would restart for ever.
# An orderly poweroff or halt still stops the timer (systemd does that). A
# forced one that skips systemd (`reboot -f`, `systemctl reboot -ff`) no longer
# does: up to RuntimeWatchdogSec are left, as after a panic (docs/self-heal.md).
#
# Suspend: PID 1 is frozen, so nobody pings while asleep. iTCO stops its
# timer for s2idle (iTCO_wdt_suspend_noirq) and the firmware stops it for
# S3. Hibernation (iTCO keeps counting) is impossible fleet-wide: no
# resumeDevice, and som's only disk swap has a random key per boot
# (machines/som/swap.nix). sp5100_tco has no suspend hooks, so an AMD laptop
# in s2idle could be reset by a counter nobody pings. amy and joy run without
# it anyway: unattended reboots are off on them (hyper.selfHeal.unattendedReboot,
# their disks ask for a passphrase at boot), and vit (never sleeps) keeps it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.selfHeal;
  wcfg = cfg.hardwareWatchdog;
in
{
  options.hyper.selfHeal.hardwareWatchdog = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = cfg.enable && cfg.unattendedReboot;
      defaultText = lib.literalExpression "config.hyper.selfHeal.enable && config.hyper.selfHeal.unattendedReboot";
      description = "Let systemd drive the hardware watchdog (RuntimeWatchdogSec), where a device exists. Off where unattended reboots are (laptops: a reset stops at the disk passphrase).";
    };
    runtime = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "RuntimeWatchdogSec: a PID 1 or kernel hang longer than this resets the machine.";
    };
    reboot = lib.mkOption {
      type = lib.types.str;
      default = "10min";
      description = "RebootWatchdogSec (systemd's default): a restart whose final stage hangs longer than this is forced. The device has to accept it, or that stage has no watchdog at all.";
    };
    restartDriver = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "sp5100_tco";
      description = "The watchdog's kernel module. Set, the watchdog keeps running through the kernel's own restart, and the initrd loads the driver, which stops a timer that outlived the reset; null: the driver stops it when the kernel begins its restart.";
    };
  };

  config = lib.mkIf (cfg.enable && wcfg.enable) {
    systemd.settings.Manager = {
      RuntimeWatchdogSec = lib.mkDefault wcfg.runtime;
      RebootWatchdogSec = lib.mkDefault wcfg.reboot;
    };

    boot = lib.mkIf (wcfg.restartDriver != null) {
      kernelParams = [ "watchdog.stop_on_reboot=0" ];
      initrd.kernelModules = [ wcfg.restartDriver ];
    };

    # Runs at boot and at every switch (it doesn't remain active).
    systemd.services.selfheal-hardware-watchdog = {
      description = "selfheal: the hardware watchdog accepts its timeouts";
      wantedBy = [ "multi-user.target" ];
      path = [
        config.systemd.package
        pkgs.gnugrep
        pkgs.coreutils
      ];
      # exec: the boot doesn't wait for the device
      serviceConfig.Type = "exec";
      script = ''
        usec() {
          v=$(busctl get-property org.freedesktop.systemd1 /org/freedesktop/systemd1 \
            org.freedesktop.systemd1.Manager "$1") && echo $((''${v#t } / 1000000))
        }
        # One look; fails while PID 1 doesn't answer (it re-executes or reloads).
        look() {
          runtime=$(usec RuntimeWatchdogUSec) && reboot=$(usec RebootWatchdogUSec) &&
            reboot_text=$(systemctl show -P RebootWatchdogUSec) &&
            dev=$(systemctl show -P WatchdogDevice) || return 1
          sys=/sys/class/watchdog/''${dev##*/}
          running=
          if [ -n "$dev" ] && [ "$(cat "$sys/state")" = active ] && [ "$(cat "$sys/timeout")" = "$runtime" ]; then
            running=1
          fi
        }

        # the driver may load after this unit starts
        answered=
        for _ in $(seq 120); do
          if look; then
            answered=1
            [ -z "$running" ] || break
          else
            answered=
          fi
          sleep 1
        done
        set -- /sys/class/watchdog/watchdog*
        if [ ! -e "$1" ]; then
          echo "no watchdog device here"
          exit 0
        fi
        if [ -z "$answered" ]; then
          echo "PID 1 doesn't answer: not checked"
          exit 0
        fi
        bad=0
        if [ -z "$running" ]; then
          echo "the watchdog doesn't run with RuntimeWatchdogSec=$runtime s" >&2
          bad=1
        fi
        max=0
        if [ -n "$dev" ]; then
          max=$(cat "$sys/max_timeout" 2>/dev/null || echo 0)
          # doesn't tell its limit: 1023 ticks of 0.6 s
          if [ "$max" = 0 ] && [ "$(cat "$sys/identity")" = iTCO_wdt ]; then max=613; fi
        fi
        if [ "$max" -gt 0 ] && [ "$reboot" -gt "$max" ]; then
          echo "RebootWatchdogSec=$reboot s, but $dev takes at most $max s: a restart has no watchdog" >&2
          bad=1
        fi
        # only the present value: an older one may be corrected by now
        refused="Failed to set watchdog hardware timeout to $reboot_text:"
        if journalctl -b -1 -n 1000 -o cat --no-pager 2>/dev/null | grep -F "$refused" > /dev/null; then
          echo "$dev refused RebootWatchdogSec=$reboot s at the last restart, which had no watchdog" >&2
          bad=1
        fi
        exit $bad
      '';
    };
  };
}
