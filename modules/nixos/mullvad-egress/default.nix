# Mullvad egress for hyper.mullvadEgress.users (mechanism in ./egress.nix,
# their DNS in ./dns.nix), exiting in Singapore. Each tunnel's device is
# registered by ./register.sh (`register.sh som <generator>`), which fills
# its generator's vars below; until then that tunnel's users simply have
# no internet.
#
# Mullvad: two tunnels, two devices on the same account (it holds at most
# five):
# - default (wg-mullvad, table 51830, generator mullvad-egress): the
#   agents, SearXNG and the rest of hyper.mullvadEgress.users.
# - crawler (wg-mv-crawler, table 51831, generator mullvad-egress-crawler):
#   the high packet-rate users that follow `crawler` (bitmagnet; the
#   other BitTorrent clients follow `torrent`, Proton below), so a key
#   Mullvad refuses for their rate cuts only them. Same relays with the
#   failover order rotated by one, so the two tunnels don't start on the
#   same relay. Their DNS still goes through the default tunnel's
#   resolver (./dns.nix: one unbound, egress over wg-mullvad); crawler
#   users lose DNS when the default tunnel is down, but never leak (the
#   kill switch holds per tunnel).
# ProtonVPN (wg-proton, table 51832, generator protonvpn-wg): P2P servers
# with NAT-PMP port forwarding, for the BitTorrent clients (`torrent` =
# "proton": tribler, webtor, jackett; each module's `tunnel` overrides
# it). Not bitmagnet's DHT crawl: its rate got som's address blocked by
# each Proton server within minutes (../bitmagnet). One device key, valid
# on every Proton server (measured 2026-12-20: the same key handshook and
# got a NAT-PMP mapping on all 40 P2P servers in SE/E Asia). The servers
# are pinned in ./proton-servers.json, in failover order (measured from
# som; refreshed by ./proton-servers.py, from gluetun's server list:
# Proton's own API needs a signed-in session). The failover
# (./failover.sh) moves the peer on when the server stops answering, or
# answers but passes no IPv6 (or IPv4) through the tunnel (its data-path
# check, every tunnel's; MY#10 did so on 2026-12-20); while
# none answers, the tunnel's users fall back to the Mullvad crawler tunnel
# (`fallback`: still a VPN, never the uplink; no inbound port there;
# shared with bitmagnet's crawl, so a crawler key Mullvad refuses leaves
# them without internet, never leaking) and come back once a Proton server
# answers. Its own resolver (127.0.0.154 -> 10.2.0.1 in the tunnel,
# Mullvad's 10.64.0.1 while on the fallback) and port forwarder
# (./portforward.nix: one port, TCP and UDP alike, which Webtor's
# torrent-web-seeder listens on; a new server = a new port, Webtor
# restarts on it) run as `protonvpn`.
# Measured on US-UT#43: a request for private port 0 gets one port, the
# same for UDP and TCP, forwarded unchanged and stable while renewed;
# further TCP mappings get other public ports (public != private), a
# second UDP mapping is refused ("out of resources"): one UDP-capable port.
# So only Webtor gets inbound peers; tribler shares the tunnel's exit but
# takes no inbound connections (outbound only).
{ config, lib, ... }:
let
  # Not generated: a key is only useful once Mullvad knows it, so
  # register.sh creates, registers and stores it in one go.
  deviceGenerator = {
    prompts.privateKey = {
      type = "hidden";
      persist = true;
      description = "WireGuard private key of the Mullvad device (set by register.sh)";
    };
    prompts.device = {
      persist = true;
      description = "Mullvad device as JSON: id, name, pubkey, addresses (set by register.sh)";
    };
    files.privateKey.owner = "systemd-network";
    files.device.secret = false;
  };
  device =
    gen:
    let
      vars = config.clan.core.vars.generators.${gen};
    in
    {
      privateKeyFile = vars.files.privateKey.path;
      addresses = lib.optionals vars.files.device.exists (
        let
          d = builtins.fromJSON vars.files.device.value;
        in
        [
          d.ipv4_address
          d.ipv6_address
        ]
      );
    };

  # sg-sin WireGuard relays from api.mullvad.net/public/relays/wireguard/v1,
  # alternating the two hosting providers so a failover also leaves the
  # provider. 2026-10-30: 001, 002, 101 and 102 stopped answering som's
  # handshakes (other relays, same key, did) and took the agents offline
  # for two hours, so the list now holds all six, the answering ones first.
  relays = [
    # sg-sin-wg-003
    {
      endpoint = "138.199.60.28:51820";
      publicKey = "3HtGdhEXUPKQIDRW49wCUoTK2ZXfq+QfzjfYoldNchg=";
    }
    # sg-sin-wg-103
    {
      endpoint = "135.136.98.130:51820";
      publicKey = "1YAc0lZSoqkzsO301Gmtnf43XwLWzchR8EcT5yGv9Qg=";
    }
    # sg-sin-wg-001
    {
      endpoint = "138.199.60.2:51820";
      publicKey = "sFHv/qzG7b6ds5pow+oAR3G5Wqp9eFbBD3BmEGBuUWU=";
    }
    # sg-sin-wg-101
    {
      endpoint = "146.70.199.2:51820";
      publicKey = "uR9bFQXY8nlBgYGTGAhHFPILocYJ5F0+YOhZMb7i6mI=";
    }
    # sg-sin-wg-002
    {
      endpoint = "138.199.60.15:51820";
      publicKey = "WM5I4IFwQcVysM4fF4NXZtQXNrSkqVWkQxNPPygOiF0=";
    }
    # sg-sin-wg-102
    {
      endpoint = "146.70.199.130:51820";
      publicKey = "uxHoFo9rroja6doGDTDln5u5MLxnkKxDdu/vyLVrqD8=";
    }
  ];
  # The same list started one further on (103 first: the other provider).
  rotated = lib.drop 1 relays ++ lib.take 1 relays;

  # ProtonVPN's tunnel resolver and port forwarder run as this user, a user
  # of the tunnel itself (../vault-ids.nix ladder).
  protonUser = "protonvpn";
  protonUid = 1231;
  protonServers = (lib.importJSON ./proton-servers.json).servers;
in
{
  imports = [
    ./egress.nix
    ./dns.nix
    ./portforward.nix
  ];

  clan.core.vars.generators.mullvad-egress = deviceGenerator;
  clan.core.vars.generators.mullvad-egress-crawler = deviceGenerator;

  # The ProtonVPN device's key, from the provider's WireGuard config file
  # (the rest of that file is public: the servers in ./proton-servers.json).
  # Proton registers it account-wide, so it works on every server. Set with
  # `sed -n 's/^PrivateKey *= *//p' <file> | clan vars set som protonvpn-wg/key`.
  clan.core.vars.generators.protonvpn-wg = {
    prompts.key = {
      type = "hidden";
      persist = true;
      description = "WireGuard private key of the ProtonVPN device (PrivateKey of its config file)";
    };
    files.key.owner = "systemd-network";
  };
  users.users.${protonUser} = {
    isSystemUser = true;
    uid = protonUid;
    group = protonUser;
  };
  users.groups.${protonUser}.gid = protonUid;

  hyper.mullvadEgress = device "mullvad-egress" // {
    inherit relays;
    crawler = "crawler";
    # BitTorrent clients through ProtonVPN, for its forwarded port; back to
    # Mullvad only: remove this line (or set a client's own `tunnel`). The
    # crawler device stays registered for that and as the fallback.
    torrent = "proton";
    tunnels.crawler = device "mullvad-egress-crawler" // {
      interface = "wg-mv-crawler";
      table = 51831;
      relays = rotated;
    };
    # ProtonVPN P2P servers near som (NetShield off, Moderate NAT, NAT-PMP
    # port forwarding: the device's settings), failover order from
    # ./proton-servers.json; the exit address differs from the endpoint.
    tunnels.proton = {
      interface = "wg-proton";
      table = 51832;
      privateKeyFile = config.clan.core.vars.generators.protonvpn-wg.files.key.path;
      addresses = [
        "10.2.0.2/32"
        "2a07:b944::2:2/128"
      ];
      relays = map (s: {
        inherit (s) endpoint publicKey;
        # measured to pass no IPv6: tried after those that do
        v4Only = !(s.ipv6 or true);
      }) protonServers;
      # none of them answers: the Mullvad crawler tunnel, never clear text
      fallback = "crawler";
      users = [ protonUser ];
      # Proton's in-tunnel resolver and NAT-PMP gateway. Reached only
      # through wg-proton by everyone (som has no 10.2.0.0/16 route).
      gateways = [
        "10.2.0.1"
        "2a07:b944::2:1"
      ];
      resolver = {
        address = "127.0.0.154";
        user = protonUser;
      };
      portForward = {
        enable = true;
        gateway = "10.2.0.1";
        user = protonUser;
      };
    };
  };
}
