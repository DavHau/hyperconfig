# What ./sites.nix implies for zt-eu: its network id, the routers' zt
# addresses, the controller's routes, and each router's state for
# ./apply.py. Consumed by ../modules/nixos/zt-eu-sites.nix (edi),
# ../modules/nixos/zt-eu-lan-guard (som),
# ../modules/flake-parts/nixosConfigurations.nix (allowedIds) and
# ../modules/flake-parts/apps.site-routers-apply.nix.
{ lib }:
let
  data = import ./sites.nix;
  inherit (data.zerotier) instance ipv4;

  networkId = lib.removeSuffix "\n" (
    builtins.readFile ../vars/shared/zerotier-network-${instance}/network-id/value
  );

  # ZeroTier's rfc4193 address of a member: fd, the network id, 9993, the
  # node id (the same layout clan's zerotier-ip vars hold).
  rfc4193 =
    nodeId:
    let
      hex = "fd${networkId}9993${nodeId}";
    in
    lib.concatMapStringsSep ":" (i: builtins.substring (i * 4) 4 hex) (lib.range 0 7);
  rfc4193Prefix =
    let
      hex = "fd${networkId}99930000000000";
    in
    lib.concatMapStringsSep ":" (i: builtins.substring (i * 4) 4 hex) (lib.range 0 5) + "::/88";

  sites = lib.mapAttrs (
    _: site:
    site
    // {
      router = site.router // {
        ztIpv6 = rfc4193 site.router.ztNodeId;
      };
    }
  ) data.sites;

  routedSites = lib.filter (s: s.routeLan) (lib.attrValues sites);

  # The SLAAC (modified EUI-64) address a MAC forms in a /64: the MAC's
  # universal/local bit flipped, ff:fe in the middle; groups without
  # leading zeros (as `ip` and nft print them).
  eui64 =
    prefix64: mac:
    let
      b = map lib.fromHexString (lib.splitString ":" mac);
      bytes = [
        (builtins.bitXor (lib.elemAt b 0) 2)
        (lib.elemAt b 1)
        (lib.elemAt b 2)
        255
        254
        (lib.elemAt b 3)
        (lib.elemAt b 4)
        (lib.elemAt b 5)
      ];
      group = i: lib.toLower (lib.toHexString (lib.elemAt bytes (2 * i) * 256 + lib.elemAt bytes (2 * i + 1)));
      net = lib.head (lib.splitString "::/64" prefix64);
      # a prefix written with fewer than 4 groups leaves zeros to "::"
      sep = if lib.length (lib.splitString ":" net) == 4 then ":" else "::";
    in
    assert lib.hasSuffix "::/64" prefix64 && lib.length b == 6;
    "${net}${sep}${lib.concatMapStringsSep ":" group (lib.range 0 3)}";

  # Prefixes a site's LAN can be reached from over zt-eu: zt-eu itself and
  # the other sites' routed LANs.
  remotePrefixes =
    self:
    [
      ipv4.subnet
      rfc4193Prefix
    ]
    ++ lib.concatMap (
      s:
      lib.optionals (s.router.name != self.router.name) (
        [ s.lan.ipv4 ] ++ lib.optional (s.lan.ipv6 != null) s.lan.ipv6
      )
    ) routedSites;
in
{
  inherit
    instance
    networkId
    ipv4
    rfc4193Prefix
    sites
    ;

  inherit eui64;

  routers = lib.mapAttrsToList (_: s: s.router) sites;

  # A home-LAN device's addresses from its DHCP reservation (sites.nix
  # home.router.dhcp.reservations.<key>): the reserved IPv4 and the SLAAC
  # address its MAC forms in the relayed provider /64. For allowlists
  # (../machines/som/configuration.nix voiceSophon.deviceListener).
  homeDevice =
    key:
    let
      r = sites.home.router.dhcp.reservations.${key};
    in
    {
      inherit (r) mac;
      ipv4 = r.ip;
      ipv6Slaac = eui64 (lib.head sites.home.lan.publicIpv6) r.mac;
    };

  # sites.nix home's reservations as `router-cm-beryl dhcp-reservations
  # converge --state` reads them (../modules/flake-parts/router-cm-beryl.nix).
  homeDhcpState = {
    lan = sites.home.lan.ipv4;
    router = "192.168.8.1";
    inherit (sites.home.router.dhcp) reservations;
    inherit (sites.home.router) localDns;
  };

  # Every member edi pins (../modules/nixos/zt-eu-sites.nix): the routers
  # and ./sites.nix's `pinned`, as { name; ztNodeId; ztIpv4; }.
  pinnedMembers =
    map (r: { inherit (r) name ztNodeId ztIpv4; }) (lib.mapAttrsToList (_: s: s.router) sites)
    ++ lib.mapAttrsToList (name: m: { inherit name; inherit (m) ztNodeId ztIpv4; }) data.zerotier.pinned;

  # The controller's `routes`: zt-eu's own IPv4 on-link, then each routed
  # site's LAN via its router.
  routes = [
    {
      target = ipv4.subnet;
      via = null;
    }
  ]
  ++ lib.concatMap (
    s:
    [
      {
        target = s.lan.ipv4;
        via = s.router.ztIpv4;
      }
    ]
    ++ lib.optional (s.lan.ipv6 != null) {
      target = s.lan.ipv6;
      via = s.router.ztIpv6;
    }
  ) routedSites;

  # The routed sites' LAN prefixes: every zt-eu member has a route to them
  # (../modules/nixos/zt-eu-lan-guard decides who on a host may use it).
  routedLanPrefixes = lib.concatMap (
    s: [ s.lan.ipv4 ] ++ lib.optional (s.lan.ipv6 != null) s.lan.ipv6
  ) routedSites;

  # Public v6 prefixes that are a site's LAN (or its router's WAN link).
  publicLanPrefixes = lib.concatMap (s: s.lan.publicIpv6 or [ ]) (lib.attrValues sites);

  # The PQ listener's host keys, pinned once the listener generated them
  # (./pq-host-keys.nix); ../machines/som/roman-pq-ssh.nix trusts them.
  pqHostKeys = import ./pq-host-keys.nix;

  # One router's state as ./apply.py converges it (rendered to JSON).
  # `pq`: { binaries = { <uname -m> = <static dropbear-pq>; }; authorizedKeys; }
  # for the routers with `pqSsh` (its keys are exactly these, nothing else).
  routerState =
    adminKeys: pq: site:
    let
      r = site.router;
    in
    {
      pqSsh =
        if r ? pqSsh then
          {
            inherit (r.pqSsh) port;
            inherit (pq) binaries authorizedKeys;
            hostKey = (import ./pq-host-keys.nix).${r.name} or null;
          }
        else
          null;
      inherit (r)
        name
        address
        ztIpv4
        ztIpv6
        zerotierSection
        ;
      # The encrypted-DNS forwarder's guard (./dns-guard.sh), or null.
      dnsGuard = if r.dnsGuard or false then { script = ./dns-guard.sh; } else null;
      # false: the stock dropbear refuses passwords; null: untouched.
      sshPasswords = r.sshPasswords or null;
      # GL.iNet MediaTek HW NAT offload: true/false converged, null untouched.
      hwNat = r.hwNat or null;
      # [{ to = <LAN ULA>; ports = [ <tcp> ]; }]: the router's own WAN v6
      # (nat6 mode) forwarded to a LAN host (./apply.py, step 7).
      ipv6Forwards = r.ipv6Forwards or [ ];
      # Absent: keys only (./apply.py fails when key login is refused).
      passwordVar = r.passwordVar or null;
      inherit networkId adminKeys;
      inherit (site) masqueradeFromLan;
      # Sources to masquerade into the LAN, or none.
      masqueradeToLan = if site.masqueradeToLan then remotePrefixes site else [ ];
    };
}
