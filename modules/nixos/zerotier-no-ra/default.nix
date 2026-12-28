# Takes no routes or name servers from other members of a ZeroTier network.
#
# networkd manages every zt* interface (clan's 09-zerotier.network) and, by
# its default, accepts IPv6 router advertisements there: any member could
# send a route (a more specific one than yggdrasil's 200::/7, or a default
# route), an address or a DNS server. Some of these networks have other
# people's devices, a0cbf4b62a5113d8 (../vpn.nix) lets anybody join.
# The routes a network's controller hands out are not touched: zerotier-one
# sets them itself.
#
# Second layer: the firewall drops advertisements and redirects there. It
# also covers an interface networkd has not configured yet, where the
# kernel's own accept_ra applies.
#
# Tested by the `zerotier-no-ra` flake check (./test.nix).
{ config, lib, ... }:
{
  networking.nftables.tables.zerotier-no-ra = lib.mkIf config.networking.nftables.enable {
    family = "inet";
    # its own chain: a drop here is final, whatever other tables accept
    content = ''
      chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "zt*" icmpv6 type { nd-router-advert, nd-redirect } counter drop
      }
    '';
  };
  # first in nixos-fw, before its icmpv6 accept (the chain is made anew on
  # every start and reload)
  networking.firewall.extraCommands =
    lib.mkIf (!config.networking.nftables.enable && config.networking.enableIPv6)
      ''
        ip6tables -w -I nixos-fw 1 -i zt+ -p icmpv6 --icmpv6-type router-advertisement -j DROP
        ip6tables -w -I nixos-fw 1 -i zt+ -p icmpv6 --icmpv6-type redirect -j DROP
      '';

  systemd.network.networks."09-zerotier" = {
    # clan's match, repeated: without it this file would match every
    # interface, should clan rename its own.
    matchConfig.Name = "zt*";
    networkConfig = {
      IPv6AcceptRA = false;
      DHCP = "no";
    };
  };
}
