# Nobody behind a ZeroTier network opens connections THROUGH a machine.
#
# Many machines forward (containers, slots, som's IPv6 for amy), and their
# forward chains accept what no rule names. So a member of any ZeroTier
# network could send packets on to the home LAN, the mesh and the other
# networks; one of these networks lets anybody join (./vpn.nix). No machine
# here is a router for a ZeroTier network (the sites have their own,
# ../../home-networks), so new connections from zt* are dropped. Replies to
# connections opened from this side (a container's, say) pass.
#
# Tested by the `zerotier-no-forward` flake check
# (./zerotier-no-forward-test.nix).
{ config, lib, ... }:
let
  nft = config.networking.nftables.enable;
  # In mangle, before every filter chain: Docker (nas) puts its own accepts
  # first in FORWARD.
  rule = "FORWARD -i zt+ -m conntrack ! --ctstate ESTABLISHED,RELATED -j DROP";
  tools = [ "iptables" ] ++ lib.optional config.networking.enableIPv6 "ip6tables";
  remove = lib.concatMapStrings (t: ''
    while ${t} -w -t mangle -D ${rule} 2>/dev/null; do :; done
  '') tools;
in
{
  networking.nftables.tables.zerotier-no-forward = lib.mkIf nft {
    family = "inet";
    content = ''
      chain forward {
        type filter hook forward priority filter - 10; policy accept;
        iifname "zt*" ct state != { established, related } counter drop
      }
    '';
  };
  networking.firewall.extraCommands = lib.mkIf (!nft) (
    # (a reload runs extraStopCommands first, so there is a moment without
    # the rule, and a connection opened in it stays)
    lib.concatMapStrings (t: ''
      ${t} -w -t mangle -C ${rule} 2>/dev/null || ${t} -w -t mangle -I ${rule}
    '') tools
  );
  networking.firewall.extraStopCommands = lib.mkIf (!nft) remove;
}
