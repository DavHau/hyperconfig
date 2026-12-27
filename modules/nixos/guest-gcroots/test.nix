# VM test of ./default.nix (check guest-gcroots): a host with two
# containers in their own user namespaces that build through its
# nix-daemon, and the fleet's own GC (../fast-nix-gc), which keeps nothing
# just for being recent here. An out-link, a pin and a profile made as the
# guest's user survive the GC (the daily and the free-space one), an
# unlinked build is deleted, and so is each once its link is gone or past
# its days; an older generation of a profile expires, the active one
# doesn't. Limits: a container over its closure limit keeps its pin, not
# its links, and doesn't touch the other's; the link count; little free
# space. Hostile links, made by the guest's root: through a symlinked
# directory (to the host's /etc, to the other container, `..`), a chain,
# text that only looks like a store path, an invalid path, a FIFO, a link
# swapped while the host reads: nothing outside the limits is rooted, no
# file of the host is read or changed, the run never fails.
{ pkgs, inputs }:
let
  inherit (pkgs) lib;
  daemonTest = import ../spaces/test-daemon.nix { inherit pkgs; };
  busybox = pkgs.pkgsStatic.busybox;
  container = base: {
    autoStart = true;
    privateUsers = base;
    extraFlags = [ "--private-users-ownership=map" ];
    config = {
      system.stateVersion = "26.05";
      nix.settings.experimental-features = [ "nix-command" ];
      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
      };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "guest-gcroots";
  node.specialArgs = { inherit inputs; };
  nodes.host =
    { lib, ... }:
    {
      imports = [
        ../fast-nix-gc
        daemonTest.hostModule
      ];
      virtualisation.memorySize = 3072;
      virtualisation.additionalPaths = [ busybox ];
      system.stateVersion = "26.05";
      containers.one = lib.recursiveUpdate (container 1342177280) {
        # a home of its own, as the spaces have
        extraFlags = [
          "--private-users-ownership=map"
          "--bind=/var/lib/one-home:/home/alice:idmap"
        ];
      };
      containers.two = container 1342242816;
      systemd.tmpfiles.rules = [
        "d /var/lib/one-home 0700 1000 100 -"
        "d /run/one-view 0755 root root -"
        "f /run/one-view/links.json 0640 root root -"
      ];
      hyper.guestGcroots = {
        maxLinks = 20;
        maxClosure = 40 * 1024 * 1024;
        # the VM's disk is small
        tightFree = 0;
        containers.one.statusFile = "/run/one-view/links.json";
      };
      services.fast-nix-gc.keepRecent = lib.mkForce null;
      systemd.timers.fast-nix-gc.enable = false;
      systemd.timers.fast-nix-gc-pressure.enable = false;
      hyper.fastNixGc = {
        # every run of the free-space GC wants to collect
        freeBelow = 1000 * 1000 * 1000 * 1000 * 1000;
        pressureKeepRecent = "0h";
        pressureFloor = 1000 * 1000 * 1000 * 1000 * 1000;
        pressureMinInterval = 1;
      };
    };

  testScript = ''
    import json, shlex

    ROOTS = "/nix/var/nix/gcroots/guest-links"
    STATE = "/var/lib/guest-gcroots/state.json"
    BB = "${busybox}"
    HOME = {"one": "/var/lib/one-home", "two": "/var/lib/nixos-containers/two/home/alice"}

    host.wait_for_unit("multi-user.target")
    for c in ("one", "two"):
        host.wait_until_succeeds(f"nixos-container run {c} -- systemctl is-active multi-user.target", timeout=120)
    # the builder of the test's derivations
    host.succeed(f"ln -s {BB} /nix/var/nix/gcroots/test-busybox")


    def root(c, cmd):
        return host.succeed(f"nixos-container run {c} -- bash -lc {shlex.quote(cmd)}").strip()


    def user(c, cmd):
        return host.succeed(f"nixos-container run {c} -- su - alice -c {shlex.quote(cmd)}").strip()


    def expr(name, mib=0):
        sh = f'"''${{builtins.storePath "{BB}"}}/bin/sh"'
        run = f"{BB}/bin/dd if=/dev/urandom of=$out bs=1M count={mib}" if mib else f"echo {name} > $out"
        return shlex.quote(
            f'derivation {{ name = "{name}"; system = builtins.currentSystem; builder = {sh}; args = [ "-c" "{run}" ]; }}'
        )


    def build(c, name, how="--no-link", mib=0):
        return user(c, f"nix build --impure {how} --print-out-paths --expr {expr(name, mib)}")


    def valid(p):
        return host.execute(f"nix-store --check-validity {p}")[0] == 0


    def sync():
        # twice, as the GCs do: the first may join a run already going
        host.succeed("systemctl start guest-gcroots.service && systemctl start guest-gcroots.service")


    def gc():
        host.succeed("systemctl start fast-nix-gc.service")
        assert "failed" not in host.execute("systemctl is-failed fast-nix-gc.service guest-gcroots.service")[1]


    def records(c):
        return json.loads(host.succeed(f"cat {STATE}"))["containers"].get(c, {})


    def rooted(c):
        return set(host.succeed(f"find {ROOTS}/{c} -type l -exec readlink {{}} + 2>/dev/null || true").split())


    def age(c, path, days):
        s = json.loads(host.succeed(f"cat {STATE}"))
        s["containers"][c][path]["age"] += days * 86400
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {STATE}")
        # the daemon's own entry is as old
        host.succeed(f"for l in /nix/var/nix/gcroots/auto/*; do [ \"$(readlink $l)\" != {path} ] || rm $l; done")


    # never quite empty, as a real home: an empty one counts as not mounted
    user("one", "touch .profile")

    with subtest("links, pins and profiles survive the GC, an unlinked build does not"):
        loose = build("one", "loose")
        link = build("one", "link", "-o result")
        other = build("two", "other", "-o result")  # the same guest path in the other container
        pinned = build("one", "pinned")
        user("one", f"mkdir gcroots && nix-store --realise {pinned} --add-root gcroots/tool")
        gen1 = build("one", "gen1", "--no-link --profile /home/alice/prof")
        gen2 = build("one", "gen2", "--no-link --profile /home/alice/prof")
        # the path unit alone has them, before any GC
        host.wait_until_succeeds(f"grep -q prof-2-link {STATE}", timeout=30)
        gc()
        assert not valid(loose), loose
        for p in (link, other, pinned, gen1, gen2):
            assert valid(p), p
        # the host's own view of what is under these names: nothing
        host.fail("test -e /home/alice")
        # twice: by now the daemon's dangling entries are gone
        host.succeed("systemctl start fast-nix-gc-pressure.service")
        for p in (link, other, pinned, gen1, gen2):
            assert valid(p), p
        view = json.loads(host.succeed("cat /run/one-view/links.json"))
        kinds = {r["path"]: (r["kind"], r["status"]) for r in view}
        assert kinds == {
            "/home/alice/result": ("link", "kept"),
            "/home/alice/gcroots/tool": ("pin", "kept"),
            "/home/alice/prof-1-link": ("link", "kept"),
            "/home/alice/prof-2-link": ("profile", "kept"),
        }, kinds
        print(host.succeed("guest-gcroots list"))

    with subtest("expiry"):
        for path in ("result", "gcroots/tool", "prof-1-link", "prof-2-link"):
            age("one", f"/home/alice/{path}", 8)
        gc()
        assert not valid(link) and not valid(gen1)
        assert valid(pinned) and valid(gen2) and valid(other)
        # registering again starts anew
        link = build("one", "link", "-o result")
        age("one", "/home/alice/gcroots/tool", 85)
        gc()
        assert valid(link) and not valid(pinned) and valid(gen2)

    with subtest("a removed or repointed link releases its path"):
        user("one", "rm result prof prof-*-link")
        repl = build("two", "replacement", "-o result")
        gc()
        assert not valid(link) and not valid(gen2) and not valid(other)
        assert valid(repl)
        assert rooted("one") == set(), rooted("one")

    with subtest("limits"):
        big = [build("one", f"big{i}", f"-o big{i}", mib=15) for i in range(3)]
        keep = build("one", "bigpin", mib=15)
        user("one", f"nix-store --realise {keep} --add-root gcroots/big")
        gc()
        # 40 MiB: the pin and the newest link
        assert [valid(p) for p in big] == [False, False, True] and valid(keep), records("one")
        assert valid(repl)
        assert "/home/alice/big1" not in records("one") or "over this" in records("one")["/home/alice/big1"]["status"]
        host.succeed("guest-gcroots forget one /home/alice/gcroots/big")
        gc()
        assert not valid(keep)
        user("one", "rm -r big* gcroots")
        many = [build("one", f"many{i}", f"-o many{i}") for i in range(25)]
        sync()
        assert len(rooted("one")) == 20, rooted("one")
        assert many[-1] in rooted("one") and many[0] not in rooted("one")
        user("one", "rm many*")
        gc()
        assert rooted("one") == set() and valid(repl)

    with subtest("hostile links root nothing and break nothing"):
        # what an unlinked path looks like to the attacker: valid, not his
        victim = build("two", "victim")
        host.succeed(f"mkdir /etc/secretdir && ln -s {victim} /etc/secretdir/l")
        host.succeed("touch /etc/canary")
        fake = "/nix/store/" + "a" * 32 + "-nothing"
        two_home = HOME["two"]
        links = {
            # name: target of the link itself
            "traverse": f"/nix/store/../../etc/{victim.split('/')[-1]}",
            "relative": "../../../../../../etc/canary",
            "hostfile": "/etc/canary",
            "chain": "/home/alice/chain2",
            "newline": f"{victim}\n/etc/canary",
            "option": "--help",
            "invalid": fake,
            "short": "/nix/store/x",
            # nix-store fails on these names instead of calling them invalid
            "dot": "/nix/store/" + "a" * 32 + "-.",
            "dotdash": "/nix/store/" + "a" * 32 + "-..-x",
            "inside": f"{victim}/file",
            "prefix": f"/nix/store2/{victim.split('/')[-1]}",
        }
        for n, t in links.items():
            root("one", f"ln -s {shlex.quote(t)} /home/alice/{n}")
        root("one", f"ln -s {victim} /home/alice/chain2")
        root("one", "mkfifo /home/alice/fifo; mkdir /home/alice/dir; ln -s /etc/secretdir /home/alice/up")
        root("one", "ln -s ../../../../../../etc/secretdir /home/alice/updots")
        root("one", f"ln -s {two_home} /home/alice/neighbour")
        root("one", "ln -s /proc/1/root/etc/secretdir /home/alice/magic")
        paths = [f"/home/alice/{n}" for n in links] + [
            "/home/alice/fifo", "/home/alice/dir", "/home/alice/up/l", "/home/alice/updots/l",
            "/home/alice/neighbour/result", "/home/alice/magic/l",
            "/home/alice/../../../etc/secretdir/l", "/home/alice//up/l", "/", "/home/alice", "relative",
        ]
        # registered as the daemon would, whatever it would refuse itself
        for i, p in enumerate(paths):
            host.succeed(f"ln -s -- {shlex.quote(p)} /nix/var/nix/gcroots/auto/evil{i}")
        honest = build("two", "honest", "-o honest")
        sync()
        assert rooted("one") == set(), records("one")
        assert honest in rooted("two")
        status = {p: r.get("status", "") for p, r in records("one").items()}
        for p in ("up/l", "updots/l", "neighbour/result", "magic/l"):
            assert status[f"/home/alice/{p}"].startswith("refused"), status
        # paths it did not prove to be its own don't show in its view
        assert json.loads(host.succeed("cat /run/one-view/links.json")) == []
        # rooted("one") is empty; the host's canary and the state of its files untouched
        assert host.succeed("stat -c '%s %U' /etc/canary").strip() == "0 root"
        host.succeed("rm -r /etc/secretdir")
        gc()
        assert not valid(victim) and valid(repl) and valid(honest)

    with subtest("doubt keeps links: a lost state, a damaged one, a clock that jumps, trouble with one container"):
        # links made long before the loss count from the loss
        host.succeed(f"rm {STATE}; rm -f /nix/var/nix/gcroots/auto/*; touch -h -d '-30 days' {ROOTS}/two/*")
        gc()
        assert valid(repl) and valid(honest)
        host.succeed(f"echo '{{' > {STATE}")
        gc()
        assert valid(repl) and valid(honest)
        repl = build("two", "replacement", "-o result")
        sync()
        s = json.loads(host.succeed(f"cat {STATE}"))
        s["last"] -= 30 * 86400
        s["containers"]["one"] = {"/home/alice/broken": {"registered": "x"}}
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {STATE}")
        host.fail("systemctl start guest-gcroots.service")
        assert repl in rooted("two")
        s["containers"]["one"] = {}
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {STATE}")
        gc()
        assert valid(repl)

    with subtest("a big build closure counts, held through the deriver"):
        src = user("two", "${pkgs.coreutils}/bin/dd if=/dev/urandom of=big bs=1M count=45 2>/dev/null; nix-store --add big; rm big")
        e = shlex.quote(f'derivation {{ name = "tiny"; system = builtins.currentSystem; builder = "''${{builtins.storePath "{BB}"}}/bin/sh"; '
                        f'args = [ "-c" "echo tiny > $out" ]; src = builtins.storePath "{src}"; }}')
        tiny = user("two", f"nix build --impure -o tiny --print-out-paths --expr {e}")
        sync()
        assert tiny not in rooted("two") and repl in rooted("two"), records("two")
        user("two", "rm tiny")

    with subtest("an active profile outlives a read error; refused big links don't cost the small ones"):
        import textwrap
        host.succeed("cat > /tmp/unit.py <<'EOF'\n" + textwrap.dedent("""
            import importlib.util, sqlite3
            s = importlib.util.spec_from_file_location("g", "${./guest-gcroots.py}")
            g = importlib.util.module_from_spec(s)
            s.loader.exec_module(g)
            g.MAX_ROWS, g.SMALL_ROWS = 20_000, 300  # 1/100 of the real ones

            # 60 systems of 900 paths each, 40 small links of 5, all of 1 byte
            store = g.Store.__new__(g.Store)
            store.edges = ["select v.id, v.narSize from Refs r join ValidPaths v on v.id = r.reference where r.referrer = ?"]
            store.db = sqlite3.connect(":memory:")
            store.db.execute("create table ValidPaths (id integer primary key, path text, narSize integer)")
            store.db.execute("create table Refs (referrer integer, reference integer)")
            tops, n = [], 1
            for count in [900] * 60 + [5] * 40:
                ids = list(range(n, n + count))
                n += count
                tops.append(ids[0])
                store.db.executemany("insert into ValidPaths values (?, ?, 1)", [(i, f"/p{i}") for i in ids])
                store.db.executemany("insert into Refs values (?, ?)", [(ids[0], i) for i in ids[1:]])
            roots = g.Roots.__new__(g.Roots)
            roots.records = {"c": {f"/l{i}": {"store": f"/p{t}", "kind": "link", "age": i, "registered": 1}
                                   for i, t in enumerate(tops)}}
            c = g.Container("c", {"mounts": [], "maxBytes": 500, "maxLinks": 200}, {})
            spent, charge = [], g.Budget.charge
            g.Budget.charge = lambda self, rows, kept: (spent.append(rows), charge(self, rows, kept))
            chosen, _ = roots.choose(c, store, set(), False)
            assert sum(spent) <= 2.5 * g.MAX_ROWS, sum(spent)

            # the shares stopped just above and below the reserve's threshold: still bounded
            for left in (299, 300, 301):
                b, total = g.Budget(), 0
                b.refused = left
                for _ in range(5000):
                    rows = max(0, b.cap()) + 1
                    total += rows
                    b.charge(rows, False)
                assert total <= 2.5 * g.MAX_ROWS + 5000, (left, total)
            assert len(chosen) == 40, len(chosen)

            class Broken(g.Container):
                def read(self, path):
                    if path == "/h/prof":
                        raise OSError(5, "Input/output error")
                    return "/nix/store/" + "a" * 32 + "-x"
            roots.conf = {"pinDays": 90, "linkDays": 7}
            roots.records = {"c": {"/h/prof-1-link": {"store": "x", "kind": "profile", "age": 30 * g.DAY, "registered": 1}}}
            roots.check(Broken("c", {"mounts": [{"guest": "/", "host": "/"}], "maxLinks": 5}, {}))
            assert roots.records["c"], "the profile is gone"
        """) + "\nEOF")
        host.succeed("PYTHONDONTWRITEBYTECODE=1 ${pkgs.python3}/bin/python3 /tmp/unit.py")

    with subtest("one container's flood of registrations leaves the other's links alone"):
        user("two", f"mkdir flood && cd flood && for i in $(seq 200); do ln -s {repl} l$i; done")
        host.succeed("for i in $(seq 200); do ln -s /home/alice/flood/l$i /nix/var/nix/gcroots/auto/flood$i; done")
        mine = build("one", "mine", "-o mine")
        host.succeed("for i in $(seq 201 400); do ln -s /home/alice/none$i /nix/var/nix/gcroots/auto/flood$i; done")
        gc()
        assert valid(mine) and valid(repl)
        user("one", "rm mine")
        user("two", "rm -r flood")

    with subtest("a directory swapped for a link while the host reads"):
        target = build("one", "race", "-o result")
        victim = build("two", "victim2")
        host.succeed(f"mkdir -p /etc/secretdir && ln -s {victim} /etc/secretdir/result")
        host.succeed(f"ln -s {victim} /nix/var/nix/gcroots/test-victim")
        root("one", "mkdir -p /home/alice/d && cp -P /home/alice/result /home/alice/d/result")
        host.succeed("ln -s /home/alice/d/result /nix/var/nix/gcroots/auto/race")
        root("one", "systemd-run --unit=swap bash -c 'cd /home/alice; ln -s /etc/secretdir e; "
                    "while :; do mv -T d d1; mv -T e d; mv -T d e; mv -T d1 d; done'")
        seen = set()
        for _ in range(60):
            sync()
            seen |= rooted("one")
        assert victim not in seen and seen == {target}, seen
        root("one", "systemctl stop swap")

    with subtest("no way in for the guest or a host user"):
        root("one", f"test ! -e {ROOTS}")
        assert host.succeed(f"stat -c '%U %a' {ROOTS} {ROOTS}/two").split() == ["root", "755"] * 2
        host.succeed("test $(stat -c %a /var/lib/guest-gcroots) = 700")

    with subtest("the containers' roots stay while a container is stopped, and across a reboot"):
        host.succeed("nixos-container stop two")
        gc()
        assert valid(repl)
        # its directory not mounted
        host.succeed("mv /var/lib/nixos-containers/two /var/lib/two.away && mkdir /var/lib/nixos-containers/two")
        gc()
        assert valid(repl)
        # and the other container registers the same path meanwhile
        same = build("one", "same", "-o result")
        gc()
        assert valid(repl) and valid(same)
        host.succeed("rmdir /var/lib/nixos-containers/two && mv /var/lib/two.away /var/lib/nixos-containers/two")
        host.shutdown()
        host.start()
        host.wait_for_unit("multi-user.target")
        gc()
        assert valid(repl)
  '';
}
