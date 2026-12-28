# ./zerotier-no-forward.nix in VMs: `ipt` (iptables, as edi) and `nft`
# (nftables, as som) forward between `a`, on an interface named like a
# ZeroTier one, and `b` behind them. Without the rule a reaches b (the
# fault); with it not, while b still reaches a. IPv4 and IPv6.
{ pkgs }:
let
  gateway =
    { ... }:
    {
      imports = [ ./zerotier-no-forward.nix ];
      virtualisation.vlans = [
        1
        2
      ];
      boot.kernel.sysctl = {
        "net.ipv4.conf.all.forwarding" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
    };
  end = vlan: {
    virtualisation.vlans = [ vlan ];
    networking.firewall.enable = false;
  };
in
pkgs.testers.runNixOSTest {
  name = "zerotier-no-forward";
  globalTimeout = 600;

  nodes.a = end 1;
  nodes.b = end 2;
  nodes.ipt = gateway;
  nodes.nft = {
    imports = [ gateway ];
    networking.nftables.enable = true;
  };

  testScript = ''
    start_all()
    for m in (a, b, ipt, nft):
        m.wait_for_unit("multi-user.target")

    # fixed addresses: a 1, b 2, ipt 3, nft 4
    def address(m, dev, net, n):
        m.succeed(
            f"ip addr replace 10.9.{net}.{n}/24 dev {dev}",
            f"ip -6 addr replace fd09:{net}::{n}/64 dev {dev} nodad",
        )

    address(a, "eth1", 1, 1)
    address(b, "eth1", 2, 2)
    for m, n in ((ipt, 3), (nft, 4)):
        m.succeed("ip link set eth1 down", "ip link set eth1 name zttest", "ip link set zttest up")
        address(m, "zttest", 1, n)
        address(m, "eth2", 2, n)

    def reaches(m, net, n):
        got = [m.execute(f"ping -c2 -i0.3 -W2 {ip}")[0] == 0 for ip in (f"10.9.{net}.{n}", f"fd09:{net}::{n}")]
        assert got[0] == got[1], got
        return got[0]

    for m, n, unit, off, on in (
        (ipt, 3, "firewall", "systemctl stop firewall", "systemctl start firewall"),
        (nft, 4, "nftables", "nft delete table inet zerotier-no-forward", "systemctl restart nftables"),
    ):
        for end, net in ((a, 2), (b, 1)):
            end.succeed(
                f"ip route replace 10.9.{net}.0/24 via 10.9.{3 - net}.{n}",
                f"ip -6 route replace fd09:{net}::/64 via fd09:{3 - net}::{n}",
            )
        with subtest(f"{m.name}: b reaches a, a does not reach b"):
            assert reaches(b, 1, 1)
            assert not reaches(a, 2, 2)
        with subtest(f"{m.name}: the fault, without the rule"):
            m.succeed(off)
            assert reaches(a, 2, 2)
        with subtest(f"{m.name}: back, also after a reload"):
            m.succeed(on)
            assert not reaches(a, 2, 2)
            m.succeed(f"systemctl reload {unit}")
            assert not reaches(a, 2, 2)
            assert reaches(b, 1, 1)

    n = ipt.succeed("iptables -t mangle -S FORWARD | grep -c zt+").strip()
    assert n == "1", n
  '';
}
