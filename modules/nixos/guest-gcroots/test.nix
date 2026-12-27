# VM test of ./default.nix (check guest-gcroots): a host with two
# containers in their own user namespaces that build through its
# nix-daemon, and the fleet's own GC (../fast-nix-gc), which keeps nothing
# just for being recent here. An out-link, a pin and a profile made as the
# guest's user survive the GC (the daily and the free-space one), an
# unlinked build is deleted, and so is each once its link is gone or past
# its days; an older generation of a profile expires, the active one
# doesn't. Limits: a container over its closure limit keeps its pin, not
# its links, and doesn't touch the other's; pins leave room for new links;
# what the host roots itself counts for nobody; the link count; little free
# space. Hostile links, made by the guest's root: through a symlinked
# directory (to the host's /etc, to the other container, `..`), a chain,
# text that only looks like a store path, an invalid path, a FIFO, a link
# swapped while the host reads: nothing outside the limits is rooted, no
# file of the host is read or changed, the run never fails.
# A slow update: the database walk or the reading of links slowed down with
# a new link and a GC in parallel, reading that hangs or fails, each with
# enough free space (no GC without the new link's root) and nearly full (the
# GC runs all the same, after 2 min at most).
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
        stallTimeout = 20;
        heldRoots = [ "/nix/var/nix/gcroots/held/*" ];
        containers.one.statusFile = "/run/one-view/links.json";
      };
      services.fast-nix-gc.keepRecent = lib.mkForce null;
      systemd.timers.fast-nix-gc.enable = false;
      systemd.timers.fast-nix-gc-pressure.enable = false;
      hyper.fastNixGc = {
        # every run of the free-space GC wants to collect
        freeBelow = 1000 * 1000 * 1000 * 1000 * 1000;
        pressureKeepRecent = "0h";
        # reached by filling the disk
        pressureFloor = 1000 * 1000 * 1000;
        pressureMinInterval = 1;
        pressureMaxInterval = 1;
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
        # the limits; the GCs don't wait for these
        host.succeed("systemctl start guest-gcroots-account.service && systemctl start guest-gcroots-account.service")


    def gc():
        sync()
        host.succeed("systemctl start fast-nix-gc.service")
        assert "failed" not in host.execute(
            "systemctl is-failed fast-nix-gc.service guest-gcroots.service guest-gcroots-account.service"
        )[1]
        assert failing() == "", failing()


    def failing():
        return host.succeed("systemctl list-units --plain --no-legend --state=failed 'guest-gcroots-failing@*'")


    # Slow or failing reads, switched by files in /run/slow: the real script
    # with this before its main(), mounted over it for the units.
    host.succeed("mkdir -p /run/slow && cat > /run/slow/patch.py <<'EOF'\n" + """
    def _wrap():
        on = lambda n: os.path.exists("/run/slow/" + n)
        read, closure = read_link, Store.closure
        def slow_read(fd, rel):
            while on("hang"):
                time.sleep(0.2)
            if on("eio"):
                raise OSError(5, "Input/output error")
            if on("read"):
                time.sleep(2)
            return read(fd, rel)
        def slow_closure(self, *a, **k):
            if on("dberror"):
                raise OSError(5, "Input/output error")
            while on("closure"):
                time.sleep(0.2)
            return closure(self, *a, **k)
        globals()["read_link"], Store.closure = slow_read, slow_closure
    _wrap()
    """ + "\nEOF")
    host.succeed(
        "s=$(grep -o '/nix/store/[^ ]*guest-gcroots.py' $(readlink -f $(command -v guest-gcroots))); "
        "{ sed '/^if __name__/,$d' $s; cat /run/slow/patch.py; echo 'main()'; } > /run/slow/patched.py; "
        "for u in guest-gcroots guest-gcroots-account; do mkdir -p /run/systemd/system/$u.service.d; "
        "printf '[Service]\nBindReadOnlyPaths=/run/slow/patched.py:%s\n' $s > /run/systemd/system/$u.service.d/slow.conf; done; "
        "systemctl daemon-reload"
    )


    def slow(what, on=True):
        host.succeed(f"touch /run/slow/{what}" if on else f"rm /run/slow/{what}")


    def fill(on=True):
        host.succeed(
            "a=$(df -B1 --output=avail /nix/store | tail -n1); fallocate -l $((a - 700000000)) /fill"
            if on else "rm /fill"
        )


    def records(c):
        return json.loads(host.succeed(f"cat {STATE}"))["containers"].get(c, {})


    def rooted(c):
        return set(host.succeed(f"find {ROOTS}/{c} -type l -exec readlink {{}} + 2>/dev/null || true").split())


    def pressure(timeout=600):
        # past pressureMinInterval since the last run
        host.succeed("rm -f /run/fast-nix-gc/daily-end; sleep 2")
        host.succeed(f"timeout {timeout} systemctl start fast-nix-gc-pressure.service")


    def age(c, path, days):
        sync()  # none running that would write the state again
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
        host.wait_until_succeeds(f"grep -q prof-2-link {STATE}", timeout=120)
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
        # pins take three quarters at most (30 of 40 MiB, the oldest goes):
        # a new build still fits
        pins = [build("one", f"pin{i}", mib=9) for i in range(4)]
        for i, p in enumerate(pins):
            user("one", f"mkdir -p gcroots && nix-store --realise {p} --add-root gcroots/p{i}")
        fresh = build("one", "fresh", "-o fresh", mib=9)
        gc()
        assert [valid(p) for p in pins] == [False, True, True, True] and valid(fresh), records("one")
        assert "pins and profiles" in records("one").get("/home/alice/gcroots/p0", {}).get("status", "pins and profiles")
        # what the host roots itself costs the container nothing
        extra = build("one", "extra", "-o extra", mib=30)
        host.succeed(f"mkdir -p /nix/var/nix/gcroots/held && ln -s {extra} /nix/var/nix/gcroots/held/x")
        sync()
        assert {extra, fresh} <= rooted("one") and records("one")["/home/alice/extra"]["bytes"] == 0, records("one")
        host.succeed("rm -r /nix/var/nix/gcroots/held")
        sync()
        assert extra not in rooted("one") and fresh in rooted("one"), records("one")
        user("one", "rm -r fresh extra gcroots")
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
        sync()
        host.succeed(f"rm {STATE}; rm -f /nix/var/nix/gcroots/auto/*; touch -h -d '-30 days' {ROOTS}/two/*")
        gc()
        assert valid(repl) and valid(honest)
        sync()
        host.succeed(f"echo '{{' > {STATE}")
        gc()
        assert valid(repl) and valid(honest)
        repl = build("two", "replacement", "-o result")
        sync()
        s = json.loads(host.succeed(f"cat {STATE}"))
        s["last"] -= 30 * 86400
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {STATE}")
        gc()
        assert valid(repl)
        # an odd record counts as damage, and doesn't fail every run from then on
        s["containers"]["one"] = {"/home/alice/broken": {"registered": "x"}}
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {STATE}")
        gc()
        assert valid(repl)

    with subtest("a link registered at the very end of a run is not left to the next trigger"):
        late = build("one", "late")
        user("one", f"ln -s {late} late")
        sync()
        host.succeed(
            "mkdir -p /run/systemd/system/guest-gcroots.service.d; "
            "printf '[Service]\nExecStartPost=/run/current-system/sw/bin/sleep 10\n' > /run/systemd/system/guest-gcroots.service.d/end.conf; "
            "systemctl daemon-reload; systemctl start --no-block guest-gcroots.service; "
            "timeout 60 bash -c 'until [ $(systemctl show -p SubState --value guest-gcroots.service) = start-post ]; do sleep 0.1; done'; "
            "ln -s /home/alice/late /nix/var/nix/gcroots/auto/late; "
            "[ $(systemctl show -p SubState --value guest-gcroots.service) = start-post ]"
        )
        # (no daemon-reload before: it could make the path unit look again)
        host.wait_until_succeeds(f"readlink {ROOTS}/one/* | grep -qx {late}", timeout=120)
        host.succeed("rm /run/systemd/system/guest-gcroots.service.d/end.conf; systemctl daemon-reload")
        # and it comes to rest
        host.wait_until_succeeds(
            "sleep 3; [ \"$(systemctl show -p ActiveState --value guest-gcroots.service guest-gcroots-again.service | xargs)\" = 'inactive inactive' ] && "
            "n=$(systemctl show -p InvocationID guest-gcroots.service); sleep 5; [ \"$n\" = \"$(systemctl show -p InvocationID guest-gcroots.service)\" ]",
            timeout=120,
        )
        user("one", "rm late")

    with subtest("the limits take for ever: a GC neither waits for them nor loses a new link"):
        slow("closure")
        new = build("one", "slowcount", "-o slowcount")
        loose = build("one", "slowloose")
        host.succeed("timeout 200 systemctl start fast-nix-gc.service")
        assert valid(new) and not valid(loose)
        assert "not counted yet" in records("one")["/home/alice/slowcount"]["status"], records("one")
        slow("closure", False)
        sync()
        assert records("one")["/home/alice/slowcount"]["status"] == "kept", records("one")
        # failing instead of slow: shown, and no new link lost either
        slow("dberror")
        new = build("one", "nocount", "-o slownocount")
        loose = build("one", "nocountloose")
        host.succeed("systemctl start fast-nix-gc.service")
        assert valid(new) and not valid(loose)
        host.wait_until_succeeds("systemctl is-failed guest-gcroots-failing@guest-gcroots-account.service", timeout=60)
        slow("dberror", False)
        sync()
        assert failing() == "", failing()

    with subtest("reading the links takes longer than the stall timeout, but gets on: both GCs wait"):
        host.succeed("for i in $(seq 12); do ln -s /home/alice/none-$i /nix/var/nix/gcroots/auto/slow$i; done")
        sync()
        for unit in ("fast-nix-gc", "fast-nix-gc-pressure"):
            slow("read")
            new = build("one", f"slowread-{unit}", f"-o slowread-{unit}")
            loose = build("one", f"slowreadloose-{unit}")
            t = float(host.succeed("cut -d' ' -f1 /proc/uptime"))
            host.succeed("for i in $(seq 12); do ln -s /home/alice/none-$i /nix/var/nix/gcroots/auto/slow$i; done 2>/dev/null || true")
            pressure() if "pressure" in unit else host.succeed(f"systemctl start {unit}.service")
            assert float(host.succeed("cut -d' ' -f1 /proc/uptime")) - t > 40
            assert valid(new) and not valid(loose), unit
            slow("read", False)
        assert failing() == "", failing()

    with subtest("reading hangs or fails: no GC, and a failed unit until it works again"):
        for how in ("hang", "eio"):
            slow(how)
            new = build("one", how, f"-o {how}")
            loose = build("one", f"{how}loose")
            pressure()
            assert valid(new) and valid(loose), how
            assert "@guest-gcroots.service" in failing(), failing()
            # the daily one tries again
            host.succeed("rm -f /run/fast-nix-gc/daily-end; systemctl start --no-block fast-nix-gc.service")
            host.wait_until_succeeds("systemctl show -p SubState fast-nix-gc.service | grep -q auto-restart", timeout=120)
            host.fail("test -e /run/fast-nix-gc/daily-end")
            assert valid(new) and valid(loose), how
            host.succeed("systemctl stop fast-nix-gc.service")
            slow(how, False)
            pressure()
            assert valid(new) and not valid(loose), how
            assert failing() == "", failing()

    with subtest("the disk fills up while a GC waits: it starts over"):
        slow("hang")
        new = build("one", "filling", "-o fullfilling")
        loose = build("one", "fillingloose")
        host.succeed("rm -f /run/fast-nix-gc/daily-end; sleep 2; systemctl start --no-block fast-nix-gc-pressure.service; sleep 3")
        fill()
        host.wait_until_succeeds("journalctl -u fast-nix-gc-pressure | grep -q 'starting over'", timeout=15)
        host.wait_until_succeeds("systemctl show -p ActiveState --value fast-nix-gc-pressure.service | grep -qx inactive", timeout=15)
        assert valid(loose)
        pressure(150)
        assert not valid(loose)
        slow("hang", False)
        fill(False)
        sync()
        assert failing() == "", failing()

    with subtest("nearly full: the GC runs without the update, which roots the newest links first"):
        old = build("one", "fullold", "-o fullold")
        sync()
        fill()
        slow("hang")
        loose = build("one", "fullloose")
        pressure(150)
        assert valid(old) and not valid(loose)
        slow("hang", False)
        sync()
        # gets on, but would take some 5 min
        host.succeed("for i in $(seq 50); do ln -s /home/alice/none-$i /nix/var/nix/gcroots/auto/full$i; done")
        slow("read")
        # a run that is under way already, its list read before the new link
        host.succeed("touch -h /nix/var/nix/gcroots/auto/full1; systemctl start --no-block guest-gcroots.service; sleep 8")
        assert host.succeed("systemctl show -p ActiveState --value guest-gcroots.service").strip() == "activating"
        new = build("one", "fullnew", "-o fullnew")
        loose = build("one", "fullloose2")
        pressure(200)
        assert host.succeed("systemctl show -p ActiveState --value guest-gcroots.service").strip() == "activating"
        assert valid(old) and valid(new) and not valid(loose)
        slow("read", False)
        fill(False)
        sync()
        assert failing() == "", failing()

    user("one", "rm slow* hang eio full*")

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
            roots.conf = {"pinShare": 0.75}
            roots.records = {"c": {f"/l{i}": {"store": f"/p{t}", "kind": "link", "age": i, "registered": 1}
                                   for i, t in enumerate(tops)}}
            c = g.Container("c", {"mounts": [], "maxBytes": 500, "maxLinks": 200}, {})
            spent, charge = [], g.Budget.charge
            g.Budget.charge = lambda self, rows, kept: (spent.append(rows), charge(self, rows, kept))
            roots.tight = False
            chosen, _ = roots.choose(c, store, set())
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
                def read(self, path, new=False):
                    if path == "/h/prof":
                        raise OSError(5, "Input/output error")
                    return "/nix/store/" + "a" * 32 + "-x"
            import tempfile
            roots.conf, roots.known = {"pinDays": 90, "linkDays": 7, "rootsDir": tempfile.mkdtemp()}, {}
            roots.records = {"c": {"/h/prof-1-link": {"store": "x", "kind": "profile", "age": 30 * g.DAY, "registered": 1}}}
            roots.check(Broken("c", {"mounts": [{"guest": "/", "host": "/"}], "maxLinks": 5}, {}))
            assert roots.records["c"], "the profile is gone"

            # the real walk through a tree, without nix's database
            import os, tempfile, time
            top = tempfile.mkdtemp()
            for d in ("auto", "roots", "state", "c"):
                os.mkdir(f"{top}/{d}")
            P = lambda i: f"/nix/store/{i:032d}-p"
            def connect(self):
                self.db = sqlite3.connect(":memory:")
                self.db.execute("create table ValidPaths (id integer primary key, path text, narSize integer)")
                self.db.execute("create table Refs (referrer integer, reference integer)")
                self.db.executemany("insert into ValidPaths values (?, ?, 40)", [(i, P(i)) for i in range(1, 9)])
            g.Store.connect = connect
            limits = {"maxBytes": 100, "maxLinks": 5}
            conf = {"autoDir": f"{top}/auto", "rootsDir": f"{top}/roots", "stateDir": f"{top}/state", "linkDays": 7,
                    "pinDays": 90, "stallSeconds": 300, "tightBytes": 0, "keepDerivations": False, "keepOutputs": False,
                    "default": limits, "maxTotalBytes": 1000, "heldRoots": [], "pinShare": 0.75,
                    "containers": {"c": {**limits, "mounts": [{"guest": "/", "host": f"{top}/c"}], "statusFile": None}}}
            def edit_state(f):
                with open(f"{top}/state/state.json") as h:
                    s = g.json.load(h)
                f(s)
                with open(f"{top}/state/state.json", "w") as h:
                    g.json.dump(s, h)
            def make(name, i, wait=0.02):
                time.sleep(wait)
                for p, t in ((f"{top}/c/{name}", P(i)), (f"{top}/auto/{name}", f"/{name}")):
                    if os.path.lexists(p):
                        os.unlink(p)
                    os.symlink(t, p)
            def rooted():
                d = f"{top}/roots/c"
                return sorted(int(os.readlink(f"{d}/{n}")[11:43]) for n in os.listdir(d))

            for i in (1, 2, 3):
                make(f"l{i}", i)
            assert g.register(conf) and rooted() == [1, 2, 3], rooted()
            assert g.account(conf) and rooted() == [2, 3], rooted()
            # links registered after register()'s last look
            time.sleep(0.05)
            assert g.register(conf) and not g.changed(conf)
            make("l9", 9)
            assert g.changed(conf)
            for d in ("auto", "c"):
                os.unlink(f"{top}/{d}/l9")
            time.sleep(0.05)
            assert g.changed(conf) and g.register(conf) and not g.changed(conf)
            # a link after the reading in every round, so also after the last
            once, n = g.Roots.register, iter(range(9))
            def then_a_link(self, progress):
                ok = once(self, progress)
                make(f"tail{next(n)}", 9)
                time.sleep(0.05)  # old enough for version() to tell
                return ok
            g.Roots.register = then_a_link
            assert g.register(conf) and next(n) == 3 and g.changed(conf)
            g.Roots.register = once
            for i in range(3):
                for d in ("auto", "c"):
                    os.unlink(f"{top}/{d}/tail{i}")
            # so fresh a change that another could have the same mtime: once more, then rest
            real = g.version
            def fresh(d):
                os.utime(d)
                return real(d)
            g.version = fresh
            assert g.register(conf) and g.changed(conf)
            g.version = real
            time.sleep(0.05)
            assert g.register(conf) and not g.changed(conf)
            # in doubt: yes
            for damaged in ("{", "[]"):
                with open(f"{top}/state/state.json") as h:
                    sound = h.read()
                with open(f"{top}/state/state.json", "w") as h:
                    h.write(damaged)
                assert g.changed(conf), damaged
                with open(f"{top}/state/state.json", "w") as h:
                    h.write(sound)
            assert not g.changed(conf)
            # repointed only, over the limit before: a new verdict
            os.unlink(f"{top}/c/l1")
            os.symlink(P(4), f"{top}/c/l1")
            assert g.register(conf) and rooted() == [2, 3, 4], rooted()
            assert g.account(conf) and rooted() == [2, 3], rooted()
            # registered while account() counts: neither lost nor left uncounted
            closure, once = g.Store.closure, []
            def during(self, *a, **k):
                if not once:
                    once.append(1)
                    make("l5", 5)
                    assert g.register(conf) and 5 in rooted(), rooted()
                return closure(self, *a, **k)
            g.Store.closure = during
            assert g.account(conf) and rooted() == [3, 5], rooted()
            g.Store.closure = closure
            # registered while a slow register() runs: before the older ones that are left
            for i in range(6):
                make(f"none{i}", 1)
                os.unlink(f"{top}/c/none{i}")
            asked, take_up_in, rescan = [], g.Roots.take_up_in, g.RESCAN
            def ask(self, c, path, *a):
                asked.append(path)
                if len(asked) == 2:
                    make("late", 1)
                    time.sleep(2)  # past the next look, also on a slow host
                return take_up_in(self, c, path, *a)
            g.Roots.take_up_in, g.RESCAN = ask, 0
            assert g.register(conf) and asked.index("/late") < asked.index("/none0") and 1 in rooted(), asked
            # a GC that did not wait drops the daemon's entries: those not reached yet still count
            for i in range(5, 9):
                make(f"late{i}", i)
            asked = []
            def drop(self, c, path, *a):
                asked.append(path)
                if len(asked) == 1:
                    for n in os.listdir(f"{top}/auto"):
                        os.unlink(f"{top}/auto/{n}")
                    time.sleep(2)  # past the next look, also on a slow host
                return take_up_in(self, c, path, *a)
            g.Roots.take_up_in = drop
            assert g.register(conf) and {5, 6, 7, 8} <= set(rooted()), rooted()
            # Floods from one container, with room for 30 in memory. The other one's link is the
            # oldest of all and still counts; the flooder keeps its newest, and never more roots
            # than its bound.
            most, g.MAX_ENTRIES = g.MAX_ENTRIES, 30
            other = {**conf, "containers": {**conf["containers"], "d": {
                **limits, "mounts": [{"guest": "/", "host": f"{top}/d"}], "statusFile": None}}}
            os.mkdir(f"{top}/d")
            def fresh_victim():
                # its registration only: no record, no root
                for n in os.listdir(f"{top}/roots/d") if os.path.isdir(f"{top}/roots/d") else []:
                    os.unlink(f"{top}/roots/d/{n}")
                edit_state(lambda s: s["containers"].pop("d", None))
                for p, t in ((f"{top}/d/victim", P(2)), (f"{top}/auto/victim", "/victim")):
                    if os.path.lexists(p):
                        os.unlink(p)
                    os.symlink(t, p)
                os.utime(f"{top}/auto/victim", (time.time() - 3600,) * 2, follow_symlinks=False)
            def victim_rooted():
                d = f"{top}/roots/d"
                return os.path.isdir(d) and [os.readlink(f"{d}/{n}") for n in os.listdir(d)] == [P(2)]
            for i in range(200):
                make(f"flood{i}", 1, wait=0)
            fresh_victim()
            held = []
            def count_roots(self, c, path, *a):
                take_up_in(self, c, path, *a)
                held.append(len(os.listdir(f"{top}/roots/c")))
            g.Roots.take_up_in = count_roots
            assert g.register(other)
            assert victim_rooted(), "crowded out"
            assert max(held) <= 8 * 5 + 4, max(held)  # 4: older roots without a record
            assert g.link_name("/flood199") in os.listdir(f"{top}/roots/c")
            # 20 links registered again on every read: it ends all the same
            for i in range(20, 200):
                for d in ("auto", "c"):
                    os.unlink(f"{top}/{d}/flood{i}")
            fresh_victim()
            asked = []
            def renew(self, c, path, *a):
                asked.append(path)
                assert len(asked) < 5000, "does not end"
                if c.name == "c":
                    for i in range(20):
                        make(f"flood{i}", 1, wait=0)
                    time.sleep(0.01)
                return take_up_in(self, c, path, *a)
            g.Roots.take_up_in = renew
            assert g.register(other)
            assert victim_rooted() and len(asked) > 60, len(asked)
            g.Roots.take_up_in, g.RESCAN = take_up_in, rescan
            # memory: 2000 of 8000 long paths, one odd character in each, 1 KiB apiece
            import tracemalloc
            g.MAX_ENTRIES = 2000
            os.mkdir(f"{top}/many")
            for i in range(8000):
                os.symlink("/\U0001F600" + "p" * 1000 + str(i), f"{top}/many/{i}")
            roots = g.Roots({**conf, "autoDir": f"{top}/many"})
            tracemalloc.start()
            read_all = sum(1 for _ in roots.registered(lambda: None))
            peak = tracemalloc.get_traced_memory()[1]
            tracemalloc.stop()
            roots.lock.close()
            assert read_all == 8000 and peak < 5_000_000, (read_all, peak)
            g.MAX_ENTRIES = most
            os.unlink(f"{top}/auto/victim")
            edit_state(lambda s: s["containers"].pop("d", None))
            for d in ("auto", "c"):
                for n in os.listdir(f"{top}/{d}"):
                    if n.startswith(("flood", "none", "late")):
                        os.unlink(f"{top}/{d}/{n}")
            # what the flood pushed out, registered again
            make("l3", 3)
            make("l5", 5)
            assert g.register(conf) and g.account(conf) and rooted() == [3, 5], rooted()
            # stopped after a link was repointed: account() doesn't take that back
            check = g.Roots.check
            def stop(self, *a):
                raise SystemExit
            g.Roots.check = stop
            make("l5", 6)
            try:
                g.register(conf)
                raise AssertionError
            except SystemExit:
                pass
            g.Roots.check = check
            assert g.account(conf) and rooted() == [3, 6], rooted()
            # a container's link can't make the run fail through a path with ..
            make("..-1-link", 7)
            read = g.read_link
            def busy(fd, rel):
                if ".." in rel.split("/"):
                    raise OSError(11, "again")
                return read(fd, rel)
            g.read_link = busy
            assert g.register(conf) and 7 in rooted(), rooted()
            g.read_link = read

            # a directory that was a mount lately and is none now: a repointed link counts beside
            # what it named, also after a run that could not read it
            edit_state(lambda s: s["mounted"].update({f"{top}/c": time.time()}))
            make("l5", 8)
            def broken(fd, rel):
                raise OSError(5, "Input/output error")
            g.read_link = broken
            assert not g.register(conf)
            g.read_link = read
            assert g.register(conf) and {6, 8} <= set(rooted()), rooted()
            assert g.account(conf) and {6, 8} <= set(rooted()), rooted()
            # usable again: the record follows
            edit_state(lambda s: s["mounted"].clear())
            assert g.register(conf)
            with open(f"{top}/state/state.json") as h:
                assert g.json.load(h)["containers"]["c"]["/l5"]["store"] == P(8)
            # and forgetting a link forgets its second root
            edit_state(lambda s: s["mounted"].update({f"{top}/c": time.time()}))
            make("l5", 4)
            assert g.register(conf) and {4, 8} <= set(rooted()), rooted()
            with open(f"{top}/conf.json", "w") as h:
                g.json.dump(conf, h)
            os.environ["GUEST_GCROOTS_CONFIG"] = f"{top}/conf.json"
            g.sys.argv = ["guest-gcroots", "forget", "c", "/l5"]
            g.main()
            assert not {4, 8} & set(rooted()), rooted()
            # for good, though the daemon's entry is still there, until it is registered anew
            assert g.register(conf) and not {4, 8} & set(rooted()), rooted()
            edit_state(lambda s: s["mounted"].clear())
            assert g.register(conf) and not {4, 8} & set(rooted()), rooted()
            make("l5", 4)
            assert g.register(conf) and 4 in rooted(), rooted()

            # A forgotten link, registered anew while its old entry waits to be read; then a GC
            # drops the entries: the new one counts.
            g.main()
            assert 4 not in rooted(), rooted()
            os.utime(f"{top}/auto/l5", (time.time() - 3600,) * 2, follow_symlinks=False)
            def at_old(s):
                r = s["containers"]["c"]["/l5"]
                r["registered"] = r["forgotten"] = os.lstat(f"{top}/auto/l5").st_mtime
            edit_state(at_old)
            for i in range(3):
                make(f"none{i}", 1)
                os.unlink(f"{top}/c/none{i}")
            asked = []
            def anew(self, c, path, *a):
                asked.append(path)
                if len(asked) == 1:
                    make("l5", 4)
                    time.sleep(2)  # past the next look, also on a slow host
                take_up_in(self, c, path, *a)
                if asked.count("/l5") == 1 and path == "/l5":
                    for n in os.listdir(f"{top}/auto"):
                        os.unlink(f"{top}/auto/{n}")
            g.Roots.take_up_in, g.RESCAN = anew, 0
            assert g.register(conf) and 4 in rooted(), (rooted(), asked)
            g.Roots.take_up_in, g.RESCAN = take_up_in, rescan

            # a new link that can't be read at first, in a directory that may not be mounted
            edit_state(lambda s: s["mounted"].update({f"{top}/c": time.time()}))
            make("doubt", 2)
            g.read_link = broken
            assert not g.register(conf)
            g.read_link = read
            assert g.register(conf) and 2 in rooted(), rooted()
            edit_state(lambda s: s["mounted"].clear())
            for d in ("auto", "c"):
                os.unlink(f"{top}/{d}/doubt")
            # a bounded number of such records
            most, g.MAX_REFUSED = g.MAX_REFUSED, 3
            for i in range(9):
                make(f"dark{i}", 1)
            g.read_link = broken
            assert not g.register(conf)
            with open(f"{top}/state/state.json") as h:
                unread = [r for r in g.json.load(h)["containers"]["c"].values() if not r["store"]]
            assert len(unread) == 3, unread
            g.read_link, g.MAX_REFUSED = read, most
            for i in range(9):
                for d in ("auto", "c"):
                    os.unlink(f"{top}/{d}/dark{i}")
            assert g.register(conf)

            # a new link that can't be read, then a GC that did not wait and dropped its entry
            make("unread", 5)
            g.read_link = broken
            assert not g.register(conf)
            g.read_link = read
            os.unlink(f"{top}/auto/unread")
            assert g.register(conf) and 5 in rooted(), rooted()

            # the same for a generation whose profile still can't be read then: the limits hold
            os.symlink("half-1-link", f"{top}/c/half")
            make("half-1-link", 7)
            def failing(*names):
                def f(fd, rel):
                    if rel in names:
                        raise OSError(5, "Input/output error")
                    return read(fd, rel)
                return f
            g.read_link = failing("half", "half-1-link")
            assert not g.register(conf)
            g.read_link = failing("half")
            g.register(conf)
            assert 7 in rooted(), rooted()
            assert g.account(conf) and len(set(rooted())) <= 2, rooted()
            g.read_link = read
            for p in ("c/half", "c/half-1-link", "auto/half-1-link"):
                os.unlink(f"{top}/{p}")
            assert g.register(conf) and g.link_name("/half-1-link") not in os.listdir(f"{top}/roots/c")

            # the state can't be written after a link was repointed: account() goes by the old one
            # and leaves the new root alone; the next good run is back to normal
            write_file = g.write_file
            def full(path, data):
                raise OSError(28, "No space left on device")
            make("unread", 6)
            g.write_file = full
            try:
                g.register(conf)
                raise AssertionError
            except OSError:
                pass
            g.write_file = write_file
            assert g.account(conf) and 6 in rooted() and 5 not in rooted(), rooted()
            os.unlink(f"{top}/c/unread")
            os.unlink(f"{top}/auto/unread")
            assert g.register(conf) and not {5, 6} & set(rooted()), rooted()
            # the same for one that was over the limit, so that account() would have it go
            for i in (1, 2, 3):
                make(f"over{i}", i)
            assert g.register(conf) and g.account(conf)
            over = f"{top}/roots/c/{g.link_name('/over1')}"
            assert not os.path.lexists(over)
            make("over1", 6)
            g.write_file = full
            try:
                g.register(conf)
                raise AssertionError
            except OSError:
                pass
            g.write_file = write_file
            assert g.account(conf) and os.readlink(over) == P(6)
            assert g.register(conf) and os.readlink(over) == P(6)

            # stopped late in a run after a link was only repointed: its root is there already, and
            # account() doesn't call one kept that is not
            os.unlink(f"{top}/c/over1")
            os.symlink(P(7), f"{top}/c/over1")
            check = g.Roots.check
            def late(self, *a):
                check(self, *a)
                raise SystemExit
            g.Roots.check = late
            try:
                g.register(conf)
                raise AssertionError
            except SystemExit:
                pass
            g.Roots.check = check
            assert os.readlink(over) == P(7)
            assert g.account(conf) and os.readlink(over) == P(7)

            # a new link that can't be read, then its directory not mounted and its entry dropped
            make("away", 8)
            g.read_link = broken
            assert not g.register(conf)
            g.read_link = read
            os.unlink(f"{top}/auto/away")
            os.rename(f"{top}/c", f"{top}/c.away")
            os.mkdir(f"{top}/c")
            assert g.register(conf)
            os.rmdir(f"{top}/c")
            os.rename(f"{top}/c.away", f"{top}/c")
            assert g.register(conf)
            assert os.readlink(f"{top}/roots/c/{g.link_name('/away')}") == P(8)

            # a container's own flood pushes out its older plain links, not its pins and profiles
            os.mkdir(f"{top}/c/gcroots")
            os.symlink(P(1), f"{top}/c/gcroots/pin")
            os.symlink("/gcroots/pin", f"{top}/auto/pin")
            make("prof-1-link", 2)
            os.symlink("prof-1-link", f"{top}/c/prof")
            assert g.register(conf)
            for i in range(60):
                make(f"own{i}", 3, wait=0)
            assert g.register(conf)
            names = os.listdir(f"{top}/roots/c")
            assert g.link_name("/gcroots/pin") in names and g.link_name("/prof-1-link") in names, names
            assert g.link_name("/away") not in names, names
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
