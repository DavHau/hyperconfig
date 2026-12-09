# vit's fan curve: a quiet low end like the firmware's, capped at 80 %.
# Imported by ./configuration.nix.
{ config, lib, ... }:
{
  # Fan curve (2026-12-09 thermal diagnosis). The cooler is healthy: with
  # both fans at 100 % (~6250 rpm) a fixed 25 W all-core load holds 66 C
  # and 45 W 90 C. Under sustained all-core load the package sits at the
  # 95 C TCC point (TjMax 105 - offset 10) whatever the fans do, and full
  # fan buys only a few W there, so the curve is capped at 80 % (PWM 204,
  # ~5400 rpm on the CPU fan) for noise, as Dave asked. Below ~65 C it
  # stays near the firmware's low speeds so idle/light use is quiet; it
  # ramps from 75 C and reaches the cap at 90 C.
  # Applied to the AC profile (Performance) and Balanced; Quiet (battery)
  # keeps the firmware curve. asusd persists it in
  # /etc/asusd/fan_curves.ron and re-applies it on every profile change;
  # this unit re-asserts it at boot and on switch. Writing curve points
  # resets pwm*_enable to 2 (firmware auto), so the enable step goes last.
  systemd.services.asus-fan-curve =
    let
      # PWM 0-255 (no '%': systemd would read it as a specifier);
      # = 15/20/25/30/40/55/70/80 %.
      curve = "50c:38,60c:51,65c:64,70c:77,75c:102,80c:140,85c:178,90c:204";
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
