# Keeps listed users off the zt-eu sites' routed LANs (Roman's playa and
# casa, ../../../home-networks/sites.nix). Every zt-eu member gets routes to
# them, so without this any local user reaches their devices (ESPHome, Home
# Assistant, the routers' LuCI); mullvad-egress's kill switch does not stop
# it either (it passes 192.168.0.0/16 and fc00::/7, and its uid rule uses
# every non-default route of the main table). The prefixes come from
# home-networks; a listed user's connection to one is refused at once (TCP
# reset, else ICMP admin-prohibited), on any port. Everyone else (root,
# system services, users not listed) is untouched. Its own nftables table:
# no other table's accept can let a listed user's packet past it.
#
# `noLan` goes further for its users: no LAN at all, the host's own one
# included. Refused: every private, CGNAT, ULA and link-local range, the
# yggdrasil overlay (200::/7: every fleet machine's open ports),
# multicast and broadcast, the home LAN's public v6 and its
# router's WAN link (home-networks' publicLanPrefixes) and
# `noLan.prefixes`. Passed: this host's own addresses (its services),
# replies on connections opened from outside (`ct state established`), the
# user's `noLan.allow` destinations, and the internet. sshd, when enabled,
# gives these users no forwarding of any kind (TCP, unix sockets, X11,
# agent, tunnels): defence in depth, as forwarded connections leave with
# the user's uid and meet the same rules. The one exception is
# `noLan.sshLocalForwards.<user>`: local TCP forwarding (-L, -W, -J) to
# exactly those PermitOpen destinations, nothing else. With noLan users
# present, two indirect ways out are closed too: `noLan.relayServices`
# (ollama by default) get IPAddressDeny on the noLan ranges, as a user
# can make them fetch URLs over their loopback API; and
# /etc/qemu/bridge.conf is emptied (qemu-bridge-helper would attach a
# user's tap to a host bridge: raw frames past the uid rules).
#
# Tested by the `zt-eu-lan-guard` flake check (./test.nix).
{ config, lib, ... }:
let
  cfg = config.hyper.ztEuLanGuard;
  net = import ../../../home-networks { inherit lib; };
  uidOf = name: toString config.users.users.${name}.uid;
  uids = map uidOf cfg.refusedUsers;
  isV6 = lib.hasInfix ":";
  v4 = lib.filter (p: !isV6 p) net.routedLanPrefixes;
  v6 = lib.filter isV6 net.routedLanPrefixes;

  extra = cfg.noLan.prefixes ++ net.publicLanPrefixes;
  noLan4 = lib.unique (
    [
      "10.0.0.0/8"
      "100.64.0.0/10"
      "169.254.0.0/16"
      "172.16.0.0/12"
      "192.168.0.0/16"
      # multicast, limited broadcast (subnet broadcasts are in the above)
      "224.0.0.0/4"
      "255.255.255.255/32"
    ]
    ++ lib.filter (p: !isV6 p) extra
  );
  noLan6 = lib.unique (
    [
      "fc00::/7"
      "fe80::/10"
      "ff00::/8"
      # yggdrasil
      "200::/7"
    ]
    ++ lib.filter isV6 extra
  );

  # One allow entry: its destination (and TCP ports, if any) returns before
  # the refusal.
  allowRule =
    a:
    "${if isV6 a.address then "ip6" else "ip"} daddr ${a.address}"
    +
      lib.optionalString (a.ports != [ ])
        " tcp dport { ${lib.concatMapStringsSep ", " toString a.ports} }"
    + " return";
in
{
  options.hyper.ztEuLanGuard = {
    refusedUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Users (static uid required) refused every connection to the zt-eu sites' routed LANs.";
    };
    noLan = {
      users = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Users (static uid required) refused every private, CGNAT, ULA,
          link-local, multicast and yggdrasil destination, the
          home LAN's public v6 and `prefixes`, except this host's own
          addresses and their `allow` entries; no sshd forwarding.
        '';
      };
      prefixes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "2001:db8:1::/64" ];
        description = "Public prefixes that are LAN here too, beyond home-networks' publicLanPrefixes.";
      };
      allow = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.listOf (
            lib.types.submodule {
              options = {
                address = lib.mkOption {
                  type = lib.types.str;
                  description = "IPv4 or IPv6 address or prefix.";
                };
                ports = lib.mkOption {
                  type = lib.types.listOf lib.types.port;
                  default = [ ];
                  description = "These TCP ports only; empty: every port and protocol.";
                };
              };
            }
          )
        );
        default = { };
        description = "Per noLan user: destinations exempt from the refusal.";
      };
      relayServices = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = lib.optional config.services.ollama.enable "ollama";
        defaultText = lib.literalExpression ''lib.optional config.services.ollama.enable "ollama"'';
        example = [ "ollama" ];
        description = ''
          System units a noLan user can make fetch URLs for it (ollama's
          pull through its loopback API): IPAddressDeny on every range
          noLan refuses (not loopback), so they keep the internet but
          relay nothing onto the LAN or the mesh.
        '';
      };
      sshLocalForwards = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.listOf (lib.types.strMatching "[][0-9a-zA-Z.:-]+:([0-9]+|\\*)")
        );
        default = { };
        example = {
          alice = [
            "127.0.0.1:*"
            "[::1]:*"
          ];
        };
        description = ''
          Per noLan user: the only destinations sshd forwards to for it
          (sshd's PermitOpen, `host:port`, port `*` for any; sshd compares
          the host as the client names it, unresolved), local TCP
          forwarding only (-L, -W, -J); every other kind stays off. The
          forwarded connection leaves with the user's uid, so the nftables
          rules above still apply: a destination here also needs an
          `allow` entry unless it is this host's own address.
        '';
      };
    };
  };

  config = lib.mkIf (cfg.refusedUsers != [ ] || cfg.noLan.users != [ ]) {
    assertions =
      map (name: {
        assertion = config.users.users ? ${name} && config.users.users.${name}.uid != null;
        message = "hyper.ztEuLanGuard: '${name}' needs a static uid (nftables matches numbers).";
      }) (cfg.refusedUsers ++ cfg.noLan.users)
      ++ map (name: {
        assertion = lib.elem name cfg.noLan.users;
        message = "hyper.ztEuLanGuard.noLan.allow.${name}: not in noLan.users.";
      }) (lib.attrNames cfg.noLan.allow)
      ++ map (name: {
        assertion = lib.elem name cfg.noLan.users;
        message = "hyper.ztEuLanGuard.noLan.sshLocalForwards.${name}: not in noLan.users.";
      }) (lib.attrNames cfg.noLan.sshLocalForwards)
      ++ map (name: {
        # genAttrs below would create an empty unit for a typo
        assertion = config.systemd.services.${name}.serviceConfig ? ExecStart;
        message = "hyper.ztEuLanGuard.noLan.relayServices: no unit ${name}.service.";
      }) cfg.noLan.relayServices
      ++ lib.optionals (cfg.noLan.users != [ ]) [
        {
          # Its API on loopback fetches any URL (`ollama pull`) as a
          # service the guard does not cover.
          assertion = !config.services.ollama.enable || lib.elem "ollama" cfg.noLan.relayServices;
          message = "hyper.ztEuLanGuard: ollama runs next to noLan users; add it to noLan.relayServices.";
        }
        {
          # qemu-bridge-helper (setcap, runnable by anyone; microvm.nix's
          # host module installs it with `allow all`) would put a noLan
          # user's tap on a host bridge: raw frames onto the LAN, past
          # the uid rules.
          assertion =
            lib.all (l: l == "" || lib.hasPrefix "#" l) (
              map lib.trim (lib.splitString "\n" (config.environment.etc."qemu/bridge.conf".text or ""))
            );
          message = "hyper.ztEuLanGuard: /etc/qemu/bridge.conf allows a bridge while noLan users exist; restrict qemu-bridge-helper to root first.";
        }
      ];

    # No bridge for qemu-bridge-helper (see the assertion): above
    # microvm.nix's mkDefault `allow all`, below a host's own setting
    # (libvirtd's allowedBridges), which the assertion then reports.
    environment.etc."qemu/bridge.conf".text = lib.mkIf (cfg.noLan.users != [ ]) (lib.mkOverride 900 "");

    systemd.services = lib.genAttrs cfg.noLan.relayServices (_: {
      serviceConfig.IPAddressDeny = noLan4 ++ noLan6;
    });

    networking.nftables.enable = true;
    networking.nftables.tables.zt-eu-lan-guard = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          ${lib.optionalString (
            uids != [ ]
          ) "meta skuid { ${lib.concatStringsSep ", " uids} } jump guarded"}
          ${lib.concatMapStringsSep "\n  " (
            name: "meta skuid ${uidOf name} jump nolan_${uidOf name}"
          ) cfg.noLan.users}
        }
        chain guarded {
          ${lib.optionalString (v4 != [ ]) "ip daddr { ${lib.concatStringsSep ", " v4} } jump refuse"}
          ${lib.optionalString (v6 != [ ]) "ip6 daddr { ${lib.concatStringsSep ", " v6} } jump refuse"}
        }
      ''
      + lib.concatMapStrings (name: ''
        chain nolan_${uidOf name} {
          fib daddr type local return
          ct state established return
          ${lib.concatMapStringsSep "\n  " allowRule (cfg.noLan.allow.${name} or [ ])}
          ip daddr { ${lib.concatStringsSep ", " noLan4} } jump refuse
          ip6 daddr { ${lib.concatStringsSep ", " noLan6} } jump refuse
        }
      '') cfg.noLan.users
      + ''
        chain refuse {
          meta l4proto tcp reject with tcp reset
          reject with icmpx admin-prohibited
        }
      '';
    };

    # Forwarded connections already leave with the user's uid (sshd's
    # session process runs as the user) and meet the rules above; this
    # keeps -L/-R/-D, unix-socket, X11, agent forwarding and tunnels off
    # for these accounts anyway, but for their sshLocalForwards (local TCP
    # to exactly those destinations). Each user's own Match block, ahead
    # of any later one (sshd takes the first value it gets per keyword).
    services.openssh.extraConfig =
      let
        forwards = name: cfg.noLan.sshLocalForwards.${name} or [ ];
        block =
          name:
          if forwards name == [ ] then
            ''
              Match User ${name}
                DisableForwarding yes
                PermitTunnel no
                PermitListen none
                PermitOpen none
            ''
          else
            ''
              Match User ${name}
                AllowTcpForwarding local
                PermitOpen ${lib.concatStringsSep " " (forwards name)}
                AllowStreamLocalForwarding no
                AllowAgentForwarding no
                X11Forwarding no
                PermitTunnel no
                PermitListen none
            '';
      in
      lib.mkIf (cfg.noLan.users != [ ]) (
        lib.mkAfter (lib.concatMapStrings block cfg.noLan.users + "Match all\n")
      );
  };
}
