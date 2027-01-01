# Selected users reach the internet only through a Mullvad WireGuard tunnel;
# the rest of the host keeps its normal route. Clan wiring and the pinned
# Singapore relays are in ./default.nix; ./test.nix exercises this file.
#
# Tunnels: `tunnels.<name>`, each its own device (key; Mullvad's, or
# another provider's: `resolver`, `gateways`, ./portforward.nix), interface,
# routing table, kill switch, rules check and failover, so a relay that
# refuses one device's key (Mullvad does that to a high packet rate) cuts
# only that tunnel's users. The top-level options (users, addresses,
# privateKeyFile, relays, sources, restartOnExitChange) are aliases of
# `tunnels.default`: wg-mullvad, table 51830, and the unit and nftables
# names below. Another tunnel's are suffixed with its name
# (mullvad-egress-<name>-failover, table inet mullvad-egress-<name>). A
# user belongs to one tunnel. Shared by all: directPrefixes (their 5999
# rules hang off the default tunnel's link), tunnelOnly, and ./dns.nix's
# resolver, which is itself a user of the default tunnel: another tunnel's
# users resolve through the default one.
#
# Routing, after tailscale's rules (5210-5270) so its tailnet stays direct
# (the names are the default tunnel's; another tunnel has the same pair for
# its own uids, with its own table and interface):
#   5999  to <directPrefixes>  lookup main    every user; others use main anyway
#   6000  uid X  lookup main suppress_prefixlength 0
#                              LAN, meshes, ygg: any route but a default
#   6001  uid X  lookup 51830  default dev wg-mullvad, v4 and v6
# networkd removes these rules with the tunnel's link, and the listed users
# then fall through to the main table. The nftables output chain below is
# the kill switch: a listed user's packet to a public address leaves through
# its tunnel's interface or is refused, and its DNS (port 53/853) off the tunnel may
# only go to ./dns.nix's 127.0.0.153. Residual: loopback resolvers on other
# ports stay reachable, which only software pointed at them explicitly
# would use.
#
# The kernel sends some packets without the socket's uid: the last ACK of a
# connection closed here first, the reset or ICMP error for a closed port,
# what a closed socket still retransmits (data included) once the tunnel's
# rules are gone. No rule by uid sees them, and the main table routes them
# out the uplink. The `strays` chains go by their source instead: a tunnel's
# addresses leave through a tunnel or not at all. The peer does not
# get them (it never did: off the tunnel they carried the wrong address) and
# times out its side of the closed connection by itself.
#
# The rules must not get lost while the link stays up: without its 6000
# rule a user's LAN/mesh/ygg traffic goes into the tunnel (2026-12-12: an
# agent lost vit.d for a day), without 6001 it has no internet (the kill
# switch refuses the uplink). The Mullvad app's daemon did exactly that:
# at every start and stop it deletes the first rule per family matching
# its own `lookup main suppress_prefixlength 0`, i.e. one of our 6000
# rules (hence the assertion against services.mullvad-vpn). Any other
# loss is caught by mullvad-egress-rules-check (./rules-check.sh): after
# networkd starts and every 3 minutes it compares the rules with the
# kernel and has networkd reconfigure the link if one is missing.
#
# Failover (./failover.sh, every 2 min, per tunnel): no handshake for 5 min
# moves the peer on, trying the other relays 15 s each in one run: those
# not recently dead for this tunnel's key first (Mullvad refuses a key
# per relay), the one another tunnel is on last. The relay last seen
# answering is saved (/var/lib/mullvad-egress[-<name>]-failover/relay)
# and put back after every networkd start, restart and reload
# (failover-restore), which would otherwise reset the peer to the
# .netdev's relays[0] at every deploy. Once a new relay answers it restarts,
# on the tunnel that carries it, the tunnel's resolver (unbound keeps the
# dead path's upstream marked down for minutes) and the units in
# `restartOnExitChange`: software that learned its network from the old
# exit and does not recover by itself (a DHT crawler's emptied routing
# table); those also in `portForward.restartUnits` are left to the port
# forwarder, which restarts them once on the new server's port. A
# restart that fails, or a run killed mid-way, leaves the units
# not yet restarted in the marker, and the next run restarts those.
# A handshake alone is not enough (`probe`): every run also fetches a few
# public HTTPS addresses as root through the tunnel, IPv4 and IPv6 (any
# one answering passes a family), and a relay passing only one family is
# degraded: searches prefer relays passing both, and two such runs in a
# row on the current relay start a search for a better one (at most one
# per hour, backing off to 8 h; the users never move to the fallback for
# it). The probes use their own table (`probe.table`, table + 100; rule
# 5990: uid 0, oif the tunnel), which keeps the tunnel's default routes
# while its users are on the fallback.
#
# `fallback` (a tunnel's last resort, e.g. ProtonVPN -> the Mullvad
# crawler): the fallback tunnel's link carries a third rule per user of
# the falling-back tunnel,
#   6002  uid X  lookup <fallback's table>
# which applies only while the user's own table (6001) has no default
# route. The failover removes those routes when no relay of the list
# answered in a run (and keeps them out after networkd restores them:
# failover-restore and every check run), and puts them back once one
# answers; both directions restart the resolver and restartOnExitChange
# (back onto a relay of a port-forwarding tunnel, the port forwarder
# restarts its own restartUnits on the new port instead).
# The kill switch lets the users out through either tunnel's interface
# (and to either tunnel's relays for the handshakes), never the uplink;
# their resolver gets the fallback's in-tunnel resolver as a second
# upstream, each reachable only through its own tunnel. Inbound
# (portForward) exists only on the tunnel itself: its rounds skip while
# on the fallback. With both links down nothing leaves. Known limits: on
# the fallback the users' packet rate counts against the fallback's key
# (Mullvad refuses keys for high rates: the crawler tunnel exists for
# that rate anyway), and a failover of the fallback tunnel itself does not
# restart this tunnel's resolver and restartOnExitChange (the resolver
# retries its upstream within minutes; the next return to this tunnel
# restarts them).
#
# `sources` (interfaces, e.g. a container's host-side veth) do the same for
# traffic this host forwards: the same two rules with `iif <interface>`
# instead of `uid X` (6000/6001), and the forward chain is their kill
# switch (public destinations only through wg-mullvad, DNS never off it).
# Their DNS (port 53, to whichever server, this host's stub included) is
# redirected to Mullvad's in-tunnel resolver (./dns.nix's upstream); what
# leaves through the tunnel is masqueraded to its addresses and MSS-clamped
# to its MTU. What this host itself does for such a container stays
# direct: its nix-daemon's fetches (the daemon is root, not a listed user)
# and anything else the container reaches on this host's own addresses
# (local delivery, never forwarded). The packets' interface decides, so a
# container cannot leave the rules by spoofing its source address. The
# routing rules match every forwarded packet from the interface, replies
# included: meant for containers that get no forwarded inbound connections
# (../spaces/host.nix drops them; this host's proxies reach the guest
# locally). A confined space's destination filter lets the redirected DNS
# through (../spaces/host.nix, `ct status dnat`).
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.mullvadEgress;
  opts = options.hyper.mullvadEgress;

  # A tunnel is set up once it has users or sources, or is the `fallback`
  # of such a tunnel (its link must be up to take them over).
  used = lib.filterAttrs (_: t: t.users != [ ] || t.sources != [ ]) cfg.tunnels;
  fallbackTargets = lib.filter (f: f != null) (map (t: t.fallback) (lib.attrValues used));
  active = lib.filterAttrs (n: t: t.users != [ ] || t.sources != [ ] || lib.elem n fallbackTargets) cfg.tunnels;
  allUsers = lib.concatMap (t: t.users) (lib.attrValues active);
  allUids = map (name: config.users.users.${name}.uid) allUsers;

  ipv4Prefixes = lib.filter (p: !lib.hasInfix ":" p) cfg.directPrefixes;
  ipv6Prefixes = lib.filter (lib.hasInfix ":") cfg.directPrefixes;

  # Destinations a listed user may still reach off the tunnel: what is never
  # routed to the internet anyway, plus directPrefixes. 200::/7 is
  # yggdrasil.
  direct4 = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "224.0.0.0/4"
    "255.255.255.255"
  ]
  ++ ipv4Prefixes;
  direct6 = [
    "::1"
    "fc00::/7"
    "fe80::/10"
    "ff00::/8"
    "200::/7"
  ]
  ++ ipv6Prefixes;

  # The only DNS a tunneled uid may ask off the tunnel: its tunnel's
  # resolver (`dnsAddress`: ./dns.nix's shared unbound, or the tunnel's own).
  # user -> address, for ./dns.nix and the loopback rule below.
  dnsAddressOf = lib.listToAttrs (
    lib.concatMap (t: map (u: lib.nameValuePair u t.dnsAddress) t.users) (lib.attrValues active)
  );

  # What a source may reach off the tunnel: direct4/6 without multicast
  # and broadcast, which a container has no business sending through
  # this host (link-local stays: it never leaves the veth anyway).
  forwardDirect4 = lib.subtractLists [ "224.0.0.0/4" "255.255.255.255" ] direct4;
  forwardDirect6 = lib.subtractLists [ "ff00::/8" ] direct6;

  # tunnelOnly by uid: "<uid>" -> its units' listeners (address:port),
  # for the nftables loopback rule. A unit whose user is not a tunneled
  # one with a uid is the assertion's to report.
  loopbackUids = lib.foldlAttrs (
    acc: name: listeners:
    let
      user = config.systemd.services.${name}.serviceConfig.User or null;
      uid = if user != null then config.users.users.${user}.uid or null else null;
    in
    if uid == null then acc else acc // { ${toString uid} = lib.unique ((acc.${toString uid} or [ ]) ++ listeners); }
  ) { } cfg.tunnelOnly;

  # uid (string) -> its tunnel's resolver address
  uidDns = lib.mapAttrs' (u: a: lib.nameValuePair (toString config.users.users.${u}.uid) a) dnsAddressOf;

  # directPrefixes' 5999 rules hang off one link: the default tunnel's, or
  # (without it) the first active one. Twice would be one rule twice.
  # Known gap: with that link down and another tunnel up, the other
  # tunnel's uids lose the direct route to directPrefixes and send it into
  # their tunnel (reachability, not a leak).
  prefixOwner =
    if active ? default then
      "default"
    else if active != { } then
      lib.head (lib.attrNames active)
    else
      null;

  rulesCheck = pkgs.writeShellApplication {
    name = "mullvad-egress-rules-check";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.iproute2
      config.systemd.package
    ];
    text = builtins.readFile ./rules-check.sh;
  };

  failover = pkgs.writeShellApplication {
    name = "mullvad-egress-failover";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.wireguard-tools
      pkgs.gawk
      pkgs.gnugrep
      pkgs.iproute2
      pkgs.util-linux
      config.systemd.package
    ];
    text = builtins.readFile ./failover.sh;
  };

  # Units to restart on an exit change: as the option, and their check.
  unitNameRe = "[A-Za-z0-9_][A-Za-z0-9@_.:-]*";
  isUnitName = n: builtins.match unitNameRe n != null && !lib.hasSuffix "@" n;

  relayType = lib.types.submodule {
    options = {
      endpoint = lib.mkOption {
        type = lib.types.str;
        description = "host:port";
      };
      publicKey = lib.mkOption { type = lib.types.str; };
      v4Only = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "The relay is known to pass no IPv6 through the tunnel (measured): the failover tries it only after the relays not so marked (./failover.sh, FAILOVER_V4ONLY).";
      };
    };
  };

  # The per-tunnel options; the top-level ones of the same name are the
  # default tunnel's (header).
  tunnelOptions = {
    users = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Users (static uid required) whose traffic may leave only through this tunnel; each in one tunnel only. The top-level `hyper.mullvadEgress.users` holds only what was set there (users that modules put into `tunnels.<name>.users` directly, e.g. via `crawler`, are not in it); the module's internal allUsers covers every tunnel.";
    };
    addresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Tunnel addresses Mullvad assigned to the device. Empty (not yet
        registered): no tunnel, and the users get no internet at all.
      '';
    };
    privateKeyFile = lib.mkOption {
      type = lib.types.str;
      description = "WireGuard private key of the registered device, readable by systemd-network.";
    };
    relays = lib.mkOption {
      type = lib.types.nonEmptyListOf relayType;
      description = "Relays in failover order; the first is the .netdev's, used until the failover has seen one answer (then the saved one, put back after every networkd start).";
    };
    sources = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ve-agave-fleet" ];
      description = ''
        Container host-side veths (`ve-*`) whose forwarded traffic
        may leave only through the tunnel, its DNS redirected to Mullvad's
        resolver (see the header). This host's own connections on their
        behalf (nix-daemon fetches) stay direct.
      '';
    };
    gateways = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.2.0.1" ];
      description = "The provider's addresses inside the tunnel (its resolver, NAT-PMP gateway): nobody reaches them but through this tunnel.";
    };
    probe = lib.mkOption {
      default = { };
      description = ''
        The failover's data-path check (./failover.sh): every run fetches
        these URLs as root through the tunnel (its probe table, below);
        a family passes when any of its URLs answers. A relay that
        handshakes but passes no IPv6 (or IPv4) is degraded: the
        failover prefers relays passing both. Empty lists: handshake only.
        Defaults: Cloudflare, Quad9 and Google's public resolvers over
        HTTPS (stable anycast addresses, no DNS needed).
      '';
      type = lib.types.submodule {
        options = {
          ipv4 = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "https://1.1.1.1/"
              "https://9.9.9.9/"
              "https://8.8.8.8/"
            ];
          };
          ipv6 = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "https://[2606:4700:4700::1111]/"
              "https://[2620:fe::fe]/"
              "https://[2001:4860:4860::8888]/"
            ];
          };
          table = lib.mkOption {
            type = lib.types.nullOr lib.types.ints.positive;
            default = null;
            example = 51932;
            description = "Routing table of the probes (default: the tunnel's table + 100); it holds the tunnel's default routes even while its users are on the fallback.";
          };
        };
      };
    };
    restartOnExitChange = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "bitmagnet" ];
      description = ''
        System units (names without `.service`) that this tunnel's
        failover restarts (try-restart: only if running) after it moved
        the tunnel to another relay and that relay answered: the exit
        address changed under them. For peer-to-peer software that learns
        its own public address from its peers (a DHT node's routing table,
        contacts and tokens bound to the old exit) and never recovers by
        itself. The default tunnel's failover also restarts
        mullvad-egress-dns first whenever ./dns.nix is imported, even with
        this list empty (the resolver every tunnel's users ask goes
        through it). A restart that fails stays pending for the next run
        (./failover.sh), which retries it only if the unit is still
        running (try-restart); a unit left failed is up to its own
        Restart= and shows in `systemctl --failed`.
      '';
    };
  };

  # Everything of one tunnel. `name` "default" keeps the historic names
  # (wg-mullvad, mullvad-egress-failover, table inet mullvad-egress).
  perTunnel =
    name: t:
    let
      sfx = lib.optionalString (name != "default") "-${name}";
      unit = what: "mullvad-egress${sfx}-${what}";
      iface = t.interface;
      table = t.table;
      uids = map (u: config.users.users.${u}.uid) t.users;
      prefixes = lib.optionals (name == prefixOwner) cfg.directPrefixes;
      sources = lib.concatMapStringsSep ", " (i: ''"${i}"'') t.sources;
      first = lib.head t.relays;
      registered = t.addresses != [ ];

      # WireGuard's encrypted packets still carry the sending socket's uid, so
      # the kill switch must let them reach the relays over the uplink.
      gw4 = lib.filter (a: !lib.hasInfix ":" a) t.gateways;
      gw6 = lib.filter (lib.hasInfix ":") t.gateways;

      # `strays` (header): this tunnel's addresses, and the interfaces they
      # may leave through: its users' (the fallback's included: the address
      # is wrong there, but it is no uplink), and those of a tunnel that has
      # one of them too (a provider may give every device the same)
      bareAddresses = tt: map (a: lib.head (lib.splitString "/" a)) tt.addresses;
      addrs4 = lib.filter (a: !lib.hasInfix ":" a) (bareAddresses t);
      addrs6 = lib.filter (lib.hasInfix ":") (bareAddresses t);
      strayIfaceSet = lib.concatMapStringsSep ", " (i: ''"${i}"'') (
        lib.unique (
          lib.concatMap (o: o.egressInterfaces) (
            lib.filter (o: lib.intersectLists (bareAddresses t) (bareAddresses o) != [ ]) (lib.attrValues active)
          )
        )
      );

      endpointsOf =
        n: tt:
        map (
          r:
          let
            m = builtins.match "([0-9.]+):([0-9]+)" r.endpoint;
          in
          assert lib.assertMsg (m != null) "hyper.mullvadEgress.tunnels.${n}.relays: ${r.endpoint} is not IPv4 host:port";
          "${lib.elemAt m 0} . ${lib.elemAt m 1}"
        ) tt.relays;
      # with a fallback, its relays too: the fallback's encrypted packets
      # may carry this tunnel's users' uids just the same
      relayEndpoints = lib.unique (
        endpointsOf name t ++ lib.optionals (t.fallback != null) (endpointsOf t.fallback cfg.tunnels.${t.fallback})
      );

      # The rules below as `ip rule show` filters, one per line:
      # <family> <priority> <selector...> table <table> <suppress 0|->.
      # ./rules-check.sh compares them with the kernel.
      ruleLines =
        let
          both = sel: prio: tbl: sup: [
            "-4 ${toString prio} ${sel} table ${tbl} ${sup}"
            "-6 ${toString prio} ${sel} table ${tbl} ${sup}"
          ];
          pair = sel: both sel 6000 "main" "0" ++ both sel 6001 (toString table) "-";
        in
        lib.optionals probing (both "uidrange 0-0 oif ${iface}" 5990 (toString probeTable) "-")
        ++ map (p: "${if lib.hasInfix ":" p then "-6" else "-4"} 5999 to ${p} table main -") prefixes
        ++ lib.concatMap (uid: pair "uidrange ${toString uid}-${toString uid}") uids
        ++ lib.concatMap (i: pair "iif ${i}") t.sources
        ++ lib.concatMap (uid: both "uidrange ${toString uid}-${toString uid}" 6002 (toString table) "-") fallbackUids;
      expectedRules = pkgs.writeText "mullvad-egress${sfx}-rules" (lib.concatLines ruleLines);

      # Users of the tunnels whose `fallback` this one is: their 6002 rules
      # hang off this link (they point into this table) and are looked up
      # only once their own table has no default route (./failover.sh).
      fallbackUids = lib.concatMap (s: map (u: config.users.users.${u}.uid) s.users) (
        lib.attrValues (lib.filterAttrs (_: s: s.fallback == name) used)
      );
      # this tunnel's own fallback, if any
      fb = if t.fallback != null then cfg.tunnels.${t.fallback} else null;
      # the interfaces this tunnel's users may leave through
      egressIfaces = [ iface ] ++ lib.optional (fb != null) fb.interface;
      egressIfaceSet = lib.concatMapStringsSep ", " (i: ''"${i}"'') egressIfaces;
      # the fallback's in-tunnel resolver (./dns.nix adds it to this
      # tunnel's own resolver as a second upstream)
      fbUpstream = cfg.fallbackUpstreamOf.${name} or [ ];
      fbUpstream4 = lib.filter (a: !lib.hasInfix ":" a) fbUpstream;
      fbUpstream6 = lib.filter (lib.hasInfix ":") fbUpstream;

      # the failover's restarts: the tunnel's resolver first (the shared
      # one rides the default tunnel), then restartOnExitChange
      resolverUnits =
        lib.optional (name == "default" && config.systemd.services ? mullvad-egress-dns) "mullvad-egress-dns"
        ++ lib.optional (config.systemd.services ? "mullvad-egress-${name}-dns") "mullvad-egress-${name}-dns";
      restartUnits = resolverUnits ++ t.restartOnExitChange;
      hasFailover = registered && (lib.length t.relays > 1 || fb != null);
      # the failover's data-path probes (./failover.sh): root's sockets
      # bound to the interface use the probe table, which keeps the
      # tunnel's default routes while its users are on the fallback (and
      # gives IPv6 a route at all: a bound IPv6 socket finds none in main)
      probing = hasFailover && (t.probe.ipv4 != [ ] || t.probe.ipv6 != [ ]);
      probeTable = if t.probe.table != null then t.probe.table else table + 100;
      hasV6 = lib.any (lib.hasInfix ":") t.addresses;

      # ./failover.sh's two modes share the state directory: the relay
      # last seen answering and the relays recently dead for this key.
      failoverCmd =
        mode:
        lib.escapeShellArgs (
          [
            (lib.getExe failover)
            mode
            iface
            (lib.concatMapStringsSep " " (u: "${u}.service") restartUnits)
            # the other tunnels' current relays are tried last (F5: two
            # tunnels on one relay only if nothing else answers)
            (lib.concatStringsSep " " (lib.remove iface cfg.interfaces))
          ]
          ++ lib.concatMap (r: [
            r.publicKey
            r.endpoint
          ]) t.relays
        );
      failoverService = {
        Type = "oneshot";
        StateDirectory = unit "failover";
        # ./failover.sh's fallback: this table loses its default routes
        # while no relay answers
        Environment =
          lib.optionals (fb != null) [
            "FAILOVER_TABLE=${toString table}"
            "FAILOVER_FALLBACK=${fb.interface}"
          ]
          # (quoted: systemd splits an unquoted Environment= at spaces)
          ++ lib.optionals probing [
            (builtins.toJSON "FAILOVER_PROBE4=${toString t.probe.ipv4}")
            (builtins.toJSON "FAILOVER_PROBE6=${lib.optionalString hasV6 (toString t.probe.ipv6)}")
            "FAILOVER_PROBE_TABLE=${toString probeTable}"
          ]
          ++ lib.optional (resolverUnits != [ ]) (
            builtins.toJSON "FAILOVER_RESOLVER_UNITS=${toString (map (u: "${u}.service") resolverUnits)}"
          )
          ++ lib.optional (lib.any (r: r.v4Only) t.relays) (
            builtins.toJSON "FAILOVER_V4ONLY=${toString (map (r: r.publicKey) (lib.filter (r: r.v4Only) t.relays))}"
          )
          # restarted by the port forwarder on its new port instead, when
          # the tunnel moves onto a relay (./failover.sh)
          ++ lib.optional (t.portForward.enable && t.portForward.restartUnits != [ ]) (
            builtins.toJSON "FAILOVER_PORT_UNITS=${lib.concatMapStringsSep " " (u: "${u}.service") t.portForward.restartUnits}"
          );
      };
    in
    {
        assertions = [
          {
            assertion = t.table != null && t.interface != null && lib.stringLength t.interface <= 15;
            message = "hyper.mullvadEgress.tunnels.${name}: needs `table` and an `interface` of at most 15 characters.";
          }
          {
            assertion =
              t.fallback == null
              || (
                t.fallback != name
                && cfg.tunnels ? ${t.fallback}
                && cfg.tunnels.${t.fallback}.fallback == null
                && cfg.tunnels.${t.fallback}.addresses != [ ]
                && t.sources == [ ]
              );
            message = "hyper.mullvadEgress.tunnels.${name}.fallback: must name another registered tunnel without a fallback of its own, and the tunnel may have no `sources`.";
          }
        ]
        ++ map (interface: {
          # a container's host-side veth (nspawn: ve-<name>, IFNAMSIZ)
          assertion = builtins.match "ve-[A-Za-z0-9_.-]+" interface != null && lib.stringLength interface <= 15;
          message = "hyper.mullvadEgress.tunnels.${name}.sources: '${interface}' is not a container veth name (ve-*, at most 15 characters).";
        }) t.sources
        ++ map (u: {
          assertion = config.systemd.services ? ${u} && isUnitName u;
          message = "hyper.mullvadEgress.tunnels.${name}.restartOnExitChange: '${u}' is not a system unit name (without .service, no template).";
        }) t.restartOnExitChange;

        nftables."mullvad-egress${sfx}" = {
          family = "inet";
          content =
            # The provider's in-tunnel addresses (resolver, NAT-PMP) are
            # private ones the kill switch lets through off the tunnel:
            # for everyone, only through it (with it down they would go
            # out the uplink in clear).
            lib.optionalString (t.gateways != [ ]) ''
              chain gateways {
                type filter hook output priority filter; policy accept;
                ${lib.optionalString (gw4 != [ ]) ''ip daddr { ${lib.concatStringsSep ", " gw4} } oifname != "${iface}" reject with icmpx no-route''}
                ${lib.optionalString (gw6 != [ ]) ''ip6 daddr { ${lib.concatStringsSep ", " gw6} } oifname != "${iface}" reject with icmpx no-route''}
              }
            ''
            # packets without a uid, by their source (header)
            + lib.optionalString registered (
              let
                rules = lib.concatStringsSep "\n  " (
                  lib.optional (addrs4 != [ ]) ''ip saddr { ${lib.concatStringsSep ", " addrs4} } oifname != { "lo", ${strayIfaceSet} } counter drop''
                  ++ lib.optional (addrs6 != [ ]) ''ip6 saddr { ${lib.concatStringsSep ", " addrs6} } oifname != { "lo", ${strayIfaceSet} } counter drop''
                );
              in
              ''
                chain strays {
                  type filter hook output priority filter; policy accept;
                  ${rules}
                }

                # This host's IPv4 ICMP errors about a packet that came back for
                # a masqueraded container get the tunnel's address only here.
                chain strays-nat {
                  type filter hook postrouting priority srcnat + 1; policy accept;
                  ${rules}
                }
              ''
            )
            + lib.optionalString (uids != [ ]) ''
              chain output {
                type filter hook output priority filter; policy accept;
                meta skuid { ${lib.concatMapStringsSep ", " toString uids} } jump tunneled
              }

              chain tunneled {
                # DNS (53, DoT 853) off the tunnel only to its resolver (dnsAddress):
                # resolved's stub (127.0.0.53/54, DNSStubListenerExtra),
                # dnscrypt-proxy (127.0.5.3), the LAN router or tailscale's
                # 100.100.100.100 would answer over the host's path. Before
                # the loopback accept; through ${iface} (unbound's own
                # forwards, a tunneled dig @1.1.1.1) is the tunnel, untouched.
                meta l4proto { tcp, udp } th dport { 53, 853 } oifname != { ${egressIfaceSet} } ip daddr != ${t.dnsAddress} reject with icmpx port-unreachable
                meta l4proto { tcp, udp } th dport { 53, 853 } oifname != { ${egressIfaceSet} } meta nfproto ipv6 reject with icmpx port-unreachable
                ${lib.optionalString (fb != null) ''
                  # the fallback's resolver only through the fallback (and
                  # this tunnel's through this one: the gateways chain), so
                  # the resolver's other upstream fails at once
                  ${lib.optionalString (fbUpstream4 != [ ]) ''ip daddr { ${lib.concatStringsSep ", " fbUpstream4} } oifname "${iface}" reject with icmpx no-route''}
                  ${lib.optionalString (fbUpstream6 != [ ]) ''ip6 daddr { ${lib.concatStringsSep ", " fbUpstream6} } oifname "${iface}" reject with icmpx no-route''}
                ''}
                oifname { "lo", ${egressIfaceSet} } accept
                ip daddr . udp dport { ${lib.concatStringsSep ", " relayEndpoints} } accept
                ip daddr { ${lib.concatStringsSep ", " direct4} } accept
                ip6 daddr { ${lib.concatStringsSep ", " direct6} } accept
                reject with icmpx no-route
              }
            ''
            + lib.optionalString (t.sources != [ ]) ''

              # sources: the forwarded twin of `tunneled`
              chain forward {
                type filter hook forward priority filter; policy accept;
                iifname { ${sources} } jump forwarded
              }

              chain forwarded {
                meta l4proto { tcp, udp } th dport { 53, 853 } oifname != "${iface}" reject with icmpx port-unreachable
                oifname "${iface}" accept
                ip daddr { ${lib.concatStringsSep ", " forwardDirect4} } accept
                ip6 daddr { ${lib.concatStringsSep ", " forwardDirect6} } accept
                reject with icmpx no-route
              }

              # Their DNS, to whatever server, goes to Mullvad's resolver
              # in the tunnel (with the tunnel down, `forwarded` refuses it).
              chain dns-redirect {
                type nat hook prerouting priority dstnat; policy accept;
                iifname { ${sources} } meta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 dnat ip to ${cfg.dns.upstream.v4}
                iifname { ${sources} } meta nfproto ipv6 meta l4proto { tcp, udp } th dport 53 dnat ip6 to ${cfg.dns.upstream.v6}
              }

              chain tunnel-nat {
                type nat hook postrouting priority srcnat; policy accept;
                iifname { ${sources} } oifname "${iface}" masquerade
              }

              # The tunnel's MTU (1380) is below the veth's 1500.
              chain tunnel-mss {
                type filter hook forward priority mangle; policy accept;
                iifname { ${sources} } oifname "${iface}" tcp flags syn tcp option maxseg size set rt mtu
                iifname "${iface}" oifname { ${sources} } tcp flags syn tcp option maxseg size set rt mtu
              }
            '';
        };

        netdevs = lib.optionalAttrs registered { "50-${iface}" = {
          netdevConfig = {
            Name = iface;
            Kind = "wireguard";
            # Mullvad's own default: room for PPPoE and an IPv6 outer header.
            MTUBytes = "1380";
          };
          wireguardConfig.PrivateKeyFile = t.privateKeyFile;
          wireguardPeers = [
            {
              PublicKey = first.publicKey;
              Endpoint = first.endpoint;
              AllowedIPs = [
                "0.0.0.0/0"
                "::/0"
              ];
              RouteTable = table;
              # Keeps the NAT mapping open and, by forcing a handshake every
              # two minutes, tells the failover timer the relay is alive.
              PersistentKeepalive = 25;
            }
          ];
        }; };

        networks = lib.optionalAttrs registered { "50-${iface}" = {
          matchConfig.Name = iface;
          address = t.addresses;
          networkConfig.LinkLocalAddressing = "no";
          linkConfig.RequiredForOnline = "no";
          # the failover's probe table (above): the tunnel's default routes,
          # which ./failover.sh never removes
          routes = lib.optionals probing (
            [
              {
                Destination = "0.0.0.0/0";
                Table = probeTable;
              }
            ]
            ++ lib.optional hasV6 {
              Destination = "::/0";
              Table = probeTable;
            }
          );
          routingPolicyRules =
            # root's sockets bound to the tunnel (the failover's probes)
            lib.optional probing {
              User = 0;
              OutgoingInterface = iface;
              Table = probeTable;
              Priority = 5990;
              Family = "both";
            }
            ++
            map (prefix: {
              To = prefix;
              Table = "main";
              Priority = 5999;
            }) prefixes
            ++ lib.concatMap (uid: [
              {
                User = uid;
                Table = "main";
                SuppressPrefixLength = 0;
                Priority = 6000;
                Family = "both";
              }
              {
                User = uid;
                Table = table;
                Priority = 6001;
                Family = "both";
              }
            ]) uids
            ++ lib.concatMap (interface: [
              {
                IncomingInterface = interface;
                Table = "main";
                SuppressPrefixLength = 0;
                Priority = 6000;
                Family = "both";
              }
              {
                IncomingInterface = interface;
                Table = table;
                Priority = 6001;
                Family = "both";
              }
            ]) t.sources
            # the users of tunnels falling back to this one, after their
            # own 6001 (looked up only while their table has no route)
            ++ map (uid: {
              User = uid;
              Table = table;
              Priority = 6002;
              Family = "both";
            }) fallbackUids;
        }; };

        # Replies inside the tunnel come from internet addresses that the
        # main table routes elsewhere; strict reverse-path checks (kernel and
        # nixos-fw) would drop them. WireGuard already authenticates them.
        sysctl = lib.optionalAttrs registered { "net.ipv4.conf.${iface}.rp_filter" = 2; };
        rpRules = lib.optionalString registered ''
          iifname "${iface}" accept
        '';

        # Self-check of the rules above (see the header): after networkd
        # starts and every few minutes, a missing rule gets the link
        # reconfigured, logged at err. Missing rules never leak (the kill
        # switch holds); they cut the users off the LAN/meshes (6000) or
        # the internet (6001).
        services = lib.optionalAttrs registered {
        ${unit "rules-check"} = {
          description = "Restore missing routing rules of the Mullvad tunnel ${iface}";
          after = [ "systemd-networkd.service" ];
          wantedBy = [ "systemd-networkd.service" ];
          # `networkctl reconfigure` only re-applies the .network (addresses,
          # routes, rules), never the .netdev: the peer the failover
          # chose with `wg set` stays (systemd 262: wireguard_set_interface()
          # runs only when a NetDev is (re)loaded, i.e. at networkd start or
          # `networkctl reload` of a changed .netdev). The test asserts it.
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe rulesCheck} ${iface} ${expectedRules}";
            # 60 s for the link to settle + 30 s after the reconfigure.
            TimeoutStartSec = "3min";
            # Reads rules over netlink and asks networkd over its varlink
            # socket, which trusts uid 0 without any capability.
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_NETLINK"
            ];
          };
        };
        } // lib.optionalAttrs hasFailover {
        ${unit "failover"} = {
          description = "Switch the Mullvad tunnel ${iface} to the next relay when the current one is dead";
          after = [ "systemd-networkd.service" ];
          serviceConfig = failoverService // {
            # its restart marker (./failover.sh), kept between runs
            RuntimeDirectory = unit "failover";
            RuntimeDirectoryPreserve = "yes";
            # per relay up to 15 s for its handshake and 2 x 3 x 4 s per
            # family for the data-path probes, then the restarts
            TimeoutStartSec = "15min";
            ExecStart = failoverCmd "check";
          };
        };
        # networkd puts the .netdev's peer (relays[0]) back at every start
        # (boot, deploys) and may at a reload (a switch reloads networkd
        # when a .network changes: reloadTriggers; `networkctl reload`
        # re-applies a changed .netdev); this puts back the relay the
        # failover last saw answer (./failover.sh restore), as rules-check
        # runs after it.
        # RemainAfterExit + PartOf: a networkd restart restarts it (a
        # finished oneshot would only rerun on start); ReloadPropagatedFrom
        # + ExecReload: a networkd reload reruns it, after networkd's own.
        ${unit "failover-restore"} = {
          description = "Put the Mullvad tunnel ${iface} back on its last live relay after networkd starts or reloads";
          after = [ "systemd-networkd.service" ];
          wantedBy = [ "systemd-networkd.service" ];
          partOf = [ "systemd-networkd.service" ];
          unitConfig.ReloadPropagatedFrom = [ "systemd-networkd.service" ];
          serviceConfig = failoverService // {
            RemainAfterExit = true;
            # up to 600 s for a check run's lock + up to 2 x 30 s (the
            # fallback's route, networkd's peer); a networkd restart during
            # a search waits for it
            TimeoutSec = "12min";
            ExecStart = failoverCmd "restore";
            ExecReload = failoverCmd "restore";
          };
        };
        };
        timers = lib.optionalAttrs registered {
        ${unit "rules-check"} = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "2min";
            OnUnitActiveSec = "3min";
          };
        };
        } // lib.optionalAttrs hasFailover {
        ${unit "failover"} = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "3min";
            OnUnitActiveSec = "2min";
          };
        };
        };
    };
in
{
  options.hyper.mullvadEgress = tunnelOptions // {
    tunnels = lib.mkOption {
      default = { };
      description = ''
        Mullvad tunnels, each its own device (header). `default` is the
        top-level options' (wg-mullvad, table 51830).
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          let
            tcfg = config;
          in
          {
            options = tunnelOptions // {
              interface = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = if name == "default" then "wg-mullvad" else null;
                example = "wg-mv-crawler";
                description = "The tunnel's WireGuard interface (at most 15 characters).";
              };
              table = lib.mkOption {
                type = lib.types.nullOr lib.types.ints.positive;
                default = if name == "default" then 51830 else null;
                example = 51831;
                description = "Routing table of the tunnel's default route; one per tunnel.";
              };
              resolver = lib.mkOption {
                default = null;
                description = ''
                  The tunnel's own resolver (./dns.nix): an unbound on
                  `address`:53 forwarding to `gateways`, run as `user` (one of
                  this tunnel's users). Null: the shared resolver, whose
                  queries leave through the default tunnel.
                '';
                type = lib.types.nullOr (
                  lib.types.submodule {
                    options = {
                      address = lib.mkOption {
                        type = lib.types.strMatching "127\\.[0-9]+\\.[0-9]+\\.[0-9]+";
                        example = "127.0.0.154";
                      };
                      user = lib.mkOption { type = lib.types.str; };
                    };
                  }
                );
              };
              dnsAddress = lib.mkOption {
                type = lib.types.str;
                readOnly = true;
                default = if tcfg.resolver != null then tcfg.resolver.address else "127.0.0.153";
                description = "The resolver this tunnel's users ask (loopback, port 53).";
              };
              fallback = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "crawler";
                description = ''
                  Another tunnel this one's users move to while none of its
                  relays answers (./failover.sh): its table loses its
                  default routes, so their 6002 rules into the fallback's
                  table apply; the kill switch lets them out through either
                  interface, never the uplink. Back as soon as a relay
                  answers. Inbound (portForward) only on this tunnel.
                '';
              };
              egressInterfaces = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                readOnly = true;
                default = [ tcfg.interface ] ++ lib.optional (tcfg.fallback != null) cfg.tunnels.${tcfg.fallback}.interface;
                description = "The interfaces this tunnel's users may leave through: its own and its fallback's (for consumers' own egress filters).";
              };
              portForward = lib.mkOption {
                default = { };
                description = "NAT-PMP port forwarding by the provider (./portforward.nix).";
                type = lib.types.submodule {
                  options = {
                    enable = lib.mkEnableOption "keeping a NAT-PMP mapping of the provider alive";
                    gateway = lib.mkOption {
                      type = lib.types.str;
                      example = "10.2.0.1";
                      description = "NAT-PMP gateway inside the tunnel.";
                    };
                    user = lib.mkOption {
                      type = lib.types.str;
                      description = "One of this tunnel's users, which asks for the mapping.";
                    };
                    restartUnits = lib.mkOption {
                      type = lib.types.listOf lib.types.str;
                      default = [ ];
                      example = [ "podman-webtor" ];
                      description = "System units (without .service) restarted (try-restart) when the forwarded port changes; they read it at start from `portFile`.";
                    };
                    portFile = lib.mkOption {
                      type = lib.types.str;
                      readOnly = true;
                      default = "/run/mullvad-egress-${name}-portforward/port";
                      description = "The forwarded port (the same number outside and inside, TCP and UDP), once known.";
                    };
                  };
                };
              };
            };
          }
        )
      );
    };
    crawler = lib.mkOption {
      type = lib.types.str;
      default = "default";
      example = "crawler";
      description = ''
        The tunnel for high packet-rate users (DHT crawlers, BitTorrent
        clients): their modules put their users and restartOnExitChange
        into `tunnels.<crawler>`. A machine with a crawler device sets it,
        so a key Mullvad refuses for the crawlers' rate cuts only them,
        never the default tunnel's users.
      '';
    };
    torrent = lib.mkOption {
      type = lib.types.str;
      default = cfg.crawler;
      defaultText = lib.literalExpression "config.hyper.mullvadEgress.crawler";
      example = "proton";
      description = ''
        The tunnel BitTorrent clients default to (their modules' `tunnel`
        option: bitmagnet, tribler, webtor), e.g. one whose provider
        forwards a port (`portForward`), so peers can connect in.
      '';
    };
    directPrefixes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Public prefixes every tunnel's users reach directly, bypassing the tunnel.";
    };
    tunnelOnly = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      default = { };
      example = {
        searx = [ "127.0.0.1:8890" ];
      };
      description = ''
        System units of tunneled users (any tunnel) that may reach nothing
        off the tunnel but their own loopback listeners, given as IPv4
        `address:port` (and the tunnel's DNS, ./dns.nix). Two layers:
        - the unit's cgroup: IPAddressDeny on every direct destination
          above (LAN, meshes, the rest of loopback, directPrefixes),
          IPAddressAllow the listed addresses; it checks the remote
          address both ways, so a peer on loopback must connect from a
          listed address too;
        - nftables, by the unit's uid (every process of that user, in the
          unit or not; table mullvad-egress-loopback): on `lo` it may
          open connections only to the listed address:port pairs and to
          the tunnel's DNS (127.0.0.153:53); replies of established
          connections pass (the listener answering its clients); every
          other new connection over `lo` (other loopback services, other
          ports on a listed address, the host's own non-loopback
          addresses) is dropped.
        So the unit reaches only the internet, through the tunnel, its own
        listeners and the tunnel's DNS. Connections *to* the listeners
        are not limited by this (clients send their own packets); who may
        connect is the listener's own gate.
      '';
    };
    dnsAddressOf = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      readOnly = true;
      internal = true;
      default = dnsAddressOf;
      description = "Every tunneled user's resolver address (for ./dns.nix).";
    };
    allUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      internal = true;
      default = allUsers;
      description = "Every active tunnel's users (for ./dns.nix).";
    };
    interfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      internal = true;
      default = map (t: t.interface) (lib.attrValues active);
      description = "Every active tunnel's interface (for ./dns.nix).";
    };
    fallbackUpstreamOf = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      readOnly = true;
      internal = true;
      default = lib.mapAttrs (
        _: t:
        let
          fb = cfg.tunnels.${t.fallback};
        in
        if fb.resolver != null then
          fb.gateways
        else
          [
            cfg.dns.upstream.v4
            cfg.dns.upstream.v6
          ]
      ) (lib.filterAttrs (_: t: t.fallback != null) used);
      description = "Per tunnel with a `fallback`: the fallback's in-tunnel resolver, a second upstream of the tunnel's own resolver (./dns.nix).";
    };
  };

  config = lib.mkMerge (
    [
      # The top-level options are the default tunnel's.
      {
        hyper.mullvadEgress.tunnels.default = {
          inherit (cfg)
            users
            addresses
            sources
            restartOnExitChange
            probe
            ;
          privateKeyFile = lib.mkIf opts.privateKeyFile.isDefined cfg.privateKeyFile;
          relays = lib.mkIf opts.relays.isDefined cfg.relays;
        };
      }
      (lib.mkIf (active != { }) {
        assertions = [
          {
            # Its daemon deletes, at every start and stop, the first rule
            # per family that looks like its own `lookup main
            # suppress_prefixlength 0`: one of our 6000 rules (header).
            assertion = !config.services.mullvad-vpn.enable;
            message = "hyper.mullvadEgress: services.mullvad-vpn's daemon deletes one of the egress' 6000 routing rules whenever it starts or stops; disable the app on this machine.";
          }
          {
            assertion = lib.allUnique allUsers;
            message = "hyper.mullvadEgress: a user is in more than one tunnel: ${toString allUsers}";
          }
          {
            assertion =
              let
                act = lib.attrValues active;
              in
              lib.allUnique (map (t: t.interface) act)
              && lib.allUnique (
                map (t: t.table) act ++ map (t: if t.probe.table != null then t.probe.table else t.table + 100) act
              )
              # nor a kernel table (default/main/local) or tailscale's
              && lib.all (
                t:
                !lib.elem (if t.probe.table != null then t.probe.table else t.table + 100) [
                  52
                  253
                  254
                  255
                ]
              ) act;
            message = "hyper.mullvadEgress.tunnels: two tunnels share an interface or a table (probe tables included: `probe.table`, default table + 100), or a probe table is a reserved one (52, 253-255).";
          }
          {
            assertion = cfg.tunnels ? ${cfg.crawler} && cfg.tunnels ? ${cfg.torrent};
            message = "hyper.mullvadEgress.crawler/torrent: '${cfg.crawler}' or '${cfg.torrent}' names no tunnel.";
          }
        ]
        ++ map (name: {
          assertion = config.users.users ? ${name} && config.users.users.${name}.uid != null;
          message = "hyper.mullvadEgress: user '${name}' needs a static uid (uid rules and nftables match numbers).";
        }) allUsers
        ++ lib.mapAttrsToList (name: listeners: {
          assertion =
            lib.elem (config.systemd.services.${name}.serviceConfig.User or null) allUsers
            && listeners != [ ]
            && lib.all (l: builtins.match "127\\.[0-9]+\\.[0-9]+\\.[0-9]+:[0-9]+" l != null) listeners;
          message = "hyper.mullvadEgress.tunnelOnly.${name}: not a unit of a tunneled user, or a listener that is not IPv4 loopback address:port.";
        }) cfg.tunnelOnly;

        systemd.services = lib.mapAttrs (_: listeners: {
          serviceConfig = {
            IPAddressDeny = direct4 ++ direct6;
            IPAddressAllow = lib.unique (map (l: lib.head (lib.splitString ":" l)) listeners);
          };
        }) cfg.tunnelOnly;

        # tunnelOnly's per-port loopback rule (see the option): one chain
        # per uid, on lo only; everything else is the kill switch
        # below and the cgroup filter above. `ct state established`
        # lets the listener answer its clients; conntrack sees lo.
        networking.nftables.tables.mullvad-egress-loopback = lib.mkIf (loopbackUids != { }) {
          family = "inet";
          content = ''
            chain output {
              type filter hook output priority filter; policy accept;
              ${lib.concatMapStringsSep "\n  " (
                uid: ''oifname "lo" meta skuid ${uid} jump uid_${uid}''
              ) (lib.attrNames loopbackUids)}
            }
          ''
          + lib.concatStrings (
            lib.mapAttrsToList (uid: listeners: ''

              chain uid_${uid} {
                ct state established,related accept
                ip daddr . meta l4proto . th dport { ${
                  lib.concatStringsSep ", " (
                    map (
                      l:
                      let
                        p = lib.splitString ":" l;
                      in
                      "${lib.head p} . tcp . ${lib.last p}"
                    ) listeners
                    ++ [
                      "${uidDns.${uid}} . udp . 53"
                      "${uidDns.${uid}} . tcp . 53"
                    ]
                  )
                } } accept
                counter drop
              }
            '') loopbackUids
          );
        };

        networking.nftables.enable = true;
      })
    ]
    ++ [
      (
        let
          parts = lib.mapAttrsToList perTunnel active;
          merge = key: lib.mkMerge (map (p: p.${key}) parts);
        in
        {
          assertions = lib.concatMap (p: p.assertions) parts;
          networking.nftables.tables = merge "nftables";
          systemd.network.netdevs = merge "netdevs";
          systemd.network.networks = merge "networks";
          boot.kernel.sysctl = merge "sysctl";
          networking.firewall.extraReversePathFilterRules = lib.concatStrings (map (p: p.rpRules) parts);
          systemd.services = merge "services";
          systemd.timers = merge "timers";
        }
      )
    ]
  );
}
