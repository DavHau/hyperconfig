# ./yggdrasil-multicast-one-peering.patch and ./peers.nix's peering
# pattern in VMs: one yggdrasil peering per neighbour and underlay. The
# nodes are no clan machines, so peers.nix's filter is off here; the
# one-way statics below are written by hand in its pattern (the filter
# itself is checked by evaluating the fleet's Peers).
#
#   a, b, c on vlan1 (eth1): multicast discovery only, like zt-eu or a LAN
#   a, b, c on vlan2 (eth2): static tcp:// only, one-way like wg-edi
#                            (c is the hub; a dials b and c, b dials c)
#
#   - every pair ends with exactly one peering per underlay (upstream:
#     two multicast peerings per pair, each end calls the other);
#   - it stays one past the 30 s call grace (no late second call);
#   - weak multicast link (350 ms) under traffic: the 15 s peer timeout
#     keeps the peering (no disconnect) and it stays one, with 5 % loss
#     and through 3x 6 s dropouts. Each by itself: right after a dropout
#     TCP has only one or two retransmissions left within the 15 s, and
#     random loss takes or delays them now and then (4 of 40 dropouts,
#     against 0 of 40 without loss and 0 of 40 without dropouts);
#   - both at once: such a loss is allowed, three at most in all, but
#     each pair is back to one peering over the weak link;
#   - a 40 s cut under traffic (of the multicast underlay, then of both)
#     drops the peerings over it; once the link is back each pair has
#     exactly one again per underlay;
#   - mixed fleet (a rollout): a restarted with upstream's yggdrasil
#     (calls every beacon): every pair still peers on both underlays,
#     pairs with a at most twice on multicast (today's count), the
#     others once.
{ pkgs }:
let
  inherit (pkgs) lib;
  # Throwaway yggdrasil keys for the test only (the same as ./test.nix).
  keys = {
    a = {
      key = "7e02b4bd114cc99182410f7e44079feb9e5320f94bd6bbfaa19c6d55614988d688a3fc4d84d0efb7354e33d126ab8dccb5b19605c273f7e2748b706e51f13722";
      addr = "200:eeb8:764:f65e:2091:9563:985d:b2a8";
    };
    b = {
      key = "dcf30ecf5e2f1f1e2e39f206eb0e12585012ffacbfaf25d54e9ee49360f8ab904fa36751729d6cbda2bc2b86a3d4498e69d472cfa78681c18e431005a00a9e55";
      addr = "201:c172:62ba:358a:4d09:750f:51e5:70ae";
    };
    c = {
      key = "dbec9160fd42c10ffac235f0f0a1f148058758ebb0975fa68b52d7a656da9abac8a2dfaf911980ff5b82a1bd68af71cfeb02381c2a5349c842ddb3adb7fca7da";
      addr = "200:6eba:40a0:ddcc:fe01:48fa:bc85:2ea1";
    };
  };
  pem =
    name:
    pkgs.runCommand "ygg-test-key-${name}" { } ''
      echo '{"PrivateKey":"${keys.${name}.key}"}' > conf.json
      ${pkgs.yggdrasil}/bin/yggdrasil -useconffile conf.json -exportkey > $out
    '';

  node =
    name: peers:
    { config, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation.vlans = [
        1
        2
      ];
      networking.useNetworkd = true;
      networking.useDHCP = false;
      networking.firewall.enable = false;
      environment.systemPackages = [
        config.services.yggdrasil.package
        pkgs.iproute2
        pkgs.jq
      ];
      boot.kernelModules = [ "sch_netem" ];
      services.yggdrasil = {
        enable = true;
        settings = {
          PrivateKeyPath = pem name;
          Listen = [ "tcp://[::]:7000" ];
          Peers = peers;
          MulticastInterfaces = [
            {
              Regex = "^eth1$";
              Beacon = true;
              Listen = true;
              Port = 5400;
            }
          ];
          IfName = "ygg";
        };
      };
      # upstream's yggdrasil, for the mixed-fleet subtest
      environment.etc."ygg-upstream".source = pkgs.yggdrasil;
    };
in
pkgs.testers.runNixOSTest {
  name = "yggdrasil-one-peering";
  globalTimeout = 1500;

  # vlan2 addresses: 192.168.2.<n> (a=1, b=2, c=3); priority 20 as clan
  # gives static peers, so traffic prefers the multicast link (0)
  nodes.a = node "a" [
    "tcp://192.168.2.2:7000?priority=20"
    "tcp://192.168.2.3:7000?priority=20"
  ];
  nodes.b = node "b" [ "tcp://192.168.2.3:7000?priority=20" ];
  nodes.c = node "c" [ ];

  testScript = ''
    import json, time

    ADDR = {"a": "${keys.a.addr}", "b": "${keys.b.addr}", "c": "${keys.c.addr}"}
    nodes = {"a": a, "b": b, "c": c}
    start_all()
    for m in nodes.values():
        m.wait_for_unit("yggdrasil.service")
    KEY = {n: json.loads(m.succeed("yggdrasilctl -json getSelf"))["key"] for n, m in nodes.items()}
    NAME = {v: k for k, v in KEY.items()}

    def underlay(uri):
        if "%25eth1" in uri:
            return "eth1"
        if "192.168.2." in uri:
            return "eth2"
        return "other:" + uri

    def peerings(m, up_only=True):
        """(neighbour, underlay) -> number of peerings."""
        out = {}
        for p in json.loads(m.succeed("yggdrasilctl -json getPeers")).get("peers", []):
            if up_only and not p.get("up"):
                continue
            k = (NAME.get(p.get("key"), p.get("key")), underlay(p["remote"]))
            out[k] = out.get(k, 0) + 1
        return out

    def want(n, links=("eth1", "eth2")):
        return {(o, l): 1 for o in nodes if o != n for l in links}

    def one_each(links=("eth1", "eth2")):
        for n, m in nodes.items():
            got = peerings(m)
            if got != want(n, links):
                return False
        return True

    def dump():
        for n, m in nodes.items():
            print(n, peerings(m), m.succeed("yggdrasilctl getPeers"))

    def wait_one_each(timeout, links=("eth1", "eth2")):
        t0 = time.time()
        while time.time() - t0 < timeout:
            if one_each(links):
                return time.time() - t0
            time.sleep(1)
        dump()
        raise Exception(f"not exactly one peering per neighbour and underlay after {timeout}s")

    def disconnects(m):
        inv = m.succeed("systemctl show -p InvocationID --value yggdrasil").strip()
        return len(m.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={inv} -o cat | grep Disconnected | grep -F %eth1 || true").strip().splitlines())

    with subtest("one peering per neighbour and underlay"):
        s = wait_one_each(90)
        print(f"settled after {s:.0f}s")

    with subtest("still one after the call grace"):
        time.sleep(45)
        if not one_each():
            dump()
            raise Exception("a second peering appeared after the grace")
        for n, m in nodes.items():
            for o in nodes:
                if o != n:
                    m.succeed(f"ping -6 -c1 -W5 {ADDR[o]}")

    WEAK = "delay 350ms 50ms"
    LOSSY = f"{WEAK} loss 5%"

    def eth1(netem):
        for m in nodes.values():
            m.succeed(f"tc qdisc replace dev eth1 root netem {netem}")

    def dropouts(link):
        """Three times 6 s of total loss under traffic; did it resume?"""
        resumed = []
        for _ in range(3):
            a.execute(f"ping -6 -q -i 0.5 -w 8 {ADDR['b']}")
            eth1("delay 350ms loss 100%")
            a.execute(f"ping -6 -q -i 0.5 -w 6 {ADDR['b']}")
            eth1(link)
            rc, _ = a.execute(f"ping -6 -q -i 0.5 -w 15 -c 1 {ADDR['b']}")
            resumed.append(rc == 0)
        return resumed

    with subtest("weak multicast link: the 15 s timeout keeps the one peering"):
        # only eth1 is weak; traffic rides it (static peers: priority 20)
        eth1(LOSSY)
        a.wait_until_succeeds(f"ping -6 -c1 -W5 {ADDR['b']}", timeout=60)
        def eth1_tx(m):
            return sum(p.get("bytes_sent", 0) for p in json.loads(m.succeed("yggdrasilctl -json getPeers"))["peers"] if "%25eth1" in p["remote"])
        tx0 = eth1_tx(a)
        d0 = disconnects(a)
        a.execute(f"ping -6 -q -i 0.5 -w 30 {ADDR['b']}")
        lost_loss = disconnects(a) - d0
        eth1(WEAK)
        a.wait_until_succeeds(f"ping -6 -c1 -W5 {ADDR['b']}", timeout=60)
        resumed = dropouts(WEAK)
        lost = disconnects(a) - d0
        tx = eth1_tx(a) - tx0
        print(f"weak: {lost} disconnects, {lost_loss} of them in the 5 % loss, resumed {resumed}, {tx} bytes sent over eth1")
        # first: a new peering counts its bytes from 0
        assert lost == 0, (lost_loss, lost)
        assert tx > 3000, f"the pings did not ride the weak eth1 ({tx} bytes)"
        assert all(resumed), resumed
        got = {k: v for k, v in peerings(a).items() if k[1] == "eth1"}
        assert got == {("b", "eth1"): 1, ("c", "eth1"): 1}, got

    with subtest("dropouts and loss at once: back to one peering over the weak link"):
        d0 = disconnects(a)
        eth1(LOSSY)
        resumed = dropouts(LOSSY)
        # `resumed` may be over eth2 once the eth1 peering is lost; this is
        # what says that eth1 has it again
        s = wait_one_each(120)
        lost = disconnects(a) - d0
        print(f"both: {lost} disconnects, resumed {resumed}, one peering each after {s:.0f}s")
        assert lost <= 3, lost
        assert all(resumed), resumed
        for m in nodes.values():
            m.succeed("tc qdisc del dev eth1 root")
        wait_one_each(120)

    # An idle peering outlives a cut (ironwood arms its read deadline only
    # when it sends traffic), so the cuts carry traffic: eth1 alone (the
    # multicast peerings carry it), then both underlays at once.
    for links in (("eth1",), ("eth1", "eth2")):
        with subtest(f"a 40 s cut of {'+'.join(links)} under traffic, then exactly one again"):
            for m in nodes.values():
                for l in links:
                    m.succeed(f"tc qdisc replace dev {l} root netem loss 100%")
            for n, m in nodes.items():
                for o in nodes:
                    if o != n:
                        m.execute(f"ping -6 -q -i 1 -w 40 {ADDR[o]} >/dev/null 2>&1 &")
            time.sleep(41)
            got = peerings(a)
            assert not any(k[1] in links for k in got), got
            for m in nodes.values():
                for l in links:
                    m.succeed(f"tc qdisc del dev {l} root")
            s = wait_one_each(300)
            print(f"{'+'.join(links)}: back to one peering each after {s:.0f}s")

    with subtest("mixed fleet: a runs upstream's yggdrasil"):
        a.succeed(
            "mkdir -p /run/systemd/system/yggdrasil.service.d",
            "conf=$(grep -o '/nix/store/[^ ]*-yggdrasil.conf' $(systemctl show -p ExecStart --value yggdrasil | grep -o '/nix/store/[^ ;]*' | head -1)); "
            "printf '[Service]\\nExecStart=\\nExecStart=/etc/ygg-upstream/bin/yggdrasil -useconffile %s\\n' $conf "
            "> /run/systemd/system/yggdrasil.service.d/upstream.conf",
            "systemctl daemon-reload",
            "systemctl restart yggdrasil",
        )
        a.wait_for_unit("yggdrasil.service")
        # An upstream end calls every beacon, so a pair with it can have
        # two multicast peerings (as before this change) if the patched end
        # has the smaller key and calls at once too; never more. Pairs of
        # patched nodes, and the static underlay, stay at one.
        def mixed_ok():
            for n, m in nodes.items():
                got = peerings(m)
                for (o, l), cnt in want(n).items():
                    has = got.get((o, l), 0)
                    if "a" in (n, o) and l == "eth1":
                        if not 1 <= has <= 2:
                            return False
                    elif has != 1:
                        return False
                if set(got) - set(want(n)):
                    return False
            return True
        t0 = time.time()
        while not mixed_ok():
            if time.time() - t0 > 300:
                dump()
                raise Exception("mixed fleet: peerings missing or too many")
            time.sleep(1)
        time.sleep(45)
        if not mixed_ok():
            dump()
            raise Exception("mixed fleet: changed after the grace")
        print("mixed:", {n: peerings(m) for n, m in nodes.items()})
  '';
}
