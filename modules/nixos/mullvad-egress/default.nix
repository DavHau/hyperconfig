# Mullvad egress for hyper.mullvadEgress.users (mechanism in ./egress.nix,
# their DNS in ./dns.nix), exiting in Singapore. Each tunnel's device is
# registered by ./register.sh (`register.sh som <generator>`), which fills
# its generator's vars below; until then that tunnel's users simply have
# no internet.
#
# Two tunnels, two devices on the same account (it holds at most five):
# - default (wg-mullvad, table 51830, generator mullvad-egress): the
#   agents, SearXNG and the rest of hyper.mullvadEgress.users.
# - crawler (wg-mv-crawler, table 51831, generator mullvad-egress-crawler):
#   the high packet-rate users that follow `crawler` (bitmagnet, tribler,
#   webtor), so a key Mullvad refuses for their rate cuts only them. Same
#   relays with the failover order rotated by one, so the two tunnels
#   don't start on the same relay. Their DNS still goes through the
#   default tunnel's resolver (./dns.nix: one unbound, egress over
#   wg-mullvad); crawler users lose DNS when the default tunnel is down,
#   but never leak (the kill switch holds per tunnel).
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
in
{
  imports = [
    ./egress.nix
    ./dns.nix
  ];

  clan.core.vars.generators.mullvad-egress = deviceGenerator;
  clan.core.vars.generators.mullvad-egress-crawler = deviceGenerator;

  hyper.mullvadEgress = device "mullvad-egress" // {
    inherit relays;
    crawler = "crawler";
    tunnels.crawler = device "mullvad-egress-crawler" // {
      interface = "wg-mv-crawler";
      table = 51831;
      relays = rotated;
    };
  };
}
