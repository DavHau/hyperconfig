# udev rule that powers the machine off when the discharging battery drops to 0-3%.
{pkgs, ...}: {
  services.udev.extraRules =
  ''
    SUBSYSTEM=="power_supply", ATTR{status}=="Discharging", ATTR{capacity}=="[0-3]", RUN+="${pkgs.systemd}/bin/systemctl poweroff"
  '';
}
