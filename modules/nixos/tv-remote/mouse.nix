# STOPGAP until the proper pointer remote: the watch app "TV Mouse" moves the
# TV's selection by tilting the arm. The app is Pebble Mouse (MIT, ./mouse-app)
# with two changes: gestures on from the start, and its phone script talks to
# this relay instead of an Android app.
#
#   watch -> phone script -> wss://tv-mouse.davhau.fyi (som, ./mouse-front.nix)
#         -> yggdrasil -> ./mouse.py here -> adb -> TV
#
# Tilt = arrow keys, double pinch = ok, triple pinch = back. The relay sends
# only keys from ./tv_control.py's table, over one open adb connection, and
# none while the screen is off. Access: a token from clan vars, put into the
# app by ./stamp-mouse.py at install time; only som may connect.
#
# To remove it: this file, ./mouse-front.nix, ./mouse.py, ./test_mouse.py,
# ./stamp-mouse.py, ./mouse-app, their imports on cm-pi and som, `tv-mouse` in
# ../pebble-link/apps, the var tv-mouse-token, and `pebblectl remove "TV Mouse"`.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  bp = pkgs.buildPackages;
  packages = ps: [
    ps.adb-shell
    ps.aiohttp
    ps.cryptography
  ];
  som = lib.removeSuffix "\n" (
    inputs.clan-core.clanLib.getPublicValue {
      flake = config.clan.core.settings.directory;
      machine = "som";
      generator = "yggdrasil";
      file = "address";
    }
  );
  relay = pkgs.runCommand "tv-mouse-relay" { nativeBuildInputs = [ (bp.python3.withPackages packages) ]; } ''
    cp ${./tv_control.py} tv_control.py
    cp ${./tv_play.py} tv_play.py # imported by tv_control.py
    cp ${./mouse.py} mouse.py
    cp ${./test_mouse.py} test_mouse.py
    PYTHONDONTWRITEBYTECODE=1 python3 test_mouse.py
    install -Dt $out tv_control.py tv_play.py mouse.py
  '';
  settings = pkgs.writeText "tv-mouse.json" (builtins.toJSON { inherit (config.hyper.tvRemote) host; });
  vars = config.clan.core.vars.generators;
  port = import ./mouse-port.nix;
in
{
  # the unit has a copy
  clan.core.vars.generators.tv-remote-adbkey.files.key.restartUnits = [ "tv-mouse.service" ];

  clan.core.vars.generators.tv-mouse-token = {
    files.token.restartUnits = [ "tv-mouse.service" ];
    runtimeInputs = [
      bp.openssl
      bp.coreutils
    ];
    script = ''
      openssl rand -hex 32 | tr -d '\n' > "$out"/token
    '';
  };

  networking.firewall.interfaces.ygg.allowedTCPPorts = [ port ]; # from som only: IPAddressAllow

  systemd.services.tv-mouse = {
    description = "Arrow keys for the living-room TV from the watch app TV Mouse";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${(pkgs.python3.withPackages packages).interpreter} ${relay}/mouse.py ${settings} ${toString port}";
      LoadCredential = [
        "adbkey:${vars.tv-remote-adbkey.files.key.path}"
        "token:${vars.tv-mouse-token.files.token.path}"
      ];
      DynamicUser = true;
      Restart = "always";
      RestartSec = 2;
      MemoryMax = "128M";
      TasksMax = 32;
      UMask = "0077";
      IPAddressDeny = "any";
      IPAddressAllow = [
        som
        config.hyper.tvRemote.host
      ];
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      ProtectHome = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      RestrictNamespaces = true;
      RestrictRealtime = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
      SystemCallFilter = "@system-service";
    };
  };
}
