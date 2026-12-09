# vit's CPU peak-power limit (PL4). Imported by ./configuration.nix.
{ lib, ... }:
{
  # Why (2026-12-09 diagnosis of "the CPU drops to 400 MHz"): the firmware
  # sets PL4 (RAPL peak_power) to 229 W. A bursty all-core load (cargo,
  # a browser test) then spikes the package past 105 C (TjMax) within
  # ~0.1 s, before the 95 C TCC loop can react, and the CPU answers with
  # a hard thermal clamp: every busy core at ~370-400 MHz, ~10 W, for
  # ~0.8 s (MSR 0x1b1 PROCHOT/critical-temp log bits). Measured with a
  # 16-thread 4 s on / 3 s off load, turbostat at 0.1 s: PL4 229 W gave
  # 63-99 clamped 0.1 s intervals per ~58 s leg and ~950 k bogo-ops;
  # PL4 90 W gave 0 clamps, max 94-97 C and ~1090 k ops (+15 %). PL4 70 W
  # also gave 0 clamps but less throughput; 120 W still clamped. PL1/PL2
  # (110 W) and the 95 C TCC offset stay as the firmware sets them.
  # The firmware may restore its value on resume, so re-apply then too.
  systemd.services.cpu-peak-power-limit = {
    description = "Cap the CPU's RAPL peak power (PL4) to avoid 400 MHz thermal clamps";
    wantedBy = [ "multi-user.target" "post-resume.target" ];
    after = [ "post-resume.target" ];
    # Not RemainAfterExit: it must run again on every resume.
    serviceConfig.Type = "oneshot";
    script = ''
      for d in /sys/class/powercap/intel-rapl:0 /sys/class/powercap/intel-rapl-mmio:0; do
        if [ "$(cat $d/constraint_2_name 2>/dev/null)" = peak_power ]; then
          echo 90000000 > $d/constraint_2_power_limit_uw
        fi
      done
    '';
  };
}
