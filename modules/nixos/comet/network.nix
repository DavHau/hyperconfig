# The container's network, shared by ./default.nix and ./test.nix (the
# test runs the same rootless pasta setup and cgroup address filter).
#
# pasta forwards an inbound connection on the host's 127.0.0.1:<backend>
# into the namespace towards the namespace's copy of the host's own
# address (e.g. 192.168.x.y:8000), unless --host-lo-to-ns-lo makes it the
# namespace's 127.0.0.1. The container's processes are in the unit's
# cgroup (--cgroups=disabled), whose tunnelOnly IPAddressDeny drops the
# LAN ranges and allows 127.0.0.1: without the flag every forwarded
# connection hangs after pasta's handshake on the host side.
{ bitmagnetPort }:
{
  extraOptions = [
    "--cgroups=disabled"
    # DNS through pasta to the tunnel's resolver; bitmagnet's listener
    # forwarded to the container's own 127.0.0.1; inbound forwards land on
    # the container's loopback (above); no gateway mapping to this host's
    # loopback.
    "--network=pasta:--dns-forward,169.254.1.1,--dns-host,127.0.0.153,--no-map-gw,--host-lo-to-ns-lo,-T,${toString bitmagnetPort}"
    "--dns=169.254.1.1"
  ];
  # DNS goes to pasta's 169.254.1.1, which tunnelOnly's IPAddressDeny
  # (link-local) would drop.
  ipAddressAllow = [ "169.254.1.1" ];
  # Off the tunnel, uid comet (every socket of it, in the unit's cgroup
  # or not: pasta, the pause process) gets nothing but loopback (which
  # tunnelOnly narrows to its listeners and the tunnel's DNS) and
  # replies: no LAN, no mesh. Like ../webtor's webtor-egress.
  egressTable =
    { uid, tunnelInterface }:
    ''
      chain output {
        type filter hook output priority filter; policy accept;
        meta skuid ${toString uid} jump comet
      }
      chain comet {
        oifname "${tunnelInterface}" accept
        oifname "lo" accept
        ct state established,related accept
        meta l4proto tcp reject with tcp reset
        reject with icmpx admin-prohibited
      }
    '';
}
