# ./yggdrasil-peer-keys.patch and ./allowed-keys.nix's `staticInterfaces` in
# VMs, with a fleet of old and new builds, as during a rollout. All on one
# link (eth1, multicast), like a ZeroTier network or a LAN; all list each
# other's keys.
#
#   low (iptables), high (nftables): fleet, patched
#   old: fleet, the build before the patch; its key lies between the other
#        two and the smaller key calls, so old and new peer in both roles
#   s:   a stranger with upstream's yggdrasil and a key lower than all
#
#   - the fault: `s` becomes a peer of `old`, and the root of its tree; a
#     handshake of `low`, repeated by `s`, makes `s` a peer AS `low`;
#   - the patched ones refuse both, and peer with `old` and each other;
#   - old gets the patch: `s` is gone everywhere, the fleet stays connected;
#   - the plain tcp listener answers on eth2 (standing for wg-edi) only.
{ pkgs }:
let
  inherit (pkgs) lib;
  # Throwaway yggdrasil keys for the test only (the same as ./test.nix).
  keys = {
    old = {
      key = "7e02b4bd114cc99182410f7e44079feb9e5320f94bd6bbfaa19c6d55614988d688a3fc4d84d0efb7354e33d126ab8dccb5b19605c273f7e2748b706e51f13722";
      addr = "200:eeb8:764:f65e:2091:9563:985d:b2a8";
    };
    low = {
      key = "dcf30ecf5e2f1f1e2e39f206eb0e12585012ffacbfaf25d54e9ee49360f8ab904fa36751729d6cbda2bc2b86a3d4498e69d472cfa78681c18e431005a00a9e55";
      addr = "201:c172:62ba:358a:4d09:750f:51e5:70ae";
    };
    high = {
      key = "dbec9160fd42c10ffac235f0f0a1f148058758ebb0975fa68b52d7a656da9abac8a2dfaf911980ff5b82a1bd68af71cfeb02381c2a5349c842ddb3adb7fca7da";
      addr = "200:6eba:40a0:ddcc:fe01:48fa:bc85:2ea1";
    };
  };
  pub = name: lib.substring 64 64 keys.${name}.key;
  pem =
    name:
    pkgs.runCommand "ygg-test-key-${name}" { } ''
      echo '{"PrivateKey":"${keys.${name}.key}"}' > conf.json
      ${pkgs.yggdrasil}/bin/yggdrasil -useconffile conf.json -exportkey > $out
    '';
  multicast = [
    {
      Regex = "^eth1$";
      Beacon = true;
      Listen = true;
      Port = 5400;
    }
  ];

  node =
    name:
    { config, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation.vlans = [
        1
        2
      ];
      networking.useNetworkd = true;
      networking.useDHCP = false;
      networking.firewall.allowedTCPPorts = [
        5400
        6443
      ];
      environment.systemPackages = [ config.services.yggdrasil.package ];
      services.yggdrasil = {
        enable = true;
        openMulticastPort = true;
        settings = {
          PrivateKeyPath = pem name;
          Listen = [ "tcp://[::]:6443" ];
          MulticastInterfaces = multicast;
          AllowedPublicKeys = map pub (lib.attrNames keys);
          IfName = "ygg";
        };
      };
    };

  # Repeats VICTIM's handshake to TARGET over TLS (both link-local, on eth1),
  # with a certificate of its own. Prints "peer" if TARGET goes on to speak
  # the routing protocol, "refused" if it hangs up.
  replay = pkgs.writeText "replay.py" ''
    import socket, ssl, sys
    victim, target = sys.argv[1:]
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.load_cert_chain("/tmp/s.crt", "/tmp/s.pem")

    def dial(host):
        raw = socket.create_connection((host + "%eth1", 5400), timeout=5)
        return ctx.wrap_socket(raw)

    def read(c, n):
        got = b""
        while len(got) < n:
            d = c.recv(n - len(got))
            if not d:
                raise EOFError
            got += d
        return got

    def handshake(c):
        head = read(c, 6)
        assert head[:4] == b"meta", head
        return head + read(c, int.from_bytes(head[4:6], "big"))

    signed = handshake(dial(victim))
    c = dial(target)
    handshake(c)
    c.sendall(signed)
    try:
        read(c, 1)
        print("peer")
    except (EOFError, ConnectionError, ssl.SSLError):
        print("refused")
  '';
in
pkgs.testers.runNixOSTest {
  name = "yggdrasil-peer-keys";
  globalTimeout = 900;

  nodes.low = {
    imports = [ (node "low") ];
    hyper.yggdrasil.staticInterfaces = [ "eth2" ];
  };
  nodes.high = {
    imports = [ (node "high") ];
    networking.nftables.enable = true;
    hyper.yggdrasil.staticInterfaces = [ "eth2" ];
  };
  nodes.old =
    { lib, ... }:
    {
      imports = [ (node "old") ];
      # (nested form, so tools/repo-map does not list it as a declaration)
      options = {
        services.yggdrasil.package = lib.mkOption {
          apply =
            p:
            p.overrideAttrs (o: {
              postPatch = o.postPatch + ''
                patch -R -p1 --fuzz=0 < ${./yggdrasil-peer-keys.patch}
              '';
            });
        };
      };
    };
  nodes.s = {
    virtualisation.vlans = [
      1
      2
    ];
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.firewall.enable = false;
    environment.systemPackages = [
      pkgs.openssl
      pkgs.python3
      pkgs.yggdrasil
    ];
    environment.etc."s.conf".text = builtins.toJSON {
      PrivateKeyPath = "/tmp/s.pem";
      MulticastInterfaces = multicast;
      IfName = "none";
    };
  };

  testScript =
    { nodes, ... }:
    ''
      import json, time

      KEY = {"old": "${pub "old"}", "low": "${pub "low"}", "high": "${pub "high"}"}
      ADDR = {"old": "${keys.old.addr}", "low": "${keys.low.addr}", "high": "${keys.high.addr}"}
      PATCHED = "${lib.getExe nodes.low.services.yggdrasil.package}"
      fleet = {"old": old, "low": low, "high": high}
      start_all()
      for m in fleet.values():
          m.wait_for_unit("yggdrasil.service")
          m.wait_until_succeeds("yggdrasilctl -json getPeers", timeout=30)
      s.wait_for_unit("multi-user.target")

      def peers(m):
          got = json.loads(m.succeed("yggdrasilctl -json getPeers")).get("peers") or []
          return {p["key"] for p in got if p.get("up")}

      def lasting(m):
          """A refused caller counts the peering as up for some ms."""
          got = peers(m)
          if got:
              time.sleep(0.5)
              got &= peers(m)
          return got

      def roots(m):
          """The root each fleet node hangs below, as m sees it. (A node that
          left stays listed until its entry expires after 5 min.)"""
          parent = {t["key"]: t["parent"] for t in json.loads(m.succeed("yggdrasilctl -json getTree"))["tree"]}
          found = set()
          for k in KEY.values():
              for _ in range(9):
                  k = parent.get(k, k)
              found.add(k)
          return found

      def wait(what, cond, seconds=90):
          end = time.monotonic() + seconds
          while not cond():
              if time.monotonic() > end:
                  for m in fleet.values():
                      print(m.name, m.succeed("yggdrasilctl getPeers; yggdrasilctl getTree"))
                  raise Exception(what)
              time.sleep(1)

      def ll(m):
          return m.succeed("ip -6 -o addr show dev eth1 scope link | grep -o 'fe80[^/]*' | head -1").strip()

      def fleet_connected():
          return all(set(KEY.values()) - {KEY[n]} <= peers(m) for n, m in fleet.items())

      def pings():
          for n, m in fleet.items():
              for o in fleet:
                  if o != n:
                      m.wait_until_succeeds(f"ping -6 -c1 -W5 {ADDR[o]}", timeout=60)

      with subtest("old and new builds peer, whichever end calls"):
          wait("the fleet is not fully peered", fleet_connected)
          pings()
          for n, called_by in (("low", False), ("high", True)):
              p = [
                  p
                  for p in json.loads(old.succeed("yggdrasilctl -json getPeers"))["peers"]
                  if p["key"] == KEY[n] and p["up"]
              ]
              print(n, "called by old:", called_by, p)
              assert any(bool(x.get("inbound")) != called_by for x in p), p

      with subtest("a stranger with a key lower than all"):
          s.succeed(
              "until openssl genpkey -algorithm ed25519 -out /tmp/s.pem &&"
              " openssl pkey -in /tmp/s.pem -pubout -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \\n' > /tmp/s.pub &&"
              " grep -q ^0 /tmp/s.pub; do :; done",
              "openssl req -x509 -key /tmp/s.pem -subj /CN=s -days 9 -out /tmp/s.crt",
              "mkdir -p /run/yggdrasil",
              "systemd-run --unit=ygg-s yggdrasil -useconffile /etc/s.conf",
          )
          S = s.succeed("cat /tmp/s.pub").strip()

      with subtest("the fault: he is a peer of the old build, and its root"):
          wait("s is no peer of old", lambda: S in peers(old))
          wait("s is not old's root", lambda: S in roots(old))

      with subtest("the patched ones do not take him, nor lose the old one"):
          # past the 30 s after which the larger key calls, too
          end = time.monotonic() + 45
          while time.monotonic() < end:
              for n in ("low", "high"):
                  assert S not in peers(fleet[n]), n
              time.sleep(1)
          assert not lasting(s) & {KEY["low"], KEY["high"]}
          assert KEY["old"] in peers(s)
          wait("the fleet came apart", fleet_connected, 5)
          pings()

      def replay(victim, target):
          out = s.succeed(f"python3 ${replay} {ll(victim)} {ll(target)}").strip()
          print("handshake of", victim.name, "repeated to", target.name, "->", out)
          return out

      with subtest("a repeated handshake: a peer for the old build, not for the patched"):
          assert replay(low, old) == "peer"
          old.succeed(f"journalctl -u yggdrasil -o cat | grep -F 'Connected inbound: {ADDR['low']}@[{ll(s)}%eth1]'")
          for victim, target in ((old, low), (high, low), (old, high), (low, high)):
              assert replay(victim, target) == "refused"
              target.fail(f"journalctl -u yggdrasil -o cat | grep Connected | grep -F '{ll(s)}'")

      with subtest("old gets the patch: the stranger is gone, the fleet is not"):
          script = old.succeed("systemctl show -p ExecStart --value yggdrasil | grep -o '/nix/store/[^ ;]*' | head -1").strip()
          conf = old.succeed(f"grep -o '/nix/store/[^ ]*-yggdrasil.conf' {script} | head -1").strip()
          old.succeed(
              "mkdir -p /run/systemd/system/yggdrasil.service.d",
              f"printf '[Service]\\nExecStart=\\nExecStart=%s -useconffile %s\\n' {PATCHED} {conf}"
              " > /run/systemd/system/yggdrasil.service.d/patched.conf",
              "systemctl daemon-reload",
              "systemctl restart yggdrasil",
          )
          # active before its admin socket is there
          old.wait_until_succeeds("yggdrasilctl -json getPeers", timeout=30)
          wait("the fleet is not fully peered again", fleet_connected)
          wait("s is still a fleet node's root", lambda: all(roots(m) == {KEY["low"]} for m in fleet.values()))
          pings()
          end = time.monotonic() + 45
          while time.monotonic() < end:
              got = lasting(s)
              assert not got, got
              time.sleep(1)
          assert replay(low, old) == "refused"

      with subtest("the plain tcp listener: on eth2 only"):
          for m in ("low", "high"):
              link = "ip -6 -o addr show dev {} scope link | grep -o 'fe80[^/]*' | head -1"
              one, two = (fleet[m].succeed(link.format(d)).strip() for d in ("eth1", "eth2"))
              probe = "timeout 3 bash -c '</dev/tcp/{}%{}/6443'"
              s.succeed(probe.format(two, "eth2"))
              s.fail(probe.format(one, "eth1"))
              fleet[m].succeed("systemctl reload " + {"low": "firewall", "high": "nftables"}[m])
              s.succeed(probe.format(two, "eth2"))
              s.fail(probe.format(one, "eth1"))
    '';
}
