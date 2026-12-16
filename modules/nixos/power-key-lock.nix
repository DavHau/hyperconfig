# The power button locks the screen instead of suspending (amy).
#
# niri takes the power key from logind by default (an inhibitor) and
# suspends on every press, with no grace period after a resume. On the
# Framework 13 the power button is also what you press to wake it, and the
# press reaches niri as a key event once the system is back: on amy
# (2026-12-16 14:45:53 and 14:46:15) logind logged "Power key pressed
# short" 0.3 s after a lid-open resume and again at a button wake, and both
# times niri asked logind to suspend 0.1-0.2 s later. The screen came on
# and went straight off again, and the second back-to-back suspend (1.3 s
# after a resume, mid Bluetooth reload) is the one the AX210 did not
# survive (./iwlwifi-ax210-firmware.nix).
#
# So niri leaves the key alone (`disable-power-key-handling`) and logind
# handles it: a short press locks the session (nothing happens while
# already locked), a long press still powers off. Suspend stays on the lid
# and on idle.
#
# niri takes logind's power-key inhibitor only when it starts: after the
# switch the key does nothing until Dave's next login (niri restart).
{ lib, ... }:
{
  environment.etc."niri/config-laptop.kdl".text = lib.mkAfter ''
    input {
        disable-power-key-handling
    }
  '';

  services.logind.settings.Login = {
    HandlePowerKey = "lock";
    HandlePowerKeyLongPress = "poweroff";
  };
}
