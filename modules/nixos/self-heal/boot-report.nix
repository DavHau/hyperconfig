# Self-heal part 10: every boot reports how the one before it ended
# (docs/self-heal.md): planned, through a kernel panic (part 8), because the
# root file system stopped (part 9), or without a trace (power cut, reset).
#
# The trace: EFI variables where the machine has them (efi_pstore). sgp,
# cm-pi and edi have none, so there the kernel writes its log into reserved
# RAM (ramoops), which outlives a restart if the firmware leaves it alone.
# Whether it does shows at every planned restart, as that leaves a log too;
# `selfheal boot` (./selfheal.py, boot_report) keeps the answer.
{ config, lib, pkgs, ... }:
let
  cfg = config.hyper.selfHeal;
in
{
  options.hyper.selfHeal.bootReport.ramLog = lib.mkOption {
    type = lib.types.bool;
    default = !config.boot.loader.systemd-boot.enable;
    defaultText = lib.literalMD "no systemd-boot (which needs EFI, whose variables hold the record)";
    description = "Keep the kernel's last log in reserved RAM, for machines without EFI variables.";
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      systemd.services.selfheal-boot.serviceConfig.ExecStop = "${cfg.package}/bin/selfheal down";
    }
    {
      systemd.services.selfheal-boot-stamp = {
        description = "selfheal: the boot's reports get the right time (no hardware clock)";
        wantedBy = [ "multi-user.target" ];
        after = [ "selfheal-boot.service" ];
        restartIfChanged = false;
        unitConfig.ConditionPathExists = "!/dev/rtc0";
        serviceConfig = {
          # nothing waits for the network's time
          Type = "exec";
          RemainAfterExit = true;
          ExecStart = "${cfg.package}/bin/selfheal boot-stamp";
        };
      };
    }
    (lib.mkIf cfg.bootReport.ramLog {
      boot.kernelParams = [ "reserve_mem=256K:4096:oops" ];
      systemd.services.selfheal-ramoops = {
        description = "selfheal: the kernel keeps its last log in RAM across a restart";
        wantedBy = [ "multi-user.target" ];
        before = [ "selfheal-boot.service" ];
        # only one backend: efi_pstore is the better one
        unitConfig.ConditionPathExists = "!/sys/firmware/efi/efivars";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # max_reason 4: planned restarts, too
          ExecStart = "${pkgs.kmod}/bin/modprobe ramoops mem_name=oops record_size=32768 max_reason=4";
        };
      };
    })
  ]);
}
