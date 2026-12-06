/*
  Idle lock and idle hint for the desktops' Wayland sessions (niri on
  amy/som/vit via ./default.nix; Plasma on joy, which imports this file
  alone): swayidle in the desktop user's session
    - locks the screen after 10 min without input (`loginctl
      lock-session`: on niri swayidle's own `lock` handler runs swaylock,
      the Super+Alt+L locker, also before sleep; on Plasma KDE's locker
      answers it);
    - sets logind's IdleHint after 60 min without input (`idlehint`), so
      `loginctl show-session <s> -p IdleHint -p IdleSinceHint` tells
      whether the user is away. The nightly deploy (../infra-space/auto-deploy)
      reboots a laptop only when its session is idle and it is night there.
  niri has no idle daemon of its own and noctalia's lock-before-suspend
  stays off (../noctalia/layout.nix: it raced swaylock), so this is the
  only one there.
*/
{
  config,
  lib,
  pkgs,
  ...
}:
let
  niri = config.services.spaces.niri.enable or false;
  plasma = config.services.desktopManager.plasma6.enable or false;
  swaylock = "${pkgs.swaylock}/bin/swaylock -f";
  lockSession = "${pkgs.systemd}/bin/loginctl lock-session";
in
{
  config = lib.mkIf (niri || plasma) {
    systemd.user.services.desktop-idle = {
      description = "Idle lock (10 min) and logind idle hint (60 min) for the Wayland session";
      partOf = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      wantedBy = [ "graphical-session.target" ];
      # only in a session whose environment carries the Wayland socket
      unitConfig.ConditionEnvironment = "WAYLAND_DISPLAY";
      serviceConfig = {
        ExecStart = lib.escapeShellArgs (
          [
            "${pkgs.swayidle}/bin/swayidle"
            "-w"
            "timeout"
            "600"
            lockSession
            "idlehint"
            "3600"
          ]
          ++ lib.optionals niri [
            "before-sleep"
            swaylock
            "lock"
            swaylock
          ]
        );
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}
