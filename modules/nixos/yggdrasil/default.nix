# yggdrasil patched with a no-transit switch (`hyper.yggdrasil.noTransit`)
# and a longer peer timeout (`hyper.yggdrasil.peerTimeout`). A no-transit
# node carries only its own traffic and never forwards other nodes'
# packets. Imported on every machine through the yggdrasil instance
# (modules/flake-parts/nixosConfigurations.nix), which also sets the
# fleet's multicast interfaces (./multicast-interfaces.nix).
#
# Why: yggdrasil is the fleet's one overlay ON TOP of the other VPNs
# (zt-eu, wg-edi, wg-vault, LAN multicast): one
# stable address per machine, peered over every underlay, best link
# picked with fallback. That full mesh also made a roaming laptop on a
# 1 Mbit/s hotspot carry the fleet's traffic. yggdrasil 0.5.x has no
# option against that, so the package is patched:
#
#   - ./ironwood-no-transit.patch (the vendored router,
#     github.com/Arceliar/ironwood/network): `WithNoTransit`. In
#     router.handleTraffic, the one place a traffic packet arriving from
#     a peer is either handed to the local PacketConn or forwarded to the
#     next hop (`_lookup` -> `p.sendTraffic`), a no-transit node delivers
#     packets addressed to it and drops every other packet it
#     did not originate (decided by where the packet came from, a peer,
#     not by its source field, which the sending peer chooses). Routing
#     protocol messages take other paths
#     (peers.go: sig req/res, announce, bloom filter, path
#     lookup/notify/broken) and are untouched, so the node keeps its
#     place in the spanning tree and lookups still pass through it.
#   - ./yggdrasil-no-transit.patch: config key `NoTransit` ->
#     core.NoTransit -> iwn.WithNoTransit, logged at start.
#   - ./ironwood-resume.patch (router._handleResponse): fresh tree
#     coordinates after a laptop's resume, see "Resume" below.
#   - ./ironwood-stale-path.patch: senders find a node that moved in the
#     tree, see "Stale paths" below.
#   All apply with --fuzz=0: upstream drift fails the build (so does
#   ./yggdrasil-peer-timeout.patch, below).
#
# What ironwood does around a no-transit node (read from its source,
# checked in ./test.nix):
#   - A destination that is a direct peer is reached over that link:
#     `_lookup` takes the peer whose tree distance to the destination's
#     coordinates is smallest, and the destination itself has distance
#     0, as long as the sender knows its present coordinates ("Stale
#     paths" below). So a no-transit node still talks to all its peers directly, and
#     two peers of it that are also peered directly never go through it.
#   - Between two nodes WITHOUT a direct link, the next hop is greedy in
#     tree space (strictly closer to the destination, then link cost).
#     If that hop is a no-transit node, the pair is blackholed: ironwood
#     does not route around a hop that drops (a pathBroken
#     would not change the greedy choice either) until the tree itself
#     changes. Hence only machines that peer directly with everyone they
#     talk to may be no-transit (amy, joy: their peers are the whole
#     fleet over zt-eu and wg-edi, so their own traffic never needs
#     transit; nobody needs theirs).
#
# Peer timeout (`hyper.yggdrasil.peerTimeout`, fleet default 15s):
# ./yggdrasil-peer-timeout.patch adds the config key `PeerTimeout` ->
# core.PeerTimeout -> iwn.WithPeerTimeout (an option upstream ironwood
# has but yggdrasil never sets). The router's default is 3 s: a node
# that sends a peer anything but a keepalive sets a 3 s read deadline;
# the peer answers with a keepalive after 1 s if it has nothing else to
# send. On a roaming laptop's weak link (RTT 700 ms, 30 % loss) that
# budget is 0.35 s + 1 s + 0.35 s for the round trip plus ONE TCP
# retransmission (RTO ~1.5 s) and the peering is closed (`read tcp ...
# i/o timeout`), every peering over the same radio at once, both ends
# alike (the far end's close shows as a plain Disconnected). The node
# then has no peers, its paths and tree position are rebuilt from
# scratch, and everything over the mesh stalls although the link
# still carries packets. 15 s covers three retransmissions in a row
# (1.5 + 3 + 6 s); a 6 s dropout with 5 % loss after it can still exceed
# it (4 of 40 in VMs, peered again 4-16 s later). The cost: a peering
# that is really gone is noticed 12 s later than upstream, and ironwood
# does not move traffic to a parallel peering to the same node before
# then (`_lookup` ranks them by priority, then by a latency that only
# updates every few minutes), so traffic over a link that has died is
# lost for up to 15 s.
# Fleet-wide, as each end applies its own value (a mixed fleet is safe:
# nothing about it goes over the wire). Checked in
# ./test-peer-timeout.nix (netem link).
#
# One peering per neighbour and underlay (./peers.nix, and
# ./yggdrasil-multicast-one-peering.patch in src/multicast): upstream,
# two nodes that hear each other's beacons both call and both calls
# stay up. Patched: a node never calls a neighbour it already has an up
# peering with on that interface (either direction); of two new
# neighbours only the smaller key calls at once, the other after 30 s
# of beacons without a peering (one-way beacons, a failing call, an
# unpatched neighbour). Static peers: ./peers.nix.
#
# Resume (./ironwood-resume.patch, checked in ./test-resume.nix): after
# amy woke from a suspend, the mesh could not reach her for 5-8 min
# although her peerings were back within a minute. A node's tree
# coordinates are the ports its ancestors gave it; its parent allocates
# the port (lowest free index) per peering node and frees it when the
# last peering to that node drops. During the suspend the parent drops
# the laptop, and another node may take its port. On resume a new
# peering to the parent comes up while a zombie one (TCP not yet timed
# out, 15 s peer timeout) still exists, so the router never sees the
# parent leave: it re-sends its stored sig request, the parent answers
# with the NEW port, and upstream drops that answer because one (with
# the old port) is already stored. The laptop keeps announcing the dead
# port, every node routes its traffic there (a blackhole, or to the
# node now holding the port), and its path lookups carry the wrong
# return coordinates, until the self-info refresh, a 4 min Go timer on
# the monotonic clock (which stood still in the suspend), re-signs
# from the stored stale answer, and the refresh after that from the
# fresh one: two cycles, measured 477 s in the VM test. Patched: an
# answer to the current request whose port differs from the stored one
# replaces it, and an answer from our parent whose port differs from
# our own info schedules the refresh at the next 1 s maintenance (seq
# +1, as the timer would). Nothing changes on the wire; a mixed fleet
# is fine (only the laptop's own router decides its coordinates).
#
# Stale paths (./ironwood-stale-path.patch, checked in
# ./test-stale-path.nix): on 2026-12-29 cm-pi, som and others lost each
# other three times for minutes, directly peered and up. Traffic is routed
# by the destination's tree coordinates, which change with its parent. A
# sender with the old ones sent to where the node had been, below amy;
# amy (no transit) dropped it without the "path broken" that makes a
# sender look again, and every packet arriving from the moved node reset
# the 60 s expiry of the sender's old entry. Patched: a packet that
# arrives from a node with other coordinates than we hold, or 5 s of
# silence from a node we send to, triggers a lookup (at most one per 1 s
# / 5 s), and only packets with the coordinates we hold extend the expiry.
# That is enough on the sending machine alone, whatever the others run. A
# no-transit node also answers "path broken" when nobody is nearer to the
# coordinates than itself. Nothing changes on the wire.
#
# Who may peer (./yggdrasil-peer-keys.patch, ./allowed-keys.nix): fleet keys
# only, on every interface.
#
# Transport (measured 2026-11-28 in VMs, two nodes, one link, this
# package; idle = tcpdump bytes on the link per peering at rest, both
# directions):
#                 idle B/s  clean Mbit/s  25ms+1%loss  350ms+5%loss
#   tcp             3.7       458-535       5.8-7.3     0.07-0.16
#   tls             4.1       361-526       6.0-11.0    0.13-0.24
#   quic (UDP)      8.6       312-335       5.0-6.3     0.06-0.14
# QUIC costs twice the idle bytes (quic-go keepalive every 20 s plus
# ACKs on top of ironwood's own), is the slowest on every link, and
# gains nothing on loss: ironwood carries one stream per peering and
# loses its 15 s read deadline the same way. Every underlay here
# (zerotier, wireguard) is already an encrypted UDP tunnel, so the
# peering's own TLS is redundant too. Hence tcp for static peers; the
# multicast peerings stay tls:// (yggdrasil hardcodes the scheme: the
# key is pinned in the URL; ~0.4 B/s more than tcp). The peer-timeout
# dropout scenario (3x 6 s of total loss on the 350 ms/5 % link, 15 s
# timeout): tcp and quic 0 disconnects, tls 1 in one run (one run each,
# so perhaps chance, see "Peer timeout"); a 40 s cut reconnected in 6 s
# (tcp) vs 18 s (tls, quic).
#
# The package is used on every machine (one build); without the options
# it behaves exactly as upstream (but for the multicast deduplication).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.yggdrasil;
in
{
  imports = [ ./peers.nix ./allowed-keys.nix ];

  options.hyper.yggdrasil.noTransit = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Never forward other nodes' yggdrasil traffic (patched yggdrasil,
      see this file's header). Only for machines with a direct peering to
      every machine they talk to: a pair whose greedy path runs through a
      no-transit node is cut off until the tree changes.
    '';
  };

  options.hyper.yggdrasil.peerTimeout = lib.mkOption {
    # whole seconds or minutes, at least 1s: yggdrasil refuses to start
    # on anything shorter, on every machine at once
    type = lib.types.nullOr (lib.types.strMatching "[1-9][0-9]*(s|m)");
    default = "15s";
    description = ''
      How long a peering may stay without an answer to traffic sent on it
      before yggdrasil closes it (whole seconds or minutes, e.g. "15s"; patched
      yggdrasil, see this file's header). null: upstream's 3s, which tears
      down every peering of a machine on a lossy high-latency link.
    '';
  };

  config = {
    services.yggdrasil.package = pkgs.yggdrasil.overrideAttrs (old: {
      passthru = (old.passthru or { }) // {
        hyperNoTransit = true;
        hyperPeerTimeout = true;
        hyperPeerKeys = true;
      };
      postPatch = (old.postPatch or "") + ''
        patch -p1 --fuzz=0 --forward < ${./yggdrasil-no-transit.patch}
        patch -p1 --fuzz=0 --forward < ${./yggdrasil-peer-timeout.patch}
        patch -p1 --fuzz=0 --forward < ${./yggdrasil-multicast-one-peering.patch}
        patch -p1 --fuzz=0 --forward < ${./yggdrasil-peer-keys.patch}
      '';
      # The vendor dir is copied from goModules in configurePhase.
      postConfigure = (old.postConfigure or "") + ''
        chmod -R u+w vendor/github.com/Arceliar/ironwood
        patch -p1 --fuzz=0 --forward -d vendor/github.com/Arceliar/ironwood \
          < ${./ironwood-no-transit.patch}
        patch -p1 --fuzz=0 --forward -d vendor/github.com/Arceliar/ironwood \
          < ${./ironwood-resume.patch}
        patch -p1 --fuzz=0 --forward -d vendor/github.com/Arceliar/ironwood \
          < ${./ironwood-stale-path.patch}
      '';
    });
    # Plain TCP listeners: 6443 is open to the internet on edi and, through
    # sgp's IPv4 forward (../ipv4-forward.nix), on som (why: ../common.nix,
    # net.mptcp.enabled). Set here too so that a live switch restarts
    # yggdrasil without Multipath TCP, whatever the sysctl's timing.
    systemd.services.yggdrasil.environment.GODEBUG = "multipathtcp=0";
    services.yggdrasil.settings = lib.mkMerge [
      (lib.mkIf cfg.noTransit { NoTransit = true; })
      (lib.mkIf (cfg.peerTimeout != null) { PeerTimeout = cfg.peerTimeout; })
    ];
    # yggdrasil ignores unknown config keys: an unpatched package (forced
    # elsewhere) would silently carry transit again.
    assertions = [
      {
        assertion = cfg.noTransit -> config.services.yggdrasil.package.hyperNoTransit or false;
        message = "hyper.yggdrasil.noTransit needs the patched yggdrasil package (modules/nixos/yggdrasil)";
      }
      {
        assertion =
          cfg.peerTimeout != null -> config.services.yggdrasil.package.hyperPeerTimeout or false;
        message = "hyper.yggdrasil.peerTimeout needs the patched yggdrasil package (modules/nixos/yggdrasil)";
      }
    ];
  };
}
