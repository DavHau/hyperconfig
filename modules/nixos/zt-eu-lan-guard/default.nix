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
# `noLan.prefixes`. Passed: replies on connections opened from outside
# (`ct state established`), the user's `noLan.allow` destinations, the
# internet, and on this host's own addresses (loopback included) only:
#   - TCP to a listener of the user's own uid (its own servers),
#   - TCP to `noLan.localPorts` (every noLan user) and
#     `noLan.localPortsFor.<user>`, each answered by its `owner` uid if
#     one is set (any owner otherwise: for privileged ports and daemons
#     without a static uid),
#   - DNS (TCP/UDP 53) and ICMP.
#   (`noLan.allow` does not apply here: local ports go through the above.)
# Everything else local is refused, UDP included: a local server of an
# account with LAN (an ad hoc browser's CDP port, a proxy, a model server
# that pulls URLs) would otherwise relay LAN access for these users.
# Unix sockets are untouched (file permissions decide).
#
# How the owner is checked: netfilter sees the client's uid on its SYN
# and the server's uid only on the SYN-ACK, and conntrack keeps no uid.
# So the client's SYN gives the connection two ct labels (the user's bit,
# its position in `noLan.users`, and bit 126 "a noLan user's local
# connection"), and the server's SYN-ACK is checked against them: its
# socket's uid must be the client's, or the port's owner. Otherwise the
# SYN-ACK is turned into a reset to the server (freeing its half-open
# connection) and the connection labelled 127, and the client's SYN
# retransmit (~1 s later) is reset. A SYN carrying TCP Fast Open data
# (which a server could read before the SYN-ACK) is refused outright.
# A SYN-cookie SYN-ACK (a listener under a SYN flood) has no socket and
# so no uid: owner-checked ports fail closed until the flood ends.
#
# sshd, when enabled, gives these users no forwarding of any kind (TCP, unix sockets, X11,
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
# Every listed user (refusedUsers and noLan.users) gets no subordinate
# uid/gid ranges (/etc/subuid, /etc/subgid; asserted): with them the
# setcap newuidmap lets the user map other uids into a user namespace
# that shares the host's network (`podman run --network=host`, `unshare
# --map-auto`), and a socket opened as such a uid carries it as skuid,
# past every uid rule here. A user namespace without them maps only the
# user's own uid, which netfilter still sees as that uid. Cost: no
# rootless podman/docker for these users on the host (container slots,
# root nspawn, are unaffected); the rootless docker user unit is skipped
# for them, and existing user namespaces keep their maps until their
# processes exit (restart those users' managers at deploy).
#
# Tested by the `zt-eu-lan-guard` flake check (./test.nix).
{ config, lib, ... }:
let
  cfg = config.hyper.ztEuLanGuard;
  net = import ../../../home-networks { inherit lib; };
  uidOf = name: toString config.users.users.${name}.uid;
  guardedUsers = lib.unique (cfg.refusedUsers ++ cfg.noLan.users);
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

  # ct label bits: one per noLan user (its position in noLan.users), and
  # two flags.
  localFlag = "126";
  refusedFlag = "127";
  bitOf = name: toString (lib.lists.findFirstIndex (n: n == name) null cfg.noLan.users);
  ownerUid = o: toString config.users.users.${o}.uid;
  uidMatch = e: if e.dynamicUser then "61184-65519" else ownerUid e.owner;

  # The SYN-ACK's admissions for a list of local ports: owned ones by
  # port . uid, the rest by port; `prefix` narrows them (to one user).
  portRules =
    prefix: entries:
    let
      owned = lib.filter (e: e.owner != null || e.dynamicUser) entries;
      anyOwner = lib.filter (e: e.owner == null && !e.dynamicUser) entries;
    in
    lib.optional (owned != [ ])
      "${prefix}tcp sport . meta skuid { ${
        lib.concatStringsSep ", " (lib.unique (map (e: "${toString e.port} . ${uidMatch e}") owned))
      } } return"
    ++ lib.optional (anyOwner != [ ])
      "${prefix}tcp sport { ${
        lib.concatStringsSep ", " (lib.unique (map (e: toString e.port) anyOwner))
      } } return";

  allLocalPorts = cfg.noLan.localPorts ++ lib.concatLists (lib.attrValues cfg.noLan.localPortsFor);

  localPortType = lib.types.submodule {
    options = {
      port = lib.mkOption {
        type = lib.types.port;
        description = "TCP port on this host's own addresses.";
      };
      owner = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Account (static uid) whose listener must answer; null: any. Null
          only for privileged ports (below 1024) or a daemon without a
          static uid: while the daemon is down, any account could bind an
          unprivileged port and receive these users' connections.
        '';
      };
      dynamicUser = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          The listener is a systemd DynamicUser service: its uid must be in
          systemd's dynamic range (61184-65519), which no login account
          holds. Instead of `owner`.
        '';
      };
    };
  };
  # Everything refused to any guarded user, for consumers that must refuse
  # at least as much (./nix-build-egress.nix).
  refused4 = lib.unique (v4 ++ noLan4);
  refused6 = lib.unique (v6 ++ noLan6);
  buildEgress = config.hyper.nixBuildEgress;
  buildRules = config.networking.nftables.tables.nix-build-egress.content or "";
in
{
  imports = [ ./nix-build-egress.nix ];

  options.hyper.ztEuLanGuard = {
    refusedRanges = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      readOnly = true;
      default = {
        ipv4 = refused4;
        ipv6 = refused6;
      };
      defaultText = lib.literalMD "the routed site LANs and every noLan range";
      description = ''
        Every prefix this guard refuses to some user (`ipv4`, `ipv6`):
        the routed site LANs (refusedUsers) and the noLan ranges, `prefixes`
        and home-networks' publicLanPrefixes included. The nix build users'
        egress filter (./nix-build-egress.nix) refuses at least these.
      '';
    };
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
          home LAN's public v6 and `prefixes`, except their `allow`
          entries; on this host's own addresses only their own
          listeners, `localPorts`, `localPortsFor`, DNS and ICMP; no
          sshd forwarding. At most 126.
        '';
      };
      localPorts = lib.mkOption {
        type = lib.types.listOf localPortType;
        default = [ ];
        example = [
          {
            port = 443;
          }
          {
            port = 8890;
            owner = "searx";
          }
        ];
        description = ''
          TCP ports on this host's own addresses (loopback included) that
          every noLan user may connect to: the shared services they use.
          Its own listeners and DNS need no entry.
        '';
      };
      localPortsFor = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf localPortType);
        default = { };
        description = "Per noLan user: further local TCP ports, as in `localPorts`.";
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
          `allow` entry or, on this host's own addresses, a local-port
          rule (its own listener, `localPorts`, `localPortsFor`).
        '';
      };
    };
  };

  config = lib.mkIf (cfg.refusedUsers != [ ] || cfg.noLan.users != [ ]) {
    # Builds run as build uids, not the asking user's (any user may ask:
    # allowed-users = *), so a fetcher would carry a guarded user's
    # traffic past every uid rule here.
    hyper.nixBuildEgress.enable = true;

    assertions =
      [
        {
          assertion =
            buildEgress.enable
            && config.networking.nftables.enable
            && (config.networking.nftables.tables.nix-build-egress.enable or false);
          message = "hyper.ztEuLanGuard: guarded users need hyper.nixBuildEgress and its nftables table loaded (their builds' fetchers run as build uids).";
        }
      ]
      # Each refused prefix as an element of a rendered set, not just a
      # substring ("10.0.0.0/8" inside "110.0.0.0/8" or a comment).
      ++ map (p: {
        assertion = lib.any (f: lib.hasInfix f buildRules) [
          "{ ${p}, "
          "{ ${p} }"
          ", ${p}, "
          ", ${p} }"
        ];
        message = "hyper.ztEuLanGuard: the nix build egress filter does not refuse ${p}, which the guard refuses.";
      }) (refused4 ++ refused6)
      ++
      map (name: {
        assertion = config.users.users ? ${name} && config.users.users.${name}.uid != null;
        message = "hyper.ztEuLanGuard: '${name}' needs a static uid (nftables matches numbers).";
      }) guardedUsers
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
      ]
      ++ map (name: {
        assertion = lib.elem name cfg.noLan.users;
        message = "hyper.ztEuLanGuard.noLan.localPortsFor.${name}: not in noLan.users.";
      }) (lib.attrNames cfg.noLan.localPortsFor)
      ++ [
        {
          assertion = lib.length cfg.noLan.users <= 126 && lib.allUnique cfg.noLan.users;
          message = "hyper.ztEuLanGuard.noLan.users: at most 126, no duplicates (one ct label bit each).";
        }
      ]
      ++ map (e: {
        assertion = e.owner != null || e.dynamicUser || e.port < 1024;
        message = "hyper.ztEuLanGuard.noLan.localPorts: port ${toString e.port} is unprivileged: set its owner (or dynamicUser).";
      }) allLocalPorts
      ++ map (o: {
        assertion = config.users.users ? ${o} && config.users.users.${o}.uid != null;
        message = "hyper.ztEuLanGuard.noLan.localPorts: owner '${o}' needs a static uid.";
      }) (lib.unique (lib.filter (o: o != null) (map (e: e.owner) allLocalPorts)))
      ++ map (
        name:
        let
          u = config.users.users.${name};
        in
        {
          assertion = !u.autoSubUidGidRange && u.subUidRanges == [ ] && u.subGidRanges == [ ];
          message = "hyper.ztEuLanGuard: '${name}' must have no subuid/subgid ranges (a user namespace mapping them sends packets past the uid rules).";
        }
      ) guardedUsers;

    # No subordinate ids for guarded users (see the header); overrides
    # nixpkgs' mkDefault for normal users, the assertion catches the rest.
    users.users = lib.genAttrs guardedUsers (_: {
      autoSubUidGidRange = false;
    });
    # Rootless docker (vit) needs those ranges: rootlesskit's newuidmap
    # fails and the lingering user unit would end up failed for every
    # guarded user. Conditions of one type are ANDed: none of them.
    systemd.user.services.docker = lib.mkIf config.virtualisation.docker.rootless.enable {
      unitConfig.ConditionUser = map (n: "!${n}") guardedUsers;
    };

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
          ${lib.optionalString (cfg.noLan.users != [ ]) ''
            # The answer (SYN-ACK, or a simultaneous open's SYN) to a noLan
            # user's local TCP connection: who answers decides.
            ct direction reply ct label ${localFlag} tcp flags & syn == syn jump local_answer''}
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
      + lib.optionalString (cfg.noLan.users != [ ]) ''
        chain local_answer {
          ${lib.concatMapStringsSep "\n  " (
            name: "ct label ${bitOf name} meta skuid ${uidOf name} return"
          ) cfg.noLan.users}
          # DNS over TCP (a privileged port: only services allowed to bind
          # one listen there)
          tcp sport 53 return
          ${lib.concatStringsSep "\n  " (portRules "" cfg.noLan.localPorts)}
          ${lib.concatStringsSep "\n  " (
            lib.concatLists (
              lib.mapAttrsToList (
                name: entries: portRules "ct label ${bitOf name} " entries
              ) cfg.noLan.localPortsFor
            )
          )}
          ct label set ${refusedFlag} reject with tcp reset
        }
      ''
      + lib.concatMapStrings (name: ''
        chain nolan_${uidOf name} {
          fib daddr type local goto local_${uidOf name}
          ct state established return
          ${lib.concatMapStringsSep "\n  " allowRule (cfg.noLan.allow.${name} or [ ])}
          ip daddr { ${lib.concatStringsSep ", " noLan4} } jump refuse
          ip6 daddr { ${lib.concatStringsSep ", " noLan6} } jump refuse
        }
        chain local_${uidOf name} {
          ct label ${refusedFlag} jump refuse
          ct state established return
          ct state related meta l4proto { icmp, ipv6-icmp } return
          tcp flags & (fin|syn|rst|ack) == syn tcp option fastopen exists jump refuse
          ct state new tcp flags & (fin|syn|rst|ack) == syn ct label set ${bitOf name} ct label set ${localFlag} return
          meta l4proto { tcp, udp } th dport 53 return
          meta l4proto { icmp, ipv6-icmp } return
          jump refuse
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
