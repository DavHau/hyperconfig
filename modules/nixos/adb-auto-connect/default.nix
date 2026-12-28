/*
  A phone's adb session over Wi-Fi starts only when somebody asks for one.

  Without this, an adb server logs in by itself to each phone it was once
  paired with, as soon as that phone announces Wireless debugging on the
  network (adb's client/transport_mdns.cpp), and holds the session for as
  long as both stay up. Most adb commands start such a server and leave it
  running: a paired agent's one on som held a session on Dave's phone while
  Wireless debugging was on there.

  Explicit `adb connect <address>:<port>` and `adb pair` work as before, and
  mDNS stays on: `adb connect <name>._adb-tls-connect._tcp` and
  `adb mdns services` need it.

  Two ways, each covers what the other can not:
  - nixpkgs' adb carries the setting itself: hermes gives MCP servers (REA)
    and execute_code a stripped environment.
  - The environment, for other copies of adb (an Android SDK's): logins and
    user managers (sessionVariables), units of a user manager that already
    runs (user.conf, read again at a switch), system units, hermes agents.

  Not covered: another copy of adb in execute_code or an MCP server, the
  containers (slots, spaces: own systems), and what already runs at the switch. An old
  server keeps its setting until `adb kill-server`, an old shell or unit hands
  its environment to the next one. Test: ./test.nix.
*/
{ lib, options, ... }:
let
  variables.ADB_MDNS_AUTO_CONNECT = "0";
  environment = lib.concatStringsSep " " (lib.mapAttrsToList (k: v: "${k}=${v}") variables);
in
{
  config = {
    nixpkgs.overlays = [
      (final: prev: {
        android-tools = prev.symlinkJoin {
          inherit (prev.android-tools) name version meta;
          paths = [ prev.android-tools ];
          nativeBuildInputs = [ prev.makeWrapper ];
          postBuild = "wrapProgram $out/bin/adb ${
            lib.concatStringsSep " " (lib.mapAttrsToList (k: v: "--set-default ${k} ${v}") variables)
          }";
        };
      })
    ];
    environment.sessionVariables = variables;
    systemd.settings.Manager.DefaultEnvironment = environment;
    systemd.user.settings.Manager.DefaultEnvironment = environment;
  }
  # The option exists only where hyperhermes' core module is imported.
  // lib.optionalAttrs (options ? services.hyperhermes.environment) {
    services.hyperhermes.environment = variables;
  };
}
