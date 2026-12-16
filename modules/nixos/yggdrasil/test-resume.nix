# ./default.nix's yggdrasil across a laptop's suspend, in VMs.
#
#   a (laptop, no-transit) peers with b twice (eth1 and eth2, two
#   underlays like amy's wg-edi and zt-eu) and with c (eth1); c peers
#   with b. b has the smallest key: the tree root, a's parent (vit in the
#   fleet). d stays off at first.
#
# The suspend: a's whole VM is frozen with the QEMU monitor (`stop` ...
# `cont`): its CPUs and its monotonic clock stand still (kvmclock is
# restored on `cont`, as CLOCK_MONOTONIC skips a suspend), so ironwood's
# timers (router refresh 4 min, path and session timeouts) do not run.
# Meanwhile b drops both peerings to a, which frees the tree port b had
# given a, and d comes up and peers with b: d gets that port (lowest free
# index), as a node that connects to vit during amy's sleep does.
#
# On `cont` the wall clock is set (a resume's RTC resync), a's eth1
# peering to b comes back at once, the eth2 one is a zombie for 15 s (b
# drops its packets, like a Wi-Fi underlay that comes back late), so a
# never has zero peerings to b. Measured: seconds from the first fresh
# peering to b until a and b, c, d ping each other, and a's tree port as b
# and a itself see it.
#
# Upstream ironwood keeps announcing the pre-suspend port (b's fresh
# answer is dropped because the old one is still stored) until its 4 min
# refresh timer fires: measured with the patch left out, see
# ./default.nix.
{ pkgs }:
let
  inherit (pkgs) lib;
  # Throwaway yggdrasil keys for the test only (a, b, c as in ./test.nix).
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
    d = {
      key = "aec68c9076153e54643f07230042e1e8a58e934bcac931b9aeb2c6e713fce0b6bda2af428a965425913ee2366c5cc2e460b3576b2a810a3d98e560a9b72f3e75";
      addr = "200:84ba:a17a:ead3:57b4:dd82:3b93:2746";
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
    { config, lib, ... }:
    {
      imports = [ ./default.nix ];
      networking.useNetworkd = true;
      networking.useDHCP = false;
      networking.firewall.enable = false;
      environment.systemPackages = [
        config.services.yggdrasil.package
        pkgs.jq
        pkgs.iptables
      ];
      services.yggdrasil = {
        enable = true;
        settings = {
          PrivateKeyPath = pem name;
          Listen = [ "tcp://[::]:7000" ];
          Peers = peers;
          MulticastInterfaces = [ ];
          IfName = "ygg";
        };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "yggdrasil-resume";
  globalTimeout = 1800;

  # vlan1 192.168.1.<n>, vlan2 192.168.2.<n> (a=1, b=2, c=3, d=4)
  nodes.a = {
    imports = [
      (node "a" [
        "tcp://192.168.1.2:7000"
        "tcp://192.168.2.2:7000"
        "tcp://192.168.1.3:7000"
      ])
    ];
    virtualisation.vlans = [
      1
      2
    ];
    hyper.yggdrasil.noTransit = true;
  };
  nodes.b = {
    imports = [ (node "b" [ ]) ];
    virtualisation.vlans = [
      1
      2
    ];
  };
  nodes.c = node "c" [ "tcp://192.168.1.2:7000" ];
  nodes.d = {
    imports = [ (node "d" [ "tcp://192.168.1.2:7000" ]) ];
    systemd.services.yggdrasil.wantedBy = lib.mkForce [ ];
  };

  testScript = ''
    import json, time

    A, B, C = "${keys.a.addr}", "${keys.b.addr}", "${keys.c.addr}"
    start_all()
    for m in (a, b, c):
        m.wait_for_unit("yggdrasil.service")
    d.wait_for_unit("multi-user.target")

    def j(m, cmd):
        return json.loads(m.succeed(f"yggdrasilctl -json {cmd}"))

    KEY = {n: j(m, "getSelf")["key"] for n, m in (("a", a), ("b", b), ("c", c))}

    def a_port_at_b():
        """The port b's peering to a has now (what a's coords must say)."""
        ps = [p["port"] for p in j(b, "getPeers")["peers"] if p.get("up") and p.get("key") == KEY["a"]]
        return ps[0] if ps else None

    def a_coords(m):
        """a's tree port as node m believes it (from m's getPaths/getTree)."""
        for p in j(m, "getPaths").get("paths", []):
            if p["key"] == KEY["a"]:
                return p["path"]
        return None

    def up_to_b():
        return [p for p in j(a, "getPeers")["peers"] if p.get("up") and p.get("key") == KEY["b"]]

    def dump(label):
        print(f"--- {label}")
        for n, m in (("a", a), ("b", b), ("c", c), ("d", d)):
            print(n, m.execute("yggdrasilctl getPeers; yggdrasilctl getTree; yggdrasilctl getPaths; yggdrasilctl getSessions")[1])

    with subtest("the mesh is up, a has two peerings to b"):
        for src, dst in ((a, C), (c, A), (a, B), (b, A)):
            src.wait_until_succeeds(f"ping -6 -c1 -W2 {dst}", timeout=120)
        a.wait_until_succeeds(f"test $(yggdrasilctl -json getPeers | jq '[.peers[] | select(.up and .key == \"{KEY['b']}\")] | length') = 2", timeout=60)
        a.succeed(f"ping -6 -c3 -i 0.5 {C}")
        port0 = a_port_at_b()
        print(f"a's port at b before the suspend: {port0}")

    with subtest("suspend: b drops a, d takes a's port"):
        a.send_monitor_command("stop")
        t_stop = time.time()
        # b drops a's eth2 packets from now on (a's eth2 peering will be a zombie after the resume)
        b.succeed("iptables -I INPUT -s 192.168.2.1 -j DROP")
        # c and b keep talking to a (an app, a probe): their peerings to a time out
        def peered_with_a(m):
            return [p for p in j(m, "getPeers")["peers"] if p.get("up") and p.get("key") == KEY["a"]]
        while peered_with_a(b) or peered_with_a(c):
            assert time.time() - t_stop < 120, (peered_with_a(b), peered_with_a(c))
            b.execute(f"timeout 2 ping -6 -c1 -W1 {A}")
            c.execute(f"timeout 2 ping -6 -c1 -W1 {A}")
        print(f"b and c dropped a after {time.time() - t_stop:.0f}s")
        d.succeed("systemctl start yggdrasil")
        d.wait_until_succeeds(f"ping -6 -c1 -W2 {B}", timeout=60)
        dport = [p["port"] for p in j(b, "getPeers")["peers"] if p.get("up") and p.get("address", "").startswith("200:84ba")]
        print(f"d's port at b: {dport} (a had {port0})")
        assert dport == [port0], (dport, port0)
        # sleep on: past ironwood's 1 min session/path timeouts on b and c
        while time.time() - t_stop < 150:
            c.execute(f"timeout 2 ping -6 -c1 -W1 {A}")
            time.sleep(1)

    with subtest("resume: the mesh reaches a again within seconds, not minutes"):
        a.send_monitor_command("cont")
        t0 = time.time()
        a.succeed(f"date -s @{int(t0)}")
        seen = {}
        probes = {"a->b": (a, B), "b->a": (b, A), "d->a": (d, A), "a->c": (a, C)}
        # Seconds after the fresh peering. Patched: a<->b ~7 s, a->c ~3 s;
        # d, which holds a's old port and so had a's stale coords equal to
        # its own, 20-70 s (a stale path/session there waits for ironwood's
        # 1 min timeouts). Unpatched: ~480 s for all but a->c (two 4 min
        # refresh cycles).
        LIMITS = {"a->b": 30, "b->a": 30, "a->c": 30, "d->a": 150}
        LIMIT = max(LIMITS.values())
        unblocked = False
        last_dump = 0
        while time.time() - t0 < 600:
            t = time.time() - t0
            if "peer" not in seen and a_port_at_b() is not None:
                seen["peer"] = t
                # the case under test: the fresh peering came up while the
                # zombie one (eth2, dropped by b) still counts on a's side,
                # and b gave a another port than before the suspend
                assert len(up_to_b()) == 2, up_to_b()
                assert a_port_at_b() != port0, (a_port_at_b(), port0)
            for k, (m, dst) in probes.items():
                if k not in seen and m.execute(f"timeout 2 ping -6 -c1 -W1 {dst}")[0] == 0:
                    seen[k] = time.time() - t0
            if t > 25 and not unblocked:
                b.succeed("iptables -D INPUT -s 192.168.2.1 -j DROP")
                unblocked = True
            if len(seen) == 1 + len(probes):
                break
            if "peer" in seen and t - seen["peer"] > LIMIT:
                break
            if t - last_dump > 30:
                print(f"{t:.0f}s: seen {seen}; a's port at b {a_port_at_b()}; a's coords at b {a_coords(b)}; a's own tree entry {[e for e in j(a, 'getTree')['tree'] if e['key'] == KEY['a']]}")
                last_dump = t
            time.sleep(0.5)
        print(f"RESULT: after resume {seen}")
        dump("end")
        assert "peer" in seen, seen
        for k in probes:
            assert k in seen and seen[k] - seen["peer"] < LIMITS[k], (k, seen)
  '';
}
