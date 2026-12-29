# Self-heal part 10: every boot reports how the one before it ended
# (docs/self-heal.md): planned, through a kernel panic (part 8), because the
# root file system stopped (part 9), or without a trace (power cut, reset).
#
# The trace: EFI variables where the machine has them (efi_pstore). sgp,
# cm-pi and edi have none, so there the kernel writes its log into reserved
# RAM (ramoops), which outlives a restart if nothing on the way overwrites it.
# Whether it does shows at every planned restart, as that leaves a log too;
# `selfheal boot` (./selfheal.py, boot_report) keeps the answer.
#
# The address is fixed per machine. Left to choose, the kernel takes the top
# of the RAM, where GRUB has its heap (sgp: its font lay over the log), and
# not the same place each time (edi).
{ config, lib, pkgs, ... }:
let
  cfg = config.hyper.selfHeal;
  rcfg = cfg.bootReport;
  x86 = pkgs.stdenv.hostPlatform.isx86;
  # x86: the only form that also keeps the kernel's own random place (KASLR)
  # off the area. "#" (ACPI data) and not "$" (reserved): GRUB would expand
  # "$0", and what is left limits the RAM to 256K.
  # Elsewhere: the highest free multiple of 256M, checked below.
  param = if x86 then "memmap=256K#${rcfg.ramLogAddress}" else "reserve_mem=256K:256M:oops";
in
{
  options.hyper.selfHeal.bootReport = {
    ramLogAddress = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "0x[1-9a-f][0-9a-f]*");
      default = null;
      example = "0x30000000";
      description = ''
        Keep the kernel's last log in 256 KiB of RAM at this physical
        address, for machines without EFI variables. It has to be usable RAM
        in the machine's own memory map (`dmesg | grep e820`, /proc/iomem),
        well below its top; without x86 the highest free multiple of 256 MiB.
      '';
    };
    uncachedOffset = lib.mkOption {
      type = lib.types.strMatching "0x[0-9a-f]+";
      default = "0x0";
      description = ''
        Where the chip shows the same RAM a second time, past its caches,
        relative to the first. For chips whose reset drops what is still in
        a cache and whose page tables can't switch it off.
      '';
    };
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
    (lib.mkIf (rcfg.ramLogAddress != null) {
      boot.kernelParams = [ param ];
      systemd.services.selfheal-ramoops = {
        description = "selfheal: the kernel keeps its last log in RAM across a restart";
        wantedBy = [ "multi-user.target" ];
        before = [ "selfheal-boot.service" ];
        unitConfig = {
          # only one backend: efi_pstore is the better one
          ConditionPathExists = "!/sys/firmware/efi/efivars";
          # not before the restart that sets the area aside
          ConditionKernelCommandLine = param;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # Never write to RAM that isn't set aside, e.g. after the provider
        # changed its size: the unit fails instead.
        script = ''
          area=$(printf '%08x-%08x' $((${rcfg.ramLogAddress})) $((${rcfg.ramLogAddress} + 0x3ffff)))
        ''
        + (
          if x86 then
            ''
              below=$(printf '%08x' $((${rcfg.ramLogAddress} - 1)))
              above=$(printf '%08x' $((${rcfg.ramLogAddress} + 0x40000)))
              ok() {
                grep -qx "$area : ACPI Tables" /proc/iomem &&
                  grep -q -- "-$below : System RAM\$" /proc/iomem &&
                  grep -q "^$above-.* : System RAM\$" /proc/iomem
              }
            ''
          else
            ''
              ok() { grep -qx " *$area : Reserved" /proc/iomem; }
            ''
        )
        + ''
          ok || { echo "$area is not set aside in this machine's RAM" >&2; exit 1; }
          # loaded already: nothing below may touch the log
          [ "$(cat /sys/module/pstore/parameters/backend)" != ramoops ] || exit 0
        ''
        + lib.optionalString (rcfg.uncachedOffset != "0x0") ''
          # The chip might refuse a write there. That must hit a process and
          # not the kernel, which would hang at the next restart.
          last=$((${rcfg.ramLogAddress} + ${rcfg.uncachedOffset} + 0x3fff8))
          for bits in 64 32 8; do
            old=$(${pkgs.busybox}/bin/busybox devmem $last $bits)
            ${pkgs.busybox}/bin/busybox devmem $last $bits $old
          done
        ''
        + ''
          # max_reason 4: planned restarts, too. The other logs are off, so
          # that every record starts at an aligned address (uncached RAM).
          ${pkgs.kmod}/bin/modprobe ramoops \
            mem_address=$((${rcfg.ramLogAddress} + ${rcfg.uncachedOffset})) mem_size=262144 \
            record_size=32768 console_size=0 ftrace_size=0 pmsg_size=0 max_reason=4
          # modprobe succeeds even when the driver refuses the area
          [ "$(cat /sys/module/pstore/parameters/backend)" = ramoops ] ||
            { echo "ramoops did not register, see dmesg" >&2; exit 1; }
        '';
      };
    })
  ]);
}
