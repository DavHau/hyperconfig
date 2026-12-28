# A small HTTP API on a ZeroTier controller that lets named clients add,
# list and remove their OWN members of one network (./server.py), so a
# person Dave trusts can put their devices on zt-eu without a hyperconfig
# commit or a message to Dave. Used on edi for Roman (./clients.nix, docs
# in his Agave's `zerotier` skill).
#
# Why runtime members are enough: clan's zerotier controller
# (clanServices/zerotier, `zerotier-autoaccept-<instance>`) only POSTs
# `authorized: true` for the fleet's machines and `allowedIds`; it never
# deauthorizes or deletes anyone, and the member records persist in
# /var/lib/zerotier-one/controller.d across deploys and reboots (only the
# network JSON is a store symlink, rewritten at every start).
#
# Boundaries (enforced in ./server.py, tested by ./test.py):
#   - a client changes only members it added itself (its records in the
#     state file); a node another client owns, one already authorized by
#     anyone else, one deauthorized before (a revoked device), the
#     controller itself, `protectedIds` and every fleet machine's zt-eu
#     address are refused;
#   - per client: a member limit and a change rate per hour;
#   - every change and every refused token goes to the journal.
# Exposure: bearer token (clan var, ./tokens.nix) AND source address, both
# per client: the firewall opens the port only on the network's interface
# to the clients' sources, systemd's IPAddressAllow= repeats that, and the
# server checks the token's own sources. The source narrows who can try,
# but a device on the client's own LAN can take its address over (ARP):
# the token (256 bits, root-only where it is delivered) is the control. The process is a DynamicUser
# holding the controller's auth token only as a credential.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.ztMemberApi;
  clients = import ./clients.nix;
  gen = config.clan.core.vars.generators;
  zerotierIpVars = lib.filterAttrs (n: t: t == "directory" && lib.hasPrefix "zerotier-ip-" n && lib.hasSuffix "-${cfg.instance}" n) (
    builtins.readDir "${config.clan.core.settings.directory}/vars/shared"
  );
  fleetIps = lib.mapAttrsToList (
    n: _: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/shared/${n}/ip/value")
  ) zerotierIpVars;
  networkId = lib.trim (
    builtins.readFile "${config.clan.core.settings.directory}/vars/shared/zerotier-network-${cfg.instance}/network-id/value"
  );
  sources = lib.unique (lib.concatMap (c: c.sources) (lib.attrValues clients));
  apiConfig = pkgs.writeText "zt-member-api.json" (
    builtins.toJSON {
      listen = "0.0.0.0";
      inherit (cfg) port;
      network = networkId;
      controller = "http://127.0.0.1:9993";
      authFile = "/run/credentials/zt-member-api.service/zt-auth";
      stateFile = "/var/lib/zt-member-api/members.json";
      inherit (cfg) protectedIds;
      protectedIps = fleetIps;
      clients = lib.mapAttrs (name: c: {
        tokenFile = "/run/credentials/zt-member-api.service/token-${name}";
        inherit (c) sources maxMembers changesPerHour;
      }) clients;
    }
  );
in
{
  imports = [ ./tokens.nix ];

  options.hyper.ztMemberApi = {
    instance = lib.mkOption {
      type = lib.types.str;
      default = "zt-eu";
      description = "The clan zerotier instance whose controller runs here.";
    };
    interface = lib.mkOption {
      type = lib.types.str;
      description = "That network's interface name on the controller (the firewall opens the port there only).";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 9980;
    };
    protectedIds = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-f]{10}");
      default = [ ];
      description = "Node ids no client may ever add or remove (the instance's allowedIds).";
    };
  };

  config = {
    systemd.services.zt-member-api = {
      description = "ZeroTier member API for named clients (${cfg.instance})";
      wantedBy = [ "multi-user.target" ];
      after = [ "zerotierone.service" ];
      wants = [ "zerotierone.service" ];
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 -P ${./server.py} ${apiConfig}";
        DynamicUser = true;
        StateDirectory = "zt-member-api";
        StateDirectoryMode = "0700";
        LoadCredential = [
          "zt-auth:/var/lib/zerotier-one/authtoken.secret"
        ]
        ++ lib.mapAttrsToList (name: _: "token-${name}:${gen."zt-member-api-${name}".files.token.path}") clients;
        Restart = "always";
        RestartSec = 5;
        IPAddressDeny = "any";
        IPAddressAllow = [ "localhost" ] ++ sources;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged @resources" ];
        SystemCallErrorNumber = "EPERM";
        UMask = "0077";
        MemoryMax = "128M";
      };
    };

    networking.firewall.extraCommands = lib.concatMapStrings (s: ''
      iptables -A nixos-fw -i ${cfg.interface} -s ${s} -p tcp --dport ${toString cfg.port} -j nixos-fw-accept
    '') sources;

    assertions = [
      {
        assertion = !config.networking.nftables.enable;
        message = "zt-member-api opens its port with iptables rules (networking.firewall.extraCommands)";
      }
      {
        assertion = lib.all (s: builtins.match "[0-9.]+" s != null) sources;
        message = "zt-member-api: client sources are single IPv4 addresses";
      }
    ];
  };
}
