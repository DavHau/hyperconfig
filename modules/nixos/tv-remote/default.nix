/*
  The living-room TV (TCL C755 "Smart TV Pro", Google TV 14) fully
  remote-controlled by Home Assistant on cm-pi, and through it by the
  untrusted voice agent: open/close apps, switch inputs, remote keys,
  volume, status. Power on/off stays the IR template switch `switch.tv`
  (hand-managed configuration.yaml); the TV's mains plug
  (`switch.smartplug1`) is never part of this.

  Mechanism: adb over the LAN (192.168.8.204:5555, static lease on the
  Beryl) with HA's OWN key (generator tv-remote-adbkey, ./home-assistant.nix),
  driven by ./tv_control.py, which accepts only fixed actions with
  arguments checked against tables (installed launcher apps, the input
  ids below, a key list; tv_play's title is free text that only ever
  reaches the search endpoints and, reduced to letters, one quoted word).
  Not HA's `androidtv` integration: its
  `androidtv.adb_command` action runs any shell command on the TV and
  every HA user can call every action (the voice agent's non-admin token
  included); `androidtv_remote` cannot switch inputs or stop apps.

  Playing (./tv_play.py, script tv_play): a spoken title, or something
  popular without one, starts in Nuvio (films, series) or SmartTube
  (YouTube) and the answer says whether it really plays. Titles become ids
  through public search endpoints without a key or account (Cinemeta,
  YouTube). Jellyfin's app has no way to start a title from outside: it
  opens at the search result.

  HA side (./home-assistant.nix): a package (./home-assistant.nix renders
  it to /var/lib/hass/packages/tv_remote.yaml) with
  `shell_command.tv_control` and the scripts tv_open_app, tv_close_app,
  tv_switch_input, tv_press_key, tv_set_volume, tv_status, tv_play, each exposed to
  Assist with EN/DE aliases in the Living Room (./ha_seed.py), so
  any Assist-backed agent (the hermes voice agent) sees them as MCP tools, with
  the scripts' own descriptions (no agent skill).

  One-time step with Dave at the TV: `systemctl start tv-remote-pair` on
  cm-pi, then "Allow USB debugging?" -> tick "Always allow" -> Allow. Until
  then every action answers "TV does not accept this key yet" and nothing
  appears on screen (the helper never offers its public key outside that
  unit). A daily status run (tv-remote-keepalive) keeps the key from
  expiring (Android revokes adb keys unused for 7 days).

  Input ids (dumpsys tv_input, 2026-12): HDMI 1-4 = TvPassThroughService
  HW15-HW18 (CEC: Steam Deck on HDMI 1, the soundbar on HDMI 4/ARC),
  tuner = TunerInputService/HW2, AV = HW3; they live in ./tv_control.py.
*/
{ lib, ... }:
{
  options.hyper.tvRemote = {
    host = lib.mkOption {
      type = lib.types.str;
      default = "192.168.8.204";
      description = "The TV's address (static DHCP lease); adb listens on 5555.";
    };
    apps = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      description = ''
        Package -> spoken names (the first is the label). Installed
        launcher apps without an entry still open by a unique part of
        their package name.
      '';
      default = {
        "com.nuvio.tv" = [ "Nuvio" ];
        "com.netflix.ninja" = [ "Netflix" ];
        "com.google.android.youtube.tv" = [ "YouTube" ];
        "org.smarttube.stable" = [ "SmartTube" "Smart Tube" ];
        "com.amazon.amazonvideo.livingroom" = [ "Prime Video" "Amazon Prime" "Amazon" "Prime" ];
        "com.plexapp.android" = [ "Plex" ];
        "org.jellyfin.androidtv" = [ "Jellyfin" ];
        "org.xbmc.kodi" = [ "Kodi" ];
        "com.lagradost.cloudstream3" = [ "CloudStream" "Cloud Stream" ];
        "org.schabi.newpipe" = [ "NewPipe" "New Pipe" ];
        "org.localsend.localsend_app" = [ "LocalSend" "Local Send" ];
        "com.phlox.tvwebbrowser" = [ "TV Bro" "Browser" "Web Browser" ];
        "com.tcl.browser" = [ "TCL Browser" ];
        "com.android.vending" = [ "Play Store" "Google Play" ];
        "com.aurora.store" = [ "Aurora Store" ];
        "com.surfshark.vpnclient.android" = [ "Surfshark" "VPN" ];
        "org.supertuxkart.stk" = [ "SuperTuxKart" "Super Tux Kart" ];
        "com.android.tv.settings" = [ "Settings" "Einstellungen" ];
        "com.conreo.couchytv" = [ "Home screen" "Launcher" "Startbildschirm" ];
        "com.tcl.tv" = [ "Live TV" "TV input" "Fernsehen" ];
        "com.tcl.dashboard" = [ "TCL Dashboard" ];
      };
    };
    nuvioSources = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "Webtor" ];
      description = ''
        Nuvio add-ons (their names in its stream list) tv_play may pick a
        stream from. Never a torrent add-on ("Local torrent"): those make
        the TV join swarms from the home connection and ask for consent.
      '';
    };
    deny = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # root manager and Dave's own boot helper: never by voice
        "com.philiphall6.resukisu.tcl"
        "com.dave.kxhboot2"
      ];
      description = "Packages the helper never opens or closes.";
    };
  };
}
