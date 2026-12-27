# The watch's arm moves an arrow on the TV: the bridge, on cm-pi beside
# Home Assistant, whose adb key the TV already trusts (../home-assistant.nix).
#
#   watch app (../../pebble-link/apps/tv-pointer) -> phone app -> pebble-link's
#   daemon on som -> ./front.nix -> yggdrasil -> ./tv_pointer.py here
#   -> adb -> ./PointerService.java on the TV
#
# Trust: the messages are untrusted input. They can move the arrow, click,
# scroll and press nine fixed keys, nothing else; each is checked and rewritten
# here. An adb key means a full shell on the TV, so the bridge reaches only the
# TV and som, and takes sessions only with the token of ./token.nix. It never
# offers the public half of the key, so nothing can appear on the TV's screen.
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
  bridge = pkgs.runCommand "tv-pointer" { nativeBuildInputs = [ (bp.python3.withPackages packages) ]; } ''
    cp ${../tv_control.py} tv_control.py
    cp ${../tv_play.py} tv_play.py # imported by tv_control.py
    cp ${./tv_pointer.py} tv_pointer.py
    cp ${./fake_adbd.py} fake_adbd.py
    cp ${./test_tv_pointer.py} test_tv_pointer.py
    PYTHONDONTWRITEBYTECODE=1 python3 -W ignore test_tv_pointer.py
    install -Dt $out tv_control.py tv_play.py tv_pointer.py
  '';
  port = import ./port.nix;
  settings = pkgs.writeText "tv-pointer.json" (
    builtins.toJSON {
      inherit (config.hyper.tvRemote) host;
      # Bytecode for the TV, the same on every build machine
      dex = "${inputs.self.packages.x86_64-linux.tv-pointer-dex}/classes.dex";
      listenPort = port;
    }
  );
  vars = config.clan.core.vars.generators;
in
{
  imports = [ ./token.nix ];

  clan.core.vars.generators.tv-remote-adbkey.files.key.restartUnits = [ "tv-pointer.service" ]; # it has a copy

  networking.firewall.interfaces.ygg.allowedTCPPorts = [ port ]; # from som only: IPAddressAllow

  systemd.services.tv-pointer = {
    description = "Bridge from the watch to the TV's pointer";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${(pkgs.python3.withPackages packages).interpreter} ${bridge}/tv_pointer.py ${settings}";
      LoadCredential = [
        "adbkey:${vars.tv-remote-adbkey.files.key.path}"
        "token:${vars.tv-pointer-token.files.token.path}"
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
