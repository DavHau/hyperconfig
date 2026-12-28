# ./default.nix in VMs with a real ZeroTier network: `evil`, an ordinary
# member (and, to save a VM, the controller and root), sends router
# advertisements with a route into yggdrasil's range, a default route, a
# prefix and a DNS server.
#   - `open` (iptables, as edi) has clan's settings only and takes all of it
#     (the fault), then switches to the module as a deploy does: the forged
#     routes go, the controller's own routes stay;
#   - `fixed` (nftables, as som) starts with the module and takes nothing,
#     also while zerotier-one makes its interface anew;
#   - on both the firewall alone keeps advertisements and redirects from
#     every local socket, networkd's included.
{ pkgs, zerotierone }:
let
  ztMember =
    { ... }:
    {
      networking.useNetworkd = true;
      networking.useDHCP = false;
      # as som and nas (container slots)
      systemd.network.config.networkConfig.ManageForeignRoutes = false;
      services.zerotierone = {
        enable = true;
        package = zerotierone;
      };
      networking.firewall.allowedUDPPorts = [ 9993 ];
      # clan-core's clanServices/zerotier, as on every machine
      systemd.network.networks."09-zerotier" = {
        matchConfig.Name = "zt*";
        networkConfig = {
          LLDP = true;
          MulticastDNS = true;
          KeepConfiguration = "static";
        };
      };
      # som, vit, amy: the kernel, too, accepts advertisements while forwarding
      boot.kernel.sysctl = {
        "net.ipv6.conf.all.forwarding" = 1;
        "net.ipv6.conf.default.accept_ra" = 2;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.python3
      ];
    };

  sendRa = pkgs.writeText "send-ra.py" ''
    import socket, struct, sys, time
    a = lambda s: socket.inet_pton(socket.AF_INET6, s)
    life = 1800
    ra = struct.pack("!BBHBBHII", 134, 0, 0, 64, 0, life, 0, 0)
    # route 200:43e9::/32, preference high
    ra += struct.pack("!BBBBI", 24, 3, 32, 0x08, life) + a("200:43e9::")
    # prefix, on-link and for addresses
    ra += struct.pack("!BBBBIII", 3, 4, 64, 0xC0, life, life, 0) + a("2001:db8:bad::")
    # DNS server
    ra += struct.pack("!BBHI", 25, 3, 0, life) + a("2001:db8:bad::53")
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, socket.if_nametoindex(sys.argv[1]))
    while True:
        try:
            s.sendto(ra, ("ff02::1", 0))
            # a redirect: 200:43e9::1 is on this link
            s.sendto(struct.pack("!BBHI", 137, 0, 0, 0) + a("200:43e9::1") * 2, ("ff02::1", 0))
        except OSError as e:
            print(e, flush=True)
        time.sleep(0.05)
  '';

  # What gets past the firewall to a raw socket in 3 s (ICMPv6 types).
  hear = pkgs.writeText "hear.py" ''
    import socket, sys, time
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, sys.argv[1].encode())
    seen, end = set(), time.monotonic() + 3
    while (left := end - time.monotonic()) > 0:
        s.settimeout(left)
        try:
            seen.add(s.recv(2000)[0])
        except TimeoutError:
            break
    print(sorted(seen))
  '';
in
pkgs.testers.runNixOSTest {
  name = "zerotier-no-ra";
  globalTimeout = 900;

  nodes.evil = ztMember;
  nodes.fixed = {
    imports = [
      ztMember
      ./default.nix
    ];
    networking.nftables.enable = true;
  };
  nodes.open = {
    imports = [ ztMember ];
    specialisation.fixed.configuration.imports = [ ./default.nix ];
  };

  testScript =
    { nodes, ... }:
    ''
      import json

      HOME = "/var/lib/zerotier-one"
      EVIL = "${nodes.evil.networking.primaryIPAddress}"
      start_all()
      for m in (evil, fixed, open):
          m.wait_for_unit("zerotierone.service")
          m.wait_until_succeeds("zerotier-cli info", timeout=60)
      node_id = evil.succeed("cut -d: -f1 " + HOME + "/identity.public").strip()
      net = node_id + "abcdef"
      # evil's own address there (ZeroTier's rfc4193 scheme)
      h = "fd" + net + "9993" + node_id
      via6 = ":".join(h[i:i + 4] for i in range(0, 32, 4))

      with subtest("a ZeroTier network of three members"):
          # no internet, so evil is also the root ("moon")
          evil.succeed(
              f"cd {HOME} && zerotier-idtool initmoon identity.public"
              f" | jq '.roots[0].stableEndpoints = [\"{EVIL}/9993\"]' > moon.json"
              " && zerotier-idtool genmoon moon.json && mkdir -p moons.d && mv 000000*.moon moons.d/"
          )
          moon = evil.succeed(f"base64 -w0 {HOME}/moons.d/*.moon").strip()
          evil.succeed("systemctl restart zerotierone")
          for m in (fixed, open):
              m.succeed(
                  f"mkdir -p {HOME}/moons.d && base64 -d <<< '{moon}' > {HOME}/moons.d/000000{node_id}.moon",
                  "systemctl restart zerotierone",
              )
          conf = {
              "private": False,
              "v4AssignMode": {"zt": True},
              "v6AssignMode": {"rfc4193": True},
              "ipAssignmentPools": [{"ipRangeStart": "10.99.0.10", "ipRangeEnd": "10.99.0.99"}],
              # the last two as zt-eu's routes to the homes' LANs
              "routes": [
                  {"target": "10.99.0.0/24"},
                  {"target": "10.77.0.0/24", "via": "10.99.0.200"},
                  {"target": "fd2a:8abf:35da::/48", "via": via6},
              ],
          }
          evil.wait_until_succeeds("zerotier-cli info", timeout=60)
          evil.succeed(
              f"curl -sSf -H \"X-ZT1-Auth: $(cat {HOME}/authtoken.secret)\" -d '{json.dumps(conf)}'"
              f" http://127.0.0.1:9993/controller/network/{net}"
          )
          for m in (evil, fixed, open):
              m.wait_until_succeeds(f"zerotier-cli join {net}", timeout=60)
          for m in (evil, fixed, open):
              m.wait_until_succeeds("zerotier-cli listnetworks | grep ' OK '", timeout=180)
          dev = open.succeed("zerotier-cli -j listnetworks | jq -r '.[0].portDeviceName'").strip()
          assert dev.startswith("zt"), dev

      def ll(m):
          return m.succeed(f"ip -6 -o addr show dev {dev} scope link | grep -o 'fe80[^/]*'").strip()

      def forged(m):
          """What the advertisements left on m."""
          out = m.succeed(
              "ip -6 route show table all | grep 'dev zt' | grep -E '^(default|200:43e9|2001:db8:bad)' || true",
              "ip -6 -o addr | grep 2001:db8:bad || true",
              "resolvectl dns 2>/dev/null | grep 2001:db8:bad || true",
          )
          return out.strip()

      def lan_route(m):
          return "via" in m.succeed("ip -4 route show 10.77.0.0/24") and "via" in m.succeed(
              "ip -6 route show fd2a:8abf:35da::/48"
          )

      def heard(m):
          return json.loads(m.succeed(f"python3 ${hear} {dev}"))

      for m in (fixed, open):
          # yggdrasil's route, which the forged one is to beat
          m.succeed("ip link add ygg type dummy", "ip link set ygg up", "ip -6 route add 200::/7 dev ygg")
          m.wait_until_succeeds("ip -4 route show 10.77.0.0/24 | grep via && ip -6 route show fd2a:8abf:35da::/48 | grep via", timeout=60)
          m.succeed(f"networkctl status {dev} | grep 09-zerotier.network")
          m.wait_until_succeeds(f"ping -6 -c1 -W2 {ll(evil)}%{dev}", timeout=60)
          assert forged(m) == "", forged(m)

      evil.succeed(f"systemd-run --unit=send-ra python3 ${sendRa} {dev}")

      with subtest("the fault: clan's settings alone take the route"):
          open.wait_until_succeeds("ip -6 route | grep '^200:43e9::/32'", timeout=60)
          print(forged(open))
          got = open.succeed("ip -6 route get 200:43e9::1")
          assert f"via {ll(evil)} dev {dev}" in got, got
          assert "default" in forged(open)
          assert 134 in heard(open)

      # both VMs have had the same advertisements since
      with subtest("the module: nothing is taken"):
          fixed.succeed(f"ping -6 -c1 -W5 {ll(evil)}%{dev}")
          assert forged(fixed) == "", forged(fixed)
          assert "dev ygg" in fixed.succeed("ip -6 route get 200:43e9::1")
          assert lan_route(fixed)
          got = heard(fixed)
          assert 134 not in got and 137 not in got, got
          # they did arrive
          rule = fixed.succeed("nft list table inet zerotier-no-ra")
          print(rule)
          assert "counter packets" in rule and "counter packets 0 " not in rule, rule

      with subtest("the module, while the interface is made anew"):
          for _ in range(5):
              fixed.succeed("systemctl restart zerotierone")
              fixed.wait_until_succeeds("ip -4 route show 10.77.0.0/24 | grep via && ip -6 route show fd2a:8abf:35da::/48 | grep via", timeout=90)
              fixed.wait_until_succeeds(f"ping -6 -c1 -W2 {ll(evil)}%{dev}", timeout=60)
              assert forged(fixed) == "", forged(fixed)

      with subtest("a deploy of the module removes what was taken, not the controller's route"):
          open.succeed("/run/current-system/specialisation/fixed/bin/switch-to-configuration test >&2")
          open.wait_until_succeeds(f"networkctl status {dev} | grep 09-zerotier.network", timeout=30)
          # evil still sends
          open.succeed(f"ping -6 -c3 -W5 {ll(evil)}%{dev}")
          assert forged(open) == "", forged(open)
          assert lan_route(open)
          open.succeed("systemctl restart systemd-networkd", f"ping -6 -c3 -W5 {ll(evil)}%{dev}")
          assert forged(open) == "", forged(open)
          assert lan_route(open)
          got = heard(open)
          assert 134 not in got and 137 not in got, got
          open.succeed("systemctl reload firewall")
          got = heard(open)
          assert 134 not in got and 137 not in got, got
          evil.succeed("systemctl is-active send-ra")
    '';
}
