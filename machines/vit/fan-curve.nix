# vit's fan curve: the firmware curve leaves the cooler at ~73 % fan while
# the CPU sits at its 95 C throttle point. Imported by ./configuration.nix.
{ config, lib, ... }:
{
  # Fan curve (2026-12-09 thermal diagnosis). The firmware's own curves
  # (asusd curves `enabled: false`) top out at 186/255 PWM (73 %, ~4600
  # rpm) at 83 C, so under ~40 W of rustc load the package sits at the
  # 95 C TCC throttle point (TjMax 105 - offset 10) with ~1600 rpm of
  # fan unused. The cooler itself is healthy: with both fans at 100 %
  # (~6250 rpm) a fixed 25 W all-core load holds 66 C and 45 W 90 C.
  # This curve reaches 100 % at 90 C on both fans for the AC profile
  # (Performance) and Balanced; Quiet (battery) keeps the firmware curve.
  # asusd persists it in /etc/asusd/fan_curves.ron and re-applies it on
  # every profile change; this unit re-asserts it at boot and on switch.
  systemd.services.asus-fan-curve =
    let
      # PWM 0-255 (no '%': systemd would read it as a specifier);
      # = 20/25/35/55/70/85/95/100 %.
      curve = "40c:51,50c:64,60c:89,70c:140,75c:178,80c:217,85c:242,90c:255";
      asusctl = "${config.services.asusd.package}/bin/asusctl";
    in
    {
      description = "Apply the custom ASUS fan curve";
      wantedBy = [ "multi-user.target" ];
      wants = [ "asusd.service" ];
      after = [ "asusd.service" ];
      restartTriggers = [ curve ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.concatMap (p: [
          "${asusctl} fan-curve --mod-profile ${p} --fan cpu --data ${curve}"
          "${asusctl} fan-curve --mod-profile ${p} --fan gpu --data ${curve}"
          "${asusctl} fan-curve --mod-profile ${p} --enable-fan-curves true"
        ]) [ "performance" "balanced" ];
      };
    };
}
