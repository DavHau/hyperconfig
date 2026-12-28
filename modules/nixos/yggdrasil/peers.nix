# One yggdrasil peering per neighbour and underlay (Dave, 2026-11-27).
# Imported by ./default.nix (every machine, via the clan yggdrasil
# instance in modules/flake-parts/nixosConfigurations.nix).
#
# Before: every pair of machines that shares an underlay was peered
# two to four times over it. Live on 2026-11-28 (yggdrasilctl getPeers):
#   - zt-eu: multicast discovery on the zerotier interface (tls:// to
#     fe80::...%zt*) twice (each end calls the other's beacon, both calls
#     stay up) PLUS clan's static tcp:// to the neighbour's zt-eu ULA
#     (fde6:...) twice (each end dials) = 4 peerings per pair;
#   - wg-edi: clan's static tcp://<m>.wg-edi:6443 from both ends = 2;
#   - LAN (br0, wlo1): multicast twice = 2;
#   - plus the static peers that can never come up and retry for ever:
#     som and sgp (not in wg-edi) dial 8 `<m>.wg-edi` names that do not
#     resolve there, everyone dials machines that are off.
#
# Now, one mechanism per underlay:
#   - interfaces yggdrasil's multicast discovery covers (zerotier
#     networks, LANs): multicast only, deduplicated to one peering by
#     ./yggdrasil-multicast-one-peering.patch. Clan's static tcp:// to an
#     address on a zerotier network this machine is in are dropped here
#     (they were the second peering over the same zerotier link;
#     multicast also only calls neighbours that beacon, i.e. are up).
#   - point-to-point underlays multicast can't see (wireguard: wg-edi):
#     clan's static tcp://<m>.<wg instance>, but only from ONE end
#     (`dials` below: hubs dial nobody, roaming machines dial the
#     stationary ones). Dropped where this machine is not in that
#     wireguard instance (the name doesn't resolve there).
#   - anything else (an internet export, extraPeers): kept as is.
# Transport: tcp (static) and tls (multicast: hardcoded by yggdrasil),
# both TCP; see the measurements in ./default.nix's header for why not
# QUIC. The tls:// listener (clan's 6446) is dropped: no peer dials it
# (statics are tcp://, multicast has its own per-interface listener on
# 5400). Clan still opens 6446 in the firewall (a list option can't be
# subtracted from); nothing listens there.
#
# Extra peers: clan's extraPeers or a plain Peers definition (merged
# with clan's here, then filtered); a host's own mkForce on Peers would
# be ignored.
#
# Mixed fleet (a rollout): an old machine still dials and calls
# everyone, so a pair has at least the one peering the old end makes;
# nothing goes over the wire that an old yggdrasil doesn't speak.
{
  config,
  lib,
  options,
  ...
}:
let
  cfg = config.hyper.yggdrasil;
  self = config.clan.core.settings.machine.name or config.networking.hostName;
  clanDir = config.clan.core.settings.directory or null;

  # Clan's Peers/Listen definitions, read from the definitions (not from
  # config.services.yggdrasil.settings, which this file sets), with
  # mkIf/mkMerge/mkOverride/mkOrder unwrapped.
  unwrap =
    v:
    let
      t = if builtins.isAttrs v then v._type or null else null;
    in
    if t == "if" then
      (if v.condition then unwrap v.content else [ ])
    else if t == "merge" then
      lib.concatMap unwrap v.contents
    else if t == "override" || t == "order" then
      unwrap v.content
    else
      lib.toList v;
  others = builtins.filter (d: d.file != toString ./peers.nix) options.services.yggdrasil.settings.definitionsWithLocations;
  defined =
    key:
    lib.concatMap (s: if builtins.isAttrs s && s ? ${key} then unwrap s.${key} else [ ]) (
      lib.concatMap (d: unwrap d.value) others
    );
  clanPeers = defined "Peers";

  # Addresses of every machine on every zerotier network THIS machine is
  # in (clan's vars/shared/zerotier-ip-<m>-<instance>): a static peer to
  # one of them duplicates the multicast peering over that network.
  ztNets = lib.filter (
    n: builtins.pathExists "${clanDir}/vars/shared/zerotier-ip-${self}-${n}/ip/value"
  ) cfg.zerotierInstances;
  ztAddrs = lib.optionals (clanDir != null) (
    lib.concatMap (
      n:
      map (m: lib.trim (builtins.readFile "${clanDir}/vars/shared/${m}/ip/value")) (
        builtins.filter (m: lib.hasPrefix "zerotier-ip-" m && lib.hasSuffix "-${n}" m) (
          builtins.attrNames (builtins.readDir "${clanDir}/vars/shared")
        )
      )
    ) ztNets
  );

  # The wireguard instances this machine is in (their interface exists).
  wgIn = n: config.networking.wireguard.interfaces ? ${n} || config.systemd.network.netdevs ? "40-${n}";

  # host part of a peer URI: "[addr]" -> addr, "<m>.<inst>" stays
  host =
    uri:
    let
      v6 = builtins.match "[a-z]+://[[]([0-9a-fA-F:.]+)[]].*" uri;
      name = builtins.match "[a-z]+://([^]:/?[]+).*" uri;
    in
    if v6 != null then builtins.head v6 else if name != null then builtins.head name else null;

  # Over a wireguard underlay one end of each pair dials: never a hub;
  # everyone else dials the hubs; a roaming machine (often off or on a
  # bad link) dials the stationary ones, never the other way round (a
  # dial to a machine that is off retries for ever); within a class the
  # name that sorts first dials.
  roaming = m: builtins.elem m cfg.roamingMachines;
  dials =
    peer:
    builtins.elem peer cfg.hubs
    || (roaming self && !roaming peer)
    || (roaming self == roaming peer && peer > self);

  # Only one end dials a wireguard pair now, so its retry alone brings
  # the peering back: cap yggdrasil's dial backoff (doubling up to 68 min
  # upstream) at 5 min. A machine that stays off costs one TCP SYN per
  # 5 min per dialer.
  withBackoff =
    uri:
    let
      h = host uri;
    in
    if h != null && builtins.match "[a-z0-9-]+\\.wg-[a-z0-9-]+" h != null && !(lib.hasInfix "maxbackoff=" uri) then
      uri + (if lib.hasInfix "?" uri then "&" else "?") + "maxbackoff=5m"
    else
      uri;

  keep =
    uri:
    let
      h = host uri;
      wg = if h == null then null else builtins.match "([a-z0-9-]+)\\.(wg-[a-z0-9-]+)" h;
      peer = builtins.elemAt wg 0;
      inst = builtins.elemAt wg 1;
      isHub = builtins.elem self cfg.hubs;
    in
    if h == null then
      true
    else if builtins.elem h ztAddrs then
      false
    else if wg != null then
      wgIn inst && !isHub && dials peer
    else
      true;
in
{
  options.hyper.yggdrasil = {
    onePeeringPerUnderlay = lib.mkOption {
      type = lib.types.bool;
      # on in the clan (its peers and vars are what this filters); a
      # plain NixOS config (a VM test) keeps its Peers/Listen as written
      default = clanDir != null;
      description = ''
        One yggdrasil peering per neighbour and underlay: multicast where it
        reaches (zerotier, LAN), one-way static peers over wireguard
        (modules/nixos/yggdrasil/peers.nix). false: clan's peers as they come.
      '';
    };
    hubs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "edi" ];
      description = "Machines every other machine dials over wireguard underlays and that dial nobody (wg-edi's controller).";
    };
    roamingMachines = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "amy"
        "joy"
        "installer"
      ];
      description = "Machines that are often off or roaming: over wireguard they dial the stationary machines, which never dial them. Must be the same on every machine.";
    };
    zerotierInstances = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "zt-eu" ];
      description = "The clan zerotier instances whose members yggdrasil reaches by multicast (no static peers to them).";
    };
    fleetStaticPeers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "Clan's static peers before the filter (e.g. for bandwidth-saver's kept peers).";
    };
  };

  config = lib.mkMerge [
    { hyper.yggdrasil.fleetStaticPeers = clanPeers; }
    (lib.mkIf cfg.onePeeringPerUnderlay {
      # hubs dial nobody, so two hubs would have no wireguard peering
      # between them: extend `keep` before adding a second one.
      assertions = [
        {
          assertion = builtins.length cfg.hubs <= 1;
          message = "hyper.yggdrasil.hubs: at most one hub (hubs never dial each other, see modules/nixos/yggdrasil/peers.nix)";
        }
      ];
      services.yggdrasil.settings.Peers = lib.mkForce (map withBackoff (builtins.filter keep clanPeers));
      services.yggdrasil.settings.Listen = lib.mkForce (
        lib.optionals (cfg.staticInterfaces != [ ]) (
          builtins.filter (l: !(lib.hasPrefix "tls://" l)) (defined "Listen")
        )
      );
    })
  ];
}
