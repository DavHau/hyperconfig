# som's half of ./default.nix: a socket for pebble-link's daemon, which has no
# network of its own, forwarded to the bridge on cm-pi. The daemon adds the
# token; the forwarder only passes bytes on.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  socket = "/run/tv-pointer.sock";
  cm-pi = lib.removeSuffix "\n" (
    inputs.clan-core.clanLib.getPublicValue {
      flake = config.clan.core.settings.directory;
      machine = "cm-pi";
      generator = "yggdrasil";
      file = "address";
    }
  );
in
{
  imports = [ ./token.nix ];

  hyper.pebbleLink.instances.dave.pointer = {
    inherit socket;
    token = config.clan.core.vars.generators.tv-pointer-token.files.token.path;
  };

  systemd.sockets.tv-pointer-front = {
    description = "The watch's TV pointer, on its way to cm-pi";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ socket ];
    socketConfig = {
      SocketUser = "pebble-link";
      SocketMode = "0600";
    };
  };
  systemd.services.tv-pointer-front = {
    description = "Forward the watch's TV pointer to cm-pi";
    requires = [ "tv-pointer-front.socket" ];
    after = [ "tv-pointer-front.socket" ];
    serviceConfig = {
      # no brackets: the proxy splits at the last colon and can't resolve "[...]"
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5min ${cm-pi}:${toString (import ./port.nix)}";
      DynamicUser = true;
      IPAddressDeny = "any";
      IPAddressAllow = [ cm-pi ];
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET6"
      ];
      MemoryMax = "64M";
      ProtectHome = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      RestrictRealtime = true;
      UMask = "0077";
      CapabilityBoundingSet = "";
      SystemCallFilter = "@system-service";
    };
  };
}
