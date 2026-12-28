# ./ironwood-stale-path.patch (./default.nix) in VMs: a node that moved in
# yggdrasil's tree stays reachable. The mesh gaps of 2026-12-29: x (cm-pi)
# changed its parent from the no-transit n (amy) to r (vit); senders kept
# its old coordinates, n dropped their traffic, and x's own packets, which
# still arrived, kept the old entry alive.
#
#   r: root (lowest key)      n: no-transit, child of r
#   new, old: senders, children of r     x: below n, then below r
#   new and x are also peered directly, as som and cm-pi are
#
#   - n and `old` run yggdrasil without the patch (amy is deployed late):
#     `new` finds x again, `old` does not: the fault, in the same run;
#   - the same with x silent: `new` need not hear from x;
#   - n with the patch: `old` finds x too (path broken is answered).
{ pkgs }:
let
  # Throwaway yggdrasil keys for the test only. r has the lowest public key.
  keys = {
    r = "eb67f660352eb0569a1f58c85565bde9c12c5996a997148b2d35a951b3e1f25c48326bdd75f1b693a31586d34afb2073a63cca08bde6694932d54e12ffb0cc5e";
    n = "47f2da7449dab60c716636a638a0373bd141e367a629a8acd3338045c1acbccf69234438c67f277d1698d36c85805a89397632a802a3a5ff90e03fd3fa781fe1";
    new = "e60380700f8da6eae7e95284c09700780e48401a6595e939b5b3c4610d76ec559ddc830b655307e09dcf4163bc1e4847950f9d25931baf5f8391d0efa51c2e2a";
    old = "9971bebe8fc5515c0435ca9e57c689cb9207abb919abec203b97b9bc2e60a41ed35dc9717a1c279478658d9eebfcf054accdb0a2ff0ba5c06f4287f2e549a590";
    x = "e06c10e1a7c0900985062286d53f660df5481f1bbeff47f18b2b791d24f484d9e4f8ac5274f1d84550b4ed50b3c436bd262c7d7b9d565a8af77327699fefc861";
  };
  pem =
    name:
    pkgs.runCommand "ygg-test-key-${name}" { } ''
      echo '{"PrivateKey":"${keys.${name}}"}' > conf.json
      ${pkgs.yggdrasil}/bin/yggdrasil -useconffile conf.json -exportkey > $out
    '';
  node =
    name: peers:
    { config, ... }:
    {
      imports = [ ./default.nix ];
      networking.firewall.enable = false;
      environment.systemPackages = [
        config.services.yggdrasil.package
        pkgs.iproute2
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
  # yggdrasil as before ./ironwood-stale-path.patch
  unpatched =
    { lib, ... }:
    {
      # (nested form, so tools/repo-map does not list it as a declaration)
      options = {
        services.yggdrasil.package = lib.mkOption {
          apply =
            p:
            p.overrideAttrs (o: {
              postConfigure = o.postConfigure + ''
                patch -R -p1 --fuzz=0 -d vendor/github.com/Arceliar/ironwood \
                  < ${./ironwood-stale-path.patch}
              '';
            });
        };
      };
    };
  root = [ "tcp://192.168.1.4:7000" ];
in
pkgs.testers.runNixOSTest {
  name = "yggdrasil-stale-path";
  globalTimeout = 1200;

  # addresses on vlan 1, by name: n .1, new .2, old .3, r .4, x .5
  nodes.r = {
    imports = [ (node "r" [ ]) ];
    virtualisation.vlans = [ 1 ];
  };
  nodes.n =
    { config, ... }:
    {
      imports = [
        (node "n" root)
        unpatched
      ];
      virtualisation.vlans = [ 1 ];
      hyper.yggdrasil.noTransit = true;
    };
  nodes.new = {
    imports = [ (node "new" root) ];
    virtualisation.vlans = [
      1
      2
    ];
  };
  nodes.old = {
    imports = [
      (node "old" root)
      unpatched
    ];
    virtualisation.vlans = [ 1 ];
  };
  nodes.x = {
    imports = [ (node "x" [ "tcp://192.168.1.1:7000" ]) ];
    virtualisation.vlans = [
      1
      2
    ];
  };

  testScript = { nodes, ... }: ''
    import json
    import time

    N, NEW, R = "tcp://192.168.1.1:7000", "tcp://192.168.2.2:7000", "tcp://192.168.1.4:7000"
    PATCHED = "${nodes.r.services.yggdrasil.package}/bin/yggdrasil"
    start_all()
    for m in (r, n, new, old, x):
        m.wait_for_unit("yggdrasil.service")
        m.wait_until_succeeds("yggdrasilctl getSelf", timeout=60)
    # x's direct link to `new` is slow, so that x never makes `new` its parent
    x.succeed("tc qdisc add dev eth2 root netem delay 30ms")

    info = {m.name: json.loads(m.succeed("yggdrasilctl -json getSelf")) for m in (r, n, new, old, x)}
    X = info["x"]["address"]
    assert min(i["key"] for i in info.values()) == info["r"]["key"], "r is not the root"

    def dump():
        for m in (r, n, new, old, x):
            print(m.name, m.execute("yggdrasilctl getPeers; yggdrasilctl getPaths; yggdrasilctl getTree")[1])

    def wait(cond, timeout, what):
        end = time.monotonic() + timeout
        while not cond():
            if time.monotonic() > end:
                dump()
                raise Exception(f"not within {timeout} s: {what}")
            time.sleep(1)

    def parent():
        tree = json.loads(x.succeed("yggdrasilctl -json getTree"))["tree"]
        return next((t["parent"] for t in tree if t["key"] == info["x"]["key"]), "")

    def path(m):
        ps = json.loads(m.succeed("yggdrasilctl -json getPaths")).get("paths") or []
        return next((p["path"] for p in ps if p["key"] == info["x"]["key"]), None)

    def learned(m):
        """When x signed the entry m holds (seconds since 1970)."""
        ps = json.loads(m.succeed("yggdrasilctl -json getPaths"))["paths"]
        return next(p["sequence"] for p in ps if p["key"] == info["x"]["key"])

    def reaches(m):
        return m.execute(f"ping -6 -c1 -W1 {X}")[0] == 0

    def below_n():
        """x below n again, everybody knows it there."""
        x.execute(f"yggdrasilctl addPeer uri={N}")
        x.execute(f"yggdrasilctl removePeer uri={R}; yggdrasilctl removePeer uri={NEW}")
        wait(lambda: parent() == info["n"]["key"], 90, "x below n")
        # n carries nothing for others: x is reachable through a direct
        # peering only, so the senders learn the path, not an answer
        for m in (old, new):
            wait(lambda: (reaches(m) or True) and len(path(m) or []) == 2, 150, f"{m.name} has x's path below n")

    def below_r():
        """x moves to r; its peering with n comes back, as in the fleet."""
        x.succeed(f"yggdrasilctl addPeer uri={R}", f"yggdrasilctl addPeer uri={NEW}")
        time.sleep(1)
        x.succeed(f"yggdrasilctl removePeer uri={N}")
        wait(lambda: parent() == info["r"]["key"], 60, "x below r")
        x.succeed(f"yggdrasilctl addPeer uri={N}")

    def talk(on):
        """x sends to both senders all the time (or stops)."""
        for m in (new, old):
            if on:
                x.succeed(f"systemd-run --collect --unit=talk-{m.name} ping -6 -i 0.2 {info[m.name]['address']}")
            else:
                x.succeed(f"systemctl stop talk-{m.name}")

    with subtest("x moves while it talks: `new` finds it, `old` stays stuck"):
        below_n()
        stale = path(old)
        talk(True)
        below_r()
        wait(lambda: reaches(new), 20, "new reaches x")
        # longer than the 60 s after which an entry expires
        end = time.monotonic() + 80
        while time.monotonic() < end:
            assert not reaches(old), "old reaches x: this does not reproduce the fault"
        assert path(old) == stale, (path(old), stale)
        assert reaches(new)
        # only x's packets kept the entry: x quiet, it expires
        talk(False)
        wait(lambda: reaches(old), 90, "old reaches x once x is quiet")

    with subtest("x moves and is silent: `new` finds it before the entry expires"):
        below_n()
        stale = path(new)
        below_r()
        # still the old entry, and it does not expire during the wait
        assert path(new) == stale, (path(new), stale)
        age = int(new.succeed("date +%s")) - learned(new)
        assert age < 35, f"the entry is {age} s old: it could expire by itself"
        wait(lambda: reaches(new), 60 - age - 5, "new reaches the silent x")

    with subtest("x moves and only sends: its packets alone tell `new`"):
        # `new` answers nothing, so its own silence rule has no part in it
        new.succeed("sysctl -w net.ipv6.icmp.echo_ignore_all=1")
        below_n()
        stale = path(new)
        x.succeed(f"systemd-run --collect --unit=oneway ping -6 -i 0.2 {info['new']['address']}")
        below_r()
        wait(lambda: len(path(new) or []) == 1, 20, f"new has x's path below r, not {stale}")
        x.succeed("systemctl stop oneway")
        new.succeed("sysctl -w net.ipv6.icmp.echo_ignore_all=0")

    with subtest("n with the patch: `old` finds x too"):
        script = n.succeed("systemctl show -p ExecStart --value yggdrasil | grep -o '/nix/store/[^ ;]*' | head -1").strip()
        conf = n.succeed(f"grep -o '/nix/store/[^ ]*-yggdrasil.conf' {script} | head -1").strip()
        n.succeed(
            "mkdir -p /run/systemd/system/yggdrasil.service.d",
            f"printf '[Service]\\nExecStart=\\nExecStart=%s -useconffile %s\\n' {PATCHED} {conf}"
            " > /run/systemd/system/yggdrasil.service.d/patched.conf",
            "systemctl daemon-reload",
            "systemctl restart yggdrasil",
        )
        n.wait_until_succeeds("yggdrasilctl getSelf", timeout=60)
        n.succeed(f"readlink /proc/$(systemctl show -p MainPID --value yggdrasil)/exe | grep -F {PATCHED}")
        below_n()
        talk(True)
        below_r()
        wait(lambda: reaches(old), 20, "old reaches x")
        wait(lambda: reaches(new), 20, "new reaches x")
  '';
}
