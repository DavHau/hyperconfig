{ pkgs, lib, ... }:
# Workaround for amd-pstate-epp (active / EPP mode) failing to restore the
# upper CPU frequency cap after s2idle resume on AMD Ryzen AI 300
# (Strix Point) — the Framework 13 in `amy`.
#
# Symptom: after resume every core is pinned at `lowest_nonlinear_freq`
# (~0.6 GHz) and refuses to ramp regardless of governor, EPP, core boost,
# power source or temperature. The CPPC handoff between the OS and the SMU
# firmware does not re-negotiate the perf caps on resume, so the driver's
# cached max perf stays clamped. Writing `scaling_max_freq` directly is
# ignored by the driver in this state; only a full driver reinit clears it.
#
# Fix: cycle the driver through `passive` -> `active`, which forces a
# complete reinitialization that re-reads the hardware perf limits.
# power-profiles-daemon is then restarted so it re-asserts the active
# profile's governor / EPP / boost on top of the freshly reinitialized
# driver (PPD only writes those on profile change or startup).
#
# Only when the CPU is actually stuck: the mode switch is a suspect for
# the freezes after resume. In 5 of 16 resumes on amy (Dec 2026) this unit
# finished 3.8-10 s late (normally 1.5 s, almost all of it the `sleep 1`),
# and in the same millisecond everything else started at wake-up finished
# too: empty unit scripts, niri re-enabling the panel, the lock screen's
# password check, noctalia's D-Bus calls. The screen stayed black for up to
# 10 s after opening the lid. Whether this unit's driver switch held the
# others (it unregisters cpufreq under the CPU hotplug lock) or was itself
# a victim of another stall (ZFS reported delayed writes completing at the
# same moment in 2 cases) is not proven; ./resume-stall-probe.nix names the
# blocker next time. Either way the reinit is only needed when the CPU is
# stuck, so the unit first keeps one core busy and reads its clock; only a
# core that stays near the floor triggers the reinit. Every run logs the
# probe and the time of each mode write.
#
# A oneshot service `wantedBy` + `after` the sleep targets runs on resume,
# mirroring ./bluetooth-resume-fix.nix. Guards make it a no-op on any host
# that is not running amd-pstate in active mode.
#
# Refs:
#   https://community.frame.work/t/amd-cpu-stuck-in-low-speed-state-after-system-resume/39921
#   https://github.com/FrameworkComputer/SoftwareFirmwareIssueTracker/issues/91
let
  script = pkgs.writeShellApplication {
    name = "amd-pstate-resume-fix";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux # taskset
      pkgs.systemd
    ];
    text = ''
      status=/sys/devices/system/cpu/amd_pstate/status
      # Only act when amd-pstate is in active (EPP) mode; otherwise no-op.
      [ -w "$status" ] || exit 0
      [ "$(cat "$status")" = "active" ] || exit 0

      now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

      # Probe: keep cpu0 busy for ~0.3 s and read its clock while it is
      # still busy (scaling_cur_freq of an idle core reads policy->cur =
      # the floor on amd-pstate-epp). A stuck core stays at
      # lowest_nonlinear_freq (~0.6 GHz); a healthy one ramps within
      # milliseconds (amy: 4.7 GHz; power-saver caps it at 1.2 GHz,
      # ./cpu-powersave-cap.nix, still above the threshold).
      cpu=0
      fdir=/sys/devices/system/cpu/cpu$cpu/cpufreq
      # A failed read leaves 0 / an empty value: the reinit runs, as before.
      floor=$(cat "$fdir/amd_pstate_lowest_nonlinear_freq" 2>/dev/null) || floor=0
      threshold=$(( floor * 3 / 2 ))
      # $BASH: the unit's PATH has no sh; the script's own interpreter is
      # always there.
      taskset -c "$cpu" timeout 0.5 "$BASH" -c 'while :; do :; done' &
      spin=$!
      sleep 0.3
      cur=$(cat "$fdir/scaling_cur_freq" 2>/dev/null) || cur=0
      if ! kill -0 "$spin" 2>/dev/null; then
        # No busy core, no meaningful reading: fall back to the reinit.
        echo "cpu$cpu probe did not run (read $cur kHz idle): reinitializing amd-pstate"
        cur=0
      fi
      wait "$spin" 2>/dev/null || true

      if [ "$floor" -gt 0 ] && [ "$cur" -ge "$threshold" ]; then
        echo "cpu$cpu busy at $cur kHz (floor $floor kHz): not stuck, no reinit"
        exit 0
      fi
      [ "$cur" = 0 ] || echo "cpu$cpu busy at $cur kHz (floor $floor kHz): stuck, reinitializing amd-pstate"

      t=$(now_ms)
      echo passive > "$status" || exit 0
      echo "mode passive took $(( $(now_ms) - t )) ms"
      sleep 1
      t=$(now_ms)
      echo active > "$status" || exit 0
      echo "mode active took $(( $(now_ms) - t )) ms"

      # Re-assert governor / EPP / boost for the current profile on top of
      # the reinitialized driver. try-restart is a no-op if PPD is absent.
      systemctl try-restart power-profiles-daemon.service || true
    '';
  };
in
{
  systemd.services.amd-pstate-resume-fix = {
    description = "Reinitialize amd-pstate after resume (Strix Point freq-cap workaround)";
    wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" ];
    after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe script;
    };
  };
}
