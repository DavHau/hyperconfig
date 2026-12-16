/*
  Idle lock for the desktops' Wayland sessions (niri on amy/som/vit via
  ./default.nix; Plasma on joy, which imports this file alone): swayidle
  in the desktop user's session locks the screen after 10 min without
  input (`loginctl lock-session`: on niri swayidle's own `lock` handler
  runs swaylock, the Super+Alt+L locker, also before sleep; on Plasma
  KDE's locker answers it).
  niri has no idle daemon of its own and noctalia's lock-before-suspend
  stays off (../noctalia/layout.nix: it raced swaylock), so this is the
  only one there.

  swaylock runs with -e (--ignore-empty-password): an Enter on an empty
  field (e.g. the key pressed to wake the screen) is ignored instead of
  costing a failed PAM round with pam_unix's ~2 s fail delay. On amy most
  unlocks after a resume began with a failed attempt (journal, Dec 2026);
  -e covers only the empty-Enter share of those (stray letters still
  fail; Escape clears the field). It also means an empty Enter can't
  start a fingerprint-only check. Note for later: pam_fprintd runs first
  on every submitted password, so once a finger is enrolled a typed
  password waits for the fingerprint timeout (swaylock #61); bound it then
  with pam_fprintd's max-tries/timeout.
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
  swaylock = "${pkgs.swaylock}/bin/swaylock -f -e";
  lockSession = "${pkgs.systemd}/bin/loginctl lock-session";
in
{
  config = lib.mkIf (niri || plasma) {
    systemd.user.services.desktop-idle = {
      description = "Idle lock (10 min) for the Wayland session";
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
