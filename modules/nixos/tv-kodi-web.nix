# Password of Kodi's web server (user `kodi`, port 8080) on the
# living-room TV (TCL C755, 192.168.8.204). Kodi keeps it in its own
# guisettings.xml on the TV (set over adb); clients are Kore on Dave's
# phone (typed once, or configured over adb) and possibly Home Assistant
# later. Nothing on a fleet machine reads it at runtime, so it is never
# deployed: read it with
#     clan vars get som tv-kodi-web/password
# Generated randomly; the current value was imported with `clan vars set`
# from the copy the TV was configured with. Regenerating means writing the
# new value into Kodi's settings on the TV and into every client.
{ pkgs, ... }:
{
  clan.core.vars.generators.tv-kodi-web = {
    files.password.deploy = false;
    runtimeInputs = [ pkgs.coreutils ];
    script = ''
      head -c 18 /dev/urandom | base64 | tr -d '/+=\n' > "$out"/password
    '';
  };
}
