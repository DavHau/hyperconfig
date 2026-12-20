# NAT-PMP port forwarding of a tunnel's provider (`tunnels.<name>.portForward`,
# ./egress.nix), e.g. ProtonVPN's P2P servers.
#
# mullvad-egress-<name>-portforward (a oneshot, ./portforward.sh; its timer
# every 30 s) asks the gateway inside the tunnel for a mapping (lifetime
# 60 s, the provider's maximum), UDP and TCP,
# as the tunnel's user `portForward.user` (root would take the host's route,
# which ./egress.nix's `gateways` chain refuses). ProtonVPN answers a request
# for private port 0 with one port P, the same for UDP and TCP, forwarded
# unchanged (public P -> 10.2.0.2:P); it stays the same while the device keeps
# renewing and may change after a lapse. The service then:
#   - writes P to `portFile` (/run/mullvad-egress-<name>-portforward/port,
#     world-readable: a port number), read by the consumers at start;
#   - keeps P in the nftables set `forwarded` of table
#     mullvad-egress-<name>-inbound, re-added every round (a ruleset reload
#     empties it; nftables.service's start and reload start a round):
#     new connections in through the tunnel's interface are dropped unless
#     to P (TCP or UDP); nixos-fw accepts what passes;
#   - try-restarts `portForward.restartUnits` when P changes (first P
#     included), so their listeners move to it.
# A round retries for up to a minute (a tunnel just (re)created needs its
# handshake and the provider a moment before mappings work); with the tunnel
# down it then fails and P stays what it was (or unset).
#
# Only the consumer that listens on P gets inbound connections: nothing else
# on this host is meant to bind P, and every other port is closed on the
# tunnel's interface.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.mullvadEgress;
  forwarded = lib.filterAttrs (
    _: t: t.portForward.enable && (t.users != [ ] || t.sources != [ ]) && t.addresses != [ ]
  ) cfg.tunnels;
  # Seconds a round keeps retrying before it fails: a tunnel (re)created by
  # a switch or at boot gets mappings only once networkd has configured it
  # (before that natpmpc's send fails: "sendpublicaddressrequest returned
  # -10"), its handshake is done and the provider's NAT-PMP answers, so the
  # round that nftables' start/reload pulls in must not fail the switch.
  retryFor = 60;
  # the tunnel's IPv4 address: the one the provider forwards to
  addr4 = t: lib.head (lib.splitString "/" (lib.head (lib.filter (a: !lib.hasInfix ":" a) t.addresses)));

  script = pkgs.writeShellApplication {
    name = "mullvad-egress-portforward";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnused
      pkgs.libnatpmp
      pkgs.nftables
      pkgs.util-linux
      pkgs.wireguard-tools
      config.systemd.package
    ];
    text = builtins.readFile ./portforward.sh;
  };
in
{
  config = lib.mkIf (forwarded != { }) {
    assertions = lib.mapAttrsToList (name: t: {
      assertion = lib.elem t.portForward.user t.users;
      message = "hyper.mullvadEgress.tunnels.${name}.portForward.user must be one of the tunnel's users (the gateway is reached only through the tunnel).";
    }) forwarded;

    networking.nftables.tables = lib.mapAttrs' (
      name: t:
      lib.nameValuePair "mullvad-egress-${name}-inbound" {
        family = "inet";
        content = ''
          set forwarded {
            type inet_proto . inet_service
          }
          # before nixos-fw: a drop here is final, nixos-fw's accept below
          # only lets in what passed: new connections only to the tunnel's
          # IPv4 address on the forwarded port (the provider forwards
          # nothing else; IPv6 is NATed without forwarding)
          chain input {
            type filter hook input priority filter - 1; policy accept;
            iifname "${t.interface}" ct state { new, untracked } ip daddr != ${addr4 t} counter drop
            iifname "${t.interface}" ct state { new, untracked } meta nfproto ipv6 counter drop
            iifname "${t.interface}" ct state { new, untracked } meta l4proto . th dport != @forwarded counter drop
          }
          # nothing from the provider's side is routed on (LAN, containers)
          chain forward {
            type filter hook forward priority filter - 1; policy accept;
            iifname "${t.interface}" ct state { new, untracked } counter drop
          }
        '';
      }
    ) forwarded;
    networking.firewall.extraInputRules = lib.concatMapStrings (t: ''
      iifname "${t.interface}" ip daddr ${addr4 t} meta l4proto { tcp, udp } accept
    '') (lib.attrValues forwarded);

    # A ruleset (re)load (`flush ruleset`) empties the set: refill it at once.

    systemd.timers = lib.mapAttrs' (
      name: _:
      lib.nameValuePair "mullvad-egress-${name}-portforward" {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "30s";
          # well below the mapping's 60 s lifetime: a round that needs
          # a few tries still renews in time
          OnUnitActiveSec = "30s";
          AccuracySec = "1s";
        };
      }
    ) forwarded;

    systemd.services = {
      # Start: the rounds are wanted by nftables.service (below); reload:
      nftables.serviceConfig.ExecReload = lib.mkAfter (
        map (
          # "-": a refused job must not fail the firewall reload
          n: "-${config.systemd.package}/bin/systemctl start --no-block mullvad-egress-${n}-portforward.service"
        ) (lib.attrNames forwarded)
      );
    }
    // lib.mapAttrs' (
      name: t:
      lib.nameValuePair "mullvad-egress-${name}-portforward" {
        description = "Renew the NAT-PMP port forwarding of the tunnel ${t.interface}";
        after = [
          "systemd-networkd.service"
          "nftables.service"
        ];
        # every start of nftables.service pulls in a round
        wantedBy = [ "nftables.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe script)
            t.portForward.gateway
            t.portForward.user
            "inet mullvad-egress-${name}-inbound forwarded"
            t.portForward.portFile
            (lib.concatMapStringsSep " " (u: "${u}.service") t.portForward.restartUnits)
            t.interface
            (toString retryFor)
            (lib.optionalString (t.fallback != null) "/var/lib/mullvad-egress-${name}-failover/fallback")
            "/var/lib/mullvad-egress-${name}-failover/searching"
          ];
          RuntimeDirectory = "mullvad-egress-${name}-portforward";
          RuntimeDirectoryMode = "0755";
          # consumers read the port at their start, also across a restart
          RuntimeDirectoryPreserve = "yes";
          # the last try starts before retryFor ends and takes up to 2 x 8 s
          TimeoutStartSec = "${toString (retryFor + 30)}s";
          # root for nft and systemctl; natpmpc runs as the tunnel's user
          CapabilityBoundingSet = [
            "CAP_NET_ADMIN"
            "CAP_SETUID"
            "CAP_SETGID"
          ];
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_NETLINK"
            "AF_UNIX"
          ];
        };
      }
    ) forwarded;
  };
}
