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
# All other roots (./sweep.nix): old links in a
# container's own gcroots end, its limit holds, those of a removed container
# or by nobody end; what runs, the previous system and what a running
# process names stay; no link leads the sweep out of its directories;
# what a container has the daemon register counts as its own.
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
  # a process in a cgroup whose name is no UTF-8, as a guest can make one
  oddCgroup = pkgs.writeText "odd-cgroup.py" ''
    import os, subprocess
    d = b"/sys/fs/cgroup/odd\xff"
    os.mkdir(d)
    p = subprocess.Popen(["${busybox}/bin/sleep", "900"], stdin=-3, stdout=-3, stderr=-3)
    open(d + b"/cgroup.procs", "w").write(str(p.pid))
  '';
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
      # in the system's closure: the test's GCs take what nothing roots
      environment.etc."odd-cgroup.py".source = oddCgroup;
      system.stateVersion = "26.05";
      containers.one = lib.recursiveUpdate (container 1342177280) {
        # a home of its own, as the spaces have
        extraFlags = [
          "--private-users-ownership=map"
          "--bind=/var/lib/one-home:/home/alice:idmap"
        ];
      };
      containers.two = container 1342242816;
      # as the agent slots are (hyperhermes/modules/slots)
      systemd.services."container@two".serviceConfig.Slice = lib.mkForce "agent-slots.slice";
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
        # this test's own
        hostRoots.test.paths = [
          "test-*"
          "held/*"
        ];
        containers.one.statusFile = "/run/one-view/links.json";
      };
      services.fast-nix-gc.keepRecent = lib.mkForce null;
      systemd.timers.fast-nix-gc.enable = false;
      systemd.timers.nix-test-images-clean.enable = false;
      systemd.timers.gcroots-sweep.enable = false;
      systemd.timers.fast-nix-gc-pressure.enable = false;
      hyper.fastNixGc = {
        # every run of the free-space GC wants to collect
        freeBelow = 1000 * 1000 * 1000 * 1000 * 1000;
        pressureKeepRecent = "0h";
        countTimeout = 30;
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
        # the limits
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
        "s=$(dirname $(grep -o '/nix/store/[^ ]*/[$]script' $(readlink -f $(command -v guest-gcroots))))/guest-gcroots.py; test -f $s; "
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

    with subtest("the limits take for ever: a GC doesn't wait as long, nor lose a new link"):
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
            import importlib.util, sqlite3, sys
            s = importlib.util.spec_from_file_location("g", sys.argv[1])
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
            roots.conf, roots.state = {"pinShare": 0.75}, {}
            roots.records = {"c": {f"/l{i}": {"store": f"/p{t}", "kind": "link", "age": i, "registered": 1}
                                   for i, t in enumerate(tops)}}
            # of profiles with the same age the one registered last is kept first
            two = {n: {"kind": "profile", "age": 0, "registered": n} for n in (1, 2)}
            assert sorted(two, key=lambda n: g.rank(two[n])) == [2, 1]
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
            # (5 until the next register(): another link may name it)
            assert g.account(conf) and {3, 6} <= set(rooted()) <= {3, 5, 6}, rooted()
            # The containers' own gcroots: links to store paths are copied, also of a container that
            # isn't configured; the limit holds; one in use doesn't age, the others end.
            for d in ("own/c/sub", "own/gone", "own-auto", "own-roots", "own-state"):
                os.makedirs(f"{top}/{d}")
            mine = {**conf, "ownDir": f"{top}/own", "autoDir": f"{top}/own-auto",
                    "rootsDir": f"{top}/own-roots", "stateDir": f"{top}/own-state"}
            # into a store path, as the GC reads it; an old one's days start now
            for p, target in (("c/a", P(1)), ("c/sub/b", P(2) + "/bin/x"), ("c/hop", "/etc/x"), ("gone/x", P(3) + "/")):
                os.symlink(target, f"{top}/own/{p}")
                time.sleep(0.02)
            def copied(name):
                d = f"{top}/own-roots/{name}"
                return sorted(int(os.readlink(f"{d}/{n}")[11:43]) for n in os.listdir(d)) if os.path.isdir(d) else []
            assert g.register(mine) and copied("c") == [1, 2] and copied("gone") == [3], (copied("c"), copied("gone"))
            assert os.path.exists(f"{top}/own-state/own-copied")
            assert g.account(mine) and copied("c") == [2] and copied("gone") == [3], (copied("c"), copied("gone"))
            # made anew, also by another name: over the limit until it is counted, not after
            for name in ("a", "a2"):
                p = f"{top}/own/c/{name}"
                if os.path.lexists(p):
                    os.unlink(p)
                os.symlink(P(1), p)
                time.sleep(0.02)
            assert g.register(mine) and set(copied("c")) == {1, 2}, copied("c")
            # the next one goes by the newest, as ever
            assert g.account(mine) and set(copied("c")) == {1}, copied("c")
            for name in ("a", "a2"):
                os.unlink(f"{top}/own/c/{name}")
            assert g.register(mine) and g.account(mine) and copied("c") == [2], copied("c")
            # made anew during every count, naming the same: the last round's verdict holds
            count, rounds = g.Roots.count, []
            def renews(self, failed):
                count(self, failed)
                rounds.append(1)
                for name, i in (("r1", 5), ("r2", 6)):
                    p = f"{top}/own/c/{name}"
                    if os.path.lexists(p):
                        os.unlink(p)
                    os.symlink(P(i), p)
                    time.sleep(0.02)
                assert g.register(mine)
            g.Roots.count = renews
            assert g.account(mine) and len(rounds) == 5 and copied("c") == [6], (rounds, copied("c"))
            g.Roots.count = count
            # made anew once, in the last round, which others' new links brought about: that holds
            assert g.account(mine) and copied("c") == [6], copied("c")
            rounds = []
            def renews_once(self, failed):
                count(self, failed)
                rounds.append(1)
                os.symlink(P(3), f"{top}/own/gone/k{len(rounds)}")
                if len(rounds) == 5:
                    os.unlink(f"{top}/own/c/r1")
                    os.symlink(P(5), f"{top}/own/c/r1")
                time.sleep(0.02)
                assert g.register(mine)
            g.Roots.count = renews_once
            assert g.account(mine) and len(rounds) == 5 and copied("c") == [5, 6], (rounds, copied("c"))
            g.Roots.count = count
            assert g.account(mine) and copied("c") == [5], copied("c")
            for i in range(1, 6):
                os.unlink(f"{top}/own/gone/k{i}")
            for name in ("r1", "r2"):
                os.unlink(f"{top}/own/c/{name}")
            assert g.register(mine) and g.account(mine) and copied("c") == [2], copied("c")
            # a container whose directory appears while account() counts
            count = g.Roots.count
            def appears(self, failed):
                count(self, failed)
                if not os.path.isdir(f"{top}/own/during"):
                    os.mkdir(f"{top}/own/during")
                    os.symlink(P(4), f"{top}/own/during/x")
                    assert g.register(mine)
            g.Roots.count = appears
            assert g.account(mine) and copied("during") == [4], copied("during")
            g.Roots.count = count
            # older code finds nothing in the state that it doesn't know
            with open(f"{top}/own-state/state.json") as h:
                s = g.json.load(h)
            assert not any(s["containers"].values()) and s["own"]["c"], s
            # days start when a link is first seen here, however old it is
            real_time = time.time
            late = {**mine, "rootsDir": f"{top}/late-roots", "stateDir": f"{top}/late-state"}
            for d in ("late-roots", "late-state"):
                os.mkdir(f"{top}/{d}")
            time.time = lambda: real_time() + 100 * g.DAY
            assert g.register(late) and len(os.listdir(f"{top}/late-roots/c")) == 1
            time.time = real_time
            with open(f"{top}/own-state/own-used.json", "w") as h:
                g.json.dump({"at": time.time(), "links": {"c": {"/nix/var/nix/gcroots/sub/b": P(2)}}}, h)
            with open(f"{top}/own-state/state.json") as h:
                s = g.json.load(h)
            for records in s["own"].values():
                for r in records.values():
                    r["age"] = 91 * g.DAY
            with open(f"{top}/own-state/state.json", "w") as h:
                g.json.dump(s, h)
            for _ in range(3):  # and it doesn't come back
                assert g.register(mine) and copied("c") == [2] and copied("gone") == [], (copied("c"), copied("gone"))
            os.unlink(f"{top}/own/c/sub/b")
            assert g.register(mine) and 2 not in copied("c"), copied("c")

            # own links count by the paths they name: jobs that each link all they use name few
            for d in ("jobs/c", "jobs-roots", "jobs-state"):
                os.makedirs(f"{top}/{d}")
            jobs = {**mine, "ownDir": f"{top}/jobs", "rootsDir": f"{top}/jobs-roots", "stateDir": f"{top}/jobs-state",
                    "containers": {"c": {**conf["containers"]["c"], "maxBytes": 1000}}}
            def jobs_kept():
                d = f"{top}/jobs-roots/c"
                return {int(os.readlink(f"{d}/{n}")[11:43]) for n in os.listdir(d)}
            for i in (1, 2, 3, 2, 3, 2, 3, 2):
                os.symlink(P(i), f"{top}/jobs/c/j{len(os.listdir(f'{top}/jobs/c'))}")
                time.sleep(0.02)
            assert g.register(jobs) and g.account(jobs) and jobs_kept() == {1, 2, 3}, jobs_kept()
            for i in (4, 5, 6):
                os.symlink(P(i), f"{top}/jobs/c/k{i}")
                time.sleep(0.02)
            assert g.register(jobs) and g.account(jobs) and jobs_kept() == {2, 3, 4, 5, 6}, jobs_kept()

            # more links than records are kept (4 * maxLinks): duplicates go first, not the only link to
            # a path, nor a registered one
            for d in ("dup/c", "dup-auto", "dup-roots", "dup-state"):
                os.makedirs(f"{top}/{d}")
            dup = {**jobs, "ownDir": f"{top}/dup", "autoDir": f"{top}/dup-auto", "rootsDir": f"{top}/dup-roots",
                   "stateDir": f"{top}/dup-state"}
            def dup_kept():
                d = f"{top}/dup-roots/c"
                return {int(os.readlink(f"{d}/{n}")[11:43]) for n in os.listdir(d)}
            os.symlink(P(3), f"{top}/dup/c/only")
            os.symlink(P(7), f"{top}/c/out")
            os.symlink("/out", f"{top}/dup-auto/out")
            time.sleep(0.02)
            for i in range(50):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/d{i}")
            for _ in range(2):
                assert g.register(dup) and dup_kept() == {1, 2, 3, 7}, dup_kept()
                assert g.account(dup) and dup_kept() == {1, 2, 3, 7}, dup_kept()
            assert len(os.listdir(f"{top}/dup-roots/c")) <= 21  # 4 * maxLinks own ones, and the registered
            # nor do they add up from run to run
            for i in range(30):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/f{i}")
            assert g.register(dup) and dup_kept() == {1, 2, 3, 7}, dup_kept()
            assert len(os.listdir(f"{top}/dup-roots/c")) <= 21, os.listdir(f"{top}/dup-roots/c")
            os.unlink(f"{top}/c/out")
            # one in use counts as such already when it is the one too many
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            os.symlink(P(3), f"{top}/dup/c/busy")
            time.sleep(0.02)
            for i in range(40):
                os.symlink(P(100 + i), f"{top}/dup/c/n{i}")
            with open(f"{top}/dup-state/own-used.json", "w") as h:
                g.json.dump({"at": time.time(), "links": {"c": {"/nix/var/nix/gcroots/busy": P(3)}}}, h)
            def dup_anew():
                os.unlink(f"{top}/dup-state/state.json")
                os.makedirs(f"{top}/dup-roots/c", exist_ok=True)
                for n in os.listdir(f"{top}/dup-roots/c"):
                    os.unlink(f"{top}/dup-roots/c/{n}")
            dup_anew()
            assert g.register(dup) and 3 in dup_kept(), dup_kept()
            # links to more paths than can be kept don't push out a registered one
            os.symlink(P(7), f"{top}/c/out")
            for _ in range(2):
                assert g.register(dup) and 7 in dup_kept(), dup_kept()
            os.unlink(f"{top}/c/out")
            # nor does a link that is gone stand for one that is still there
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            os.unlink(f"{top}/dup-state/own-used.json")
            dup_anew()
            os.symlink(P(4), f"{top}/dup/c/stays")
            time.sleep(0.02)
            for i in range(60):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/d{i}")
            time.sleep(0.02)
            os.symlink(P(4), f"{top}/dup/c/job")
            assert g.register(dup) and 4 in dup_kept(), dup_kept()
            os.unlink(f"{top}/dup/c/job")
            assert g.register(dup) and 4 in dup_kept(), dup_kept()

            # a path past maxLinks others goes before duplicates do: those others may all be refused
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_anew()
            os.symlink(P(4), f"{top}/dup/c/good")
            time.sleep(0.02)
            for i in range(20):
                os.symlink(P(3), f"{top}/dup/c/d{i}")
            time.sleep(0.02)
            for i in range(4):
                os.symlink(P(100 + i), f"{top}/dup/c/none{i}")
            for _ in range(2):
                assert g.register(dup) and g.account(dup) and dup_kept() == {3, 4}, dup_kept()
            # a link made anew under another name: its path has a root all the time
            os.rename(f"{top}/dup/c/good", f"{top}/dup/c/moved")
            root_one = g.Roots.root
            def always(self, *a, **k):
                assert 4 in dup_kept(), "no root meanwhile"
                root_one(self, *a, **k)
                assert 4 in dup_kept(), "no root meanwhile"
            g.Roots.root = always
            assert g.register(dup) and 4 in dup_kept(), dup_kept()
            g.Roots.root = root_one

            # the same with more new links than there is room for in one run
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_anew()
            os.symlink(P(4), f"{top}/dup/c/good")
            time.sleep(0.02)
            assert g.register(dup)
            os.rename(f"{top}/dup/c/good", f"{top}/dup/c/moved")
            time.sleep(0.02)
            for i in range(60):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/d{i}")
            g.Roots.root = always
            assert g.register(dup) and 4 in dup_kept(), dup_kept()
            g.Roots.root = root_one

            # links below what is a symlink now leave no record: those never ended, and took the others' places
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_anew()
            os.symlink(P(7), f"{top}/c/out")
            os.mkdir(f"{top}/dup/c/run")
            for i in range(20):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/run/l{i}")
            time.sleep(0.02)
            assert g.register(dup) and 7 in dup_kept(), dup_kept()
            os.rename(f"{top}/dup/c/run", f"{top}/dup/c/old")
            os.symlink("old", f"{top}/dup/c/run")
            def below_link(fd, rel):
                if rel.startswith("run/"):
                    raise g.Refused("below a symlink or another mount")
                return read_link(fd, rel)
            read_link, g.read_link = g.read_link, below_link
            for _ in range(2):
                assert g.register(dup) and g.account(dup) and dup_kept() == {1, 2, 7}, dup_kept()
            g.read_link = read_link
            os.unlink(f"{top}/c/out")
            os.unlink(f"{top}/dup/c/run")
            __import__('shutil').rmtree(f"{top}/dup/c/old")

            # nor does a link that names nothing in the store now
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_anew()
            os.symlink(P(4), f"{top}/dup/c/stays")
            time.sleep(0.02)
            for i in range(60):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/d{i}")
            time.sleep(0.02)
            os.symlink(P(4), f"{top}/dup/c/job")
            assert g.register(dup) and 4 in dup_kept(), dup_kept()
            os.unlink(f"{top}/dup/c/job")
            os.symlink("/tmp/x", f"{top}/dup/c/job")
            assert g.register(dup) and 4 in dup_kept(), dup_kept()

            # what is gone goes first: it takes no place from a registered link
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_anew()
            os.symlink(P(7), f"{top}/c/out")
            for i in range(19):
                os.symlink(P(1 + i % 2), f"{top}/dup/c/d{i}")
            time.sleep(0.02)
            assert g.register(dup) and 7 in dup_kept(), dup_kept()
            for i in range(19):
                os.unlink(f"{top}/dup/c/d{i}")
            for i in range(30):
                os.symlink(P(3 + i % 2), f"{top}/dup/c/e{i}")
            assert g.register(dup) and dup_kept() == {3, 4, 7}, dup_kept()
            os.unlink(f"{top}/c/out")

            # two links that take each other's place under a new name, and a path too big to count is asked once
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_anew()
            os.symlink(P(4), f"{top}/dup/c/a")
            assert g.register(dup)
            time.sleep(0.02)
            os.symlink(P(4), f"{top}/dup/c/b")
            time.sleep(0.02)
            os.unlink(f"{top}/dup/c/a")
            os.symlink(P(5), f"{top}/dup/c/a")
            g.Roots.root = always
            assert g.register(dup) and dup_kept() == {4, 5}, dup_kept()
            g.Roots.root = root_one
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            for i in range(10):
                os.symlink(P(3), f"{top}/dup/c/d{i}")
            closure = g.Store.closure
            for passed in (0, 10):  # refused in choose(), in count()
                calls = []
                def rows(self, node, *a):
                    if len(a) < 3:  # base()'s
                        return closure(self, node, *a)
                    calls.append(1)
                    if len(calls) > passed:
                        raise g.TooManyRows
                    return closure(self, node, *a)
                g.Store.closure = rows
                assert g.register(dup) and g.account(dup) and len(calls) == passed + 1, calls
            g.Store.closure = closure

            # previous takes over what current named, which names something new: both known, the path has a root all the time
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            for old, new in ((1, 4), (4, 5)):
                for n, i in (("previous", old), ("current", new)):
                    if os.path.lexists(f"{top}/dup/c/{n}"):
                        os.unlink(f"{top}/dup/c/{n}")
                    os.symlink(P(i), f"{top}/dup/c/{n}")
                    time.sleep(0.02)
                if old == 4:
                    g.Roots.root = always
                assert g.register(dup) and {old, new} <= dup_kept(), dup_kept()
                g.Roots.root = root_one
            # one that is recorded stays when the reading ends before it (OWN_ENTRIES), or misses it
            own_links = g.Container.own_links
            g.Container.own_links = lambda self, progress: []
            assert g.register(dup) and {4, 5} <= dup_kept(), dup_kept()
            g.Container.own_links = own_links
            # runs that are stopped before check() don't add up
            check = g.Roots.check
            g.Roots.check = stop
            for turn in range(6):
                for n in os.listdir(f"{top}/dup/c"):
                    os.unlink(f"{top}/dup/c/{n}")
                for i in range(25):
                    os.symlink(P(1 + i % 7), f"{top}/dup/c/t{turn}-{i}")
                try:
                    g.register(dup)
                    raise AssertionError
                except SystemExit:
                    pass
                assert len(os.listdir(f"{top}/dup-roots/c")) <= 60, turn
            g.Roots.check = check
            assert g.register(dup) and len(os.listdir(f"{top}/dup-roots/c")) <= 20
            # several stopped runs, each with a new target: what `previous` names keeps its root
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            os.symlink(P(1), f"{top}/dup/c/previous")
            time.sleep(0.02)
            os.symlink(P(2), f"{top}/dup/c/current")
            assert g.register(dup) and dup_kept() == {1, 2}, dup_kept()
            def full(self, name, n, store, *a, **k):
                if store == P(2):
                    raise SystemExit
                return root_one(self, name, n, store, *a, **k)
            g.Roots.root = full
            for i in (2, 3, 4):
                if i == 2:
                    os.unlink(f"{top}/dup/c/previous")
                    os.symlink(P(2), f"{top}/dup/c/previous")
                    time.sleep(0.02)
                os.unlink(f"{top}/dup/c/current")
                os.symlink(P(i + 1), f"{top}/dup/c/current")
                try:
                    g.register(dup)
                    raise AssertionError
                except SystemExit:
                    pass
                assert {2, i + 1} <= dup_kept(), (i, dup_kept())
            g.Roots.root = root_one
            assert g.register(dup) and dup_kept() == {2, 5}, dup_kept()
            # links past their days take no place from the others
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            os.symlink(P(4), f"{top}/dup/c/good")
            time.sleep(0.02)
            for i in range(20):
                os.symlink(P(100 + i), f"{top}/dup/c/old{i}")
            assert g.register(dup)
            with open(f"{top}/dup-state/state.json") as h:
                aged = g.json.load(h)
            for p, r in aged["own"]["c"].items():
                if "/old" in p:
                    r["age"] = 100 * 86400
            with open(f"{top}/dup-state/state.json", "w") as h:
                g.json.dump(aged, h)
            assert g.register(dup) and dup_kept() == {4}, dup_kept()
            # one that is swapped for something unreadable after take_up_own() leaves no record
            def refuses(fd, rel):
                if rel == "good":
                    raise g.Refused("swapped")
                return read_link(fd, rel)
            read_link, g.read_link = g.read_link, refuses
            assert g.register(dup)
            g.read_link = read_link
            with open(f"{top}/dup-state/state.json") as h:
                assert "/nix/var/nix/gcroots/good" not in g.json.load(h)["own"]["c"]

            # Runs that are stopped. First: a spare root's days start when it is made, so account(), which
            # systemd starts after such a run, leaves it, however old the root was that it comes from.
            def dup_empty():
                for n in os.listdir(f"{top}/dup/c"):
                    os.unlink(f"{top}/dup/c/{n}")
                for n in os.listdir(f"{top}/dup-auto"):
                    os.unlink(f"{top}/dup-auto/{n}")
                dup_anew()
            def dup_link(n, i):
                if os.path.lexists(f"{top}/dup/c/{n}"):
                    os.unlink(f"{top}/dup/c/{n}")
                os.symlink(P(i), f"{top}/dup/c/{n}")
                time.sleep(0.02)
            def dup_registered(n, i):
                for p, to in ((f"{top}/c/{n}", P(i)), (f"{top}/dup-auto/{n}", f"/{n}")):
                    if os.path.lexists(p):
                        os.unlink(p)
                    os.symlink(to, p)
            def dup_stopped():
                try:
                    g.register(dup)
                except SystemExit:
                    return
                raise AssertionError("not stopped")
            dup_check = g.Roots.check
            dup_empty()
            dup_link("previous", 1)
            dup_link("current", 2)
            assert g.register(dup) and g.account(dup) and dup_kept() == {1, 2}, dup_kept()
            for n in os.listdir(f"{top}/dup-roots/c"):
                os.utime(f"{top}/dup-roots/c/{n}", (time.time() - 30 * 86400,) * 2, follow_symlinks=False)
            with open(f"{top}/dup-state/state.json") as h:
                month = g.json.load(h)
            month["lost"] = 30 * 86400
            with open(f"{top}/dup-state/state.json", "w") as h:
                g.json.dump(month, h)
            dup_link("previous", 2)
            dup_link("current", 3)
            def one_root(self, *a, **k):
                root_one(self, *a, **k)
                raise SystemExit
            g.Roots.root = one_root
            dup_stopped()
            g.Roots.root = root_one
            assert {2, 3} <= dup_kept(), dup_kept()
            assert g.account(dup) and {2, 3} <= dup_kept(), dup_kept()
            assert g.register(dup) and dup_kept() == {2, 3}, dup_kept()
            # an own link that is gone keeps its root until the registered ones are read: one may name its path
            dup_empty()
            dup_link("gone", 5)
            dup_registered("moved", 4)
            assert g.register(dup) and g.account(dup) and dup_kept() == {4, 5}, dup_kept()
            os.unlink(f"{top}/dup/c/gone")
            os.unlink(f"{top}/c/moved")
            os.symlink(P(5), f"{top}/c/moved")
            g.Roots.check = stop
            dup_stopped()
            assert 5 in dup_kept(), dup_kept()
            assert g.account(dup) and 5 in dup_kept(), dup_kept()
            g.Roots.check = dup_check
            assert g.register(dup) and dup_kept() == {5}, dup_kept()
            # the same for a path that only a spare root holds, whose link is gone by the next run
            dup_empty()
            dup_link("current", 2)
            assert g.register(dup) and dup_kept() == {2}, dup_kept()
            dup_link("current", 3)
            g.Roots.check = stop
            dup_stopped()
            g.Roots.check = dup_check
            os.unlink(f"{top}/dup/c/current")
            dup_link("previous", 2)
            unroot_one = g.Roots.unroot
            def looks(what):
                def f(self, *a, **k):
                    what(self, *a, **k)
                    assert 2 in dup_kept(), "no root meanwhile"
                return f
            g.Roots.root, g.Roots.unroot = looks(root_one), looks(unroot_one)
            assert g.register(dup) and dup_kept() == {2}, dup_kept()
            g.Roots.root, g.Roots.unroot = root_one, unroot_one
            # where more are gone than may wait, one for each path that is wanted waits before the others
            dup_empty()
            dup_link("only", 4)
            for i in range(19):
                dup_link(f"d{i}", 1 + i % 2)
            g.Roots.check = stop
            dup_stopped()
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            for i in range(20):
                dup_link(f"e{i}", 1 + i % 2)
            dup_stopped()
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_link("again", 4)
            def four(self, *a, **k):
                assert 4 in dup_kept(), "no root meanwhile"
                root_one(self, *a, **k)
            g.Roots.root = four
            dup_stopped()
            g.Roots.root, g.Roots.check = root_one, dup_check
            assert g.register(dup) and dup_kept() == {4}, dup_kept()
            # all links changed under the same names before each of several stopped runs: default.nix's bound
            dup_empty()
            g.Roots.check = stop
            for turn in range(7):
                for i in range(20):
                    p = f"{top}/dup/c/a{i}"
                    if os.path.lexists(p):
                        os.unlink(p)
                    os.symlink(P(1 + (i + 7 * turn) % 55), p)
                for i in range(40):
                    dup_registered(f"b{i}", 1 + (i + 7 * turn) % 55)
                time.sleep(0.02)
                dup_stopped()
                assert len(os.listdir(f"{top}/dup-roots/c")) <= 24 * 5, (turn, len(os.listdir(f"{top}/dup-roots/c")))
            assert len(os.listdir(f"{top}/dup-roots/c")) == 60 + 8 * 5, len(os.listdir(f"{top}/dup-roots/c"))
            g.Roots.check = dup_check
            assert g.register(dup) and len(os.listdir(f"{top}/dup-roots/c")) <= 8 * 5
            for i in range(40):
                os.unlink(f"{top}/c/b{i}")
            # own records don't count when registered links are held to their number while they are read
            dup_empty()
            for i in range(20):
                dup_link(f"a{i}", 1 + i % 2)
            assert g.register(dup)
            for i in range(30):
                dup_registered(f"b{i}", 10 + i)
            take_own = g.Roots.take_up_own
            def all_read(self, *a, **k):
                assert set(range(10, 40)) <= dup_kept(), dup_kept()
                return take_own(self, *a, **k)
            g.Roots.take_up_own = all_read
            assert g.register(dup)
            g.Roots.take_up_own = take_own
            for i in range(30):
                os.unlink(f"{top}/c/b{i}")
            # forgetting a link after a stopped run forgets its spare root, too
            dup_empty()
            dup_link("current", 2)
            assert g.register(dup)
            dup_link("current", 3)
            g.Roots.check = stop
            dup_stopped()
            g.Roots.check = dup_check
            assert dup_kept() == {2, 3}, dup_kept()
            with open(f"{top}/dup.json", "w") as h:
                g.json.dump(dup, h)
            os.environ["GUEST_GCROOTS_CONFIG"] = f"{top}/dup.json"
            g.sys.argv = ["guest-gcroots", "forget", "c", "/nix/var/nix/gcroots/current"]
            g.main()
            assert not os.path.isdir(f"{top}/dup-roots/c") or not dup_kept(), dup_kept()

            # after a stopped run a link that is gone, but not dropped yet, takes no share from the others
            dup_empty()
            small = {**dup, "containers": {"c": {**dup["containers"]["c"], "maxBytes": 120}}}  # two paths of 40 as pins
            def small_stopped():
                g.Roots.check = stop
                try:
                    g.register(small)
                    raise AssertionError("not stopped")
                except SystemExit:
                    pass
                g.Roots.check = dup_check
            dup_link("stays", 1)
            dup_link("goes", 2)
            assert g.register(small) and g.account(small) and dup_kept() == {1, 2}, dup_kept()
            os.unlink(f"{top}/dup/c/goes")
            dup_link("new", 3)
            small_stopped()
            assert g.account(small) and {1, 3} <= dup_kept(), dup_kept()
            assert g.register(small) and dup_kept() == {1, 3}, dup_kept()
            assert g.account(small) and dup_kept() == {1, 3}, dup_kept()
            # one that is back, as it was, is counted again
            own_links = g.Container.own_links
            container_read = g.Container.read
            g.Container.own_links = lambda self, progress: [x for x in own_links(self, progress) if not x[1].endswith("/stays")]
            g.Container.read = lambda self, path, new=False: None if path.endswith("/stays") else container_read(self, path, new)
            small_stopped()
            g.Container.own_links, g.Container.read = own_links, container_read
            assert g.register(small)
            with open(f"{top}/dup-state/state.json") as h:
                back = g.json.load(h)["own"]["c"]["/nix/var/nix/gcroots/stays"]
            assert "gone" not in back and "kept" not in back, back
            # a spare root that could not be made isn't taken for one
            dup_empty()
            dup_link("current", 4)
            assert g.register(dup)
            r = g.Roots(dup)
            utime = os.utime
            def no_space(p, *a, **k):
                raise OSError(28, "No space left on device")
            os.utime = no_space
            name = g.link_name("/nix/var/nix/gcroots/current")
            try:
                r.root("c", name, P(5))
                raise AssertionError
            except OSError:
                pass
            os.utime = utime
            r.root("c", name, P(5))
            assert dup_kept() == {4, 5} and r.spares == {"c": 1}, (dup_kept(), r.spares)
            # and one that is removed makes room
            r.unroot("c", "/nix/var/nix/gcroots/current")
            assert not dup_kept() and r.spares == {"c": 0}, (dup_kept(), r.spares)
            r.lock.close()
            # a forgotten link has no root, so it is not the one that waits for a path
            dup_empty()
            dup_link("only", 4)
            for i in range(18):
                dup_link(f"d{i}", 1 + i % 2)
            dup_link("forgotten", 4)
            assert g.register(dup)
            with open(f"{top}/dup-state/state.json") as h:
                s = g.json.load(h)
            f = s["own"]["c"]["/nix/var/nix/gcroots/forgotten"]
            f["forgotten"] = f["registered"]
            with open(f"{top}/dup-state/state.json", "w") as h:
                g.json.dump(s, h)
            assert g.account(dup) and dup_kept() == {1, 2, 4}, dup_kept()
            g.Roots.check = stop
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            for i in range(20):
                dup_link(f"e{i}", 1 + i % 2)
            dup_stopped()
            for n in os.listdir(f"{top}/dup/c"):
                os.unlink(f"{top}/dup/c/{n}")
            dup_link("again", 4)
            g.Roots.root = four
            dup_stopped()
            g.Roots.root, g.Roots.check = root_one, dup_check

            # links that are there, but more than are chosen, and refused by the limit: stopped runs in a row
            # don't give them roots
            connect = g.Store.connect
            def more_paths(self):
                connect(self)
                self.db.executemany("insert into ValidPaths values (?, ?, 40)", [(i, P(i)) for i in range(9, 41)])
            g.Store.connect = more_paths
            dup_empty()
            for i in range(20):
                dup_link(f"a{i}", 1 + i)
            assert g.register(small) and g.account(small) and len(dup_kept()) == 2, dup_kept()
            for i in range(20):
                dup_link(f"b{i}", 21 + i)
            for turn in range(3):
                small_stopped()
                assert g.account(small) and len(dup_kept()) <= 4, (turn, dup_kept())
            assert g.register(small) and g.account(small) and len(dup_kept()) == 2, dup_kept()
            g.Store.connect = connect
            # one that comes back while account() counts, which left it out, waits for a count of its own
            dup_empty()
            for n, i in (("B", 1), ("C", 2), ("D", 3)):
                dup_link(n, i)
            assert g.register(small) and g.account(small) and dup_kept() == {2, 3}, dup_kept()
            os.unlink(f"{top}/dup/c/C")
            g.Container.own_links = lambda self, progress: [x for x in own_links(self, progress) if not x[1].endswith("/B")]
            g.Container.read = lambda self, path, new=False: None if path.endswith("/B") else container_read(self, path, new)
            small_stopped()
            count, counts = g.Roots.count, []
            def back_meanwhile(self, failed):
                count(self, failed)
                counts.append(1)
                if len(counts) == 1:
                    g.Container.own_links, g.Container.read = own_links, container_read
                    assert g.register(small)
            g.Roots.count = back_meanwhile
            assert g.account(small) and dup_kept() == {1, 3}, dup_kept()
            # one that was never counted before it went doesn't make account() count again and again
            dup_empty()
            dup_link("brief", 1)
            small_stopped()
            os.unlink(f"{top}/dup/c/brief")
            small_stopped()
            counts = [1]
            assert g.account(small) and len(counts) == 2, counts
            g.Roots.count = count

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
            # no failure: the link itself is known and rooted, only its kind isn't
            assert g.register(conf) and 7 in rooted(), rooted()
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
            assert g.account(conf) and 6 in rooted(), rooted()  # (5 until the next good run)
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
        host.succeed(
            "s=$(dirname $(grep -o '/nix/store/[^ ]*/[$]script' $(readlink -f $(command -v guest-gcroots))))/guest-gcroots.py; "
            "PYTHONDONTWRITEBYTECODE=1 ${pkgs.python3}/bin/python3 /tmp/unit.py $s"
        )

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

    SWEEP = "/var/lib/guest-gcroots/sweep.json"
    G = "/nix/var/nix/gcroots"
    P = "/nix/var/nix/profiles"

    def sweep():
        host.succeed("systemctl start gcroots-sweep.service")

    def older(days, *paths):
        """As if that many days of sweeps had passed for these."""
        s = json.loads(host.succeed(f"cat {SWEEP}"))
        s["watched"] += days * 86400
        for p in paths:
            if p in s["ages"]:
                s["ages"][p]["age"] += days * 86400
            if p in s["blocked"]:
                s["blocked"][p][1] += days * 86400
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {SWEEP}")

    def sweep_with(*lines):
        """A sweep with the installed code, after these lines have changed its module `m`."""
        tool = "$(readlink -f $(command -v guest-gcroots))"
        conf = host.succeed(f"grep -o 'GUEST_GCROOTS_SWEEP=.*' {tool} | cut -d= -f2").strip()
        code = host.succeed(f"grep -o '/nix/store/[^ ]*/[$]script' {tool}").strip().removesuffix("/$script")
        script = "\n".join([
            "import importlib.util, sys",
            f"s = importlib.util.spec_from_file_location('sweep', '{code}/sweep.py'); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)",
            *lines,
            "sys.argv = ['x', 'sweep']; m.main()",
        ])
        host.succeed(f"printf '%s\\n' {shlex.quote(script)} > /tmp/sweep-with.py; "
                     f"GUEST_GCROOTS_SWEEP={conf} ${pkgs.python3}/bin/python3 -B /tmp/sweep-with.py >&2")

    def there(*paths):
        return [host.execute(f"test -L {p}")[0] == 0 for p in paths]

    with subtest("sweep: old links in a container's own gcroots end, what runs stays"):
        # as the spaces have it: a mount of its own
        # before its start: over a running one's it would hide the guest's own, idmapped one
        host.succeed(f"systemctl stop container@two; mount --bind {G}/per-container/two {G}/per-container/two; systemctl start container@two")
        host.wait_until_succeeds("nixos-container run two -- systemctl is-active multi-user.target", timeout=120)
        old, busy, deep = (build("two", n) for n in ("d-old", "d-busy", "d-deep"))
        root("two", f"mkdir -p {G}/jobs/a/b; ln -s {old} {G}/old; ln -s {busy} {G}/busy; ln -s {deep} {G}/jobs/a/b/deep")
        # an mtime of the future or the past changes nothing
        root("two", f"touch -h -d '+900 days' {G}/old")
        root("two", f"systemd-run --unit=named {BB}/bin/sh -c 'while :; do {BB}/bin/sleep 1; done' {busy}")
        c = f"{G}/per-container/two"
        gc()
        sweep()
        assert there(f"{c}/old", f"{c}/busy", f"{c}/jobs/a/b/deep") == [True] * 3
        older(31, f"{c}/old", f"{c}/busy", f"{c}/jobs/a/b/deep")
        # built after the first GC, which would have taken it
        new = build("two", "d-new")
        root("two", f"ln -s {new} {G}/new")
        # made anew: its days start anew
        root("two", f"ln -sfn {deep} {G}/jobs/a/b/deep")
        print(host.succeed("guest-gcroots plan; guest-gcroots all"))
        assert there(f"{c}/old") == [True], "plan removed something"
        sweep()
        assert there(f"{c}/old", f"{c}/busy", f"{c}/jobs/a/b/deep", f"{c}/new") == [False, True, True, True]
        gc()
        assert not valid(old) and valid(busy) and valid(new) and valid(deep)
        # its process gone, it ends too
        root("two", "systemctl stop named")
        sweep()
        older(31, f"{c}/busy")
        sweep()
        assert there(f"{c}/busy") == [False]
        # what the machine and the containers run
        for link in ("/run/current-system", "/run/booted-system"):
            assert valid(host.succeed(f"readlink -f {link}").strip())
        assert there(f"{G}/current-system", f"{G}/booted-system") == [True, True]
        for x in ("one", "two"):
            root(x, "readlink -e /run/current-system/sw/bin/bash")
        root("two", f"rm -r {G}/jobs {G}/new")

    with subtest("sweep: a container's limit takes its own oldest, nobody else's"):
        mine = build("one", "n-mine")
        root("one", f"ln -s {mine} {G}/mine")
        big = []
        for i in range(4):
            big.append(build("two", f"n-big{i}", mib=15))
            root("two", f"ln -s {big[-1]} {G}/b{i}; sleep 1.1")
        sweep()
        # 40 MiB: the two newest
        assert there(*[f"{c}/b{i}" for i in range(4)]) == [False, False, True, True], host.succeed("guest-gcroots all")
        assert there(f"{G}/per-container/one/mine") == [True]
        root("two", f"rm {G}/b*")
        root("one", f"rm {G}/mine")

    with subtest("sweep: a root of nobody is reported and ends"):
        sweep()
        host.succeed("guest-gcroots check")
        lost = build("two", "o-lost")
        host.succeed(f"mkdir -p {G}/per-container/gone {G}/oldjob; ln -s {lost} {G}/per-container/gone/x; ln -s {lost} {G}/oldjob/x")
        out = host.fail("guest-gcroots check")
        assert "no owner" in out and "oldjob" in out and "gone" in out, out
        sweep()
        assert "gcroots_ownerless 2" in host.succeed("cat /run/gcroots-sweep/gcroots.prom")
        older(29, f"{G}/per-container/gone/x", f"{G}/oldjob/x")
        sweep()
        assert there(f"{G}/per-container/gone/x", f"{G}/oldjob/x") == [True, True]
        older(2, f"{G}/per-container/gone/x", f"{G}/oldjob/x")
        sweep()
        assert there(f"{G}/per-container/gone/x", f"{G}/oldjob/x") == [False, False]
        host.succeed("guest-gcroots check")
        gc()
        assert not valid(lost)

    with subtest("sweep: profiles; the previous system stays, an idle user's and a guest's end"):
        gens = [build("two", f"p-sys{i}") for i in range(3)]
        for i, p in enumerate(gens):
            host.succeed(f"ln -s {p} {P}/system-{100 + i}-link")
        # 101 was active before 102: the one to roll back to
        host.succeed(f"cp -P {P}/system /tmp/system.link 2>/dev/null || true; ln -sfn system-101-link {P}/system")
        sweep()
        host.succeed(f"ln -sfn system-102-link {P}/system")
        prof = build("two", "p-prof")
        root("two", f"ln -s {prof} {P}/tool-1-link; ln -s tool-1-link {P}/tool")
        host.succeed(f"mkdir -p {P}/per-user/leftuser; ln -s {prof} {P}/per-user/leftuser/profile-1-link; ln -s profile-1-link {P}/per-user/leftuser/profile")
        guest_profile = f"{P}/per-container/two/tool-1-link"
        left = f"{P}/per-user/leftuser/profile-1-link"
        sweep()
        sys_links = [f"{P}/system-{100 + i}-link" for i in range(3)]
        # 100 was never active while swept, so its days ran
        older(200, *sys_links, left, guest_profile)
        sweep()
        assert there(*sys_links) == [False, True, True], host.succeed("guest-gcroots all")
        assert there(left, f"{P}/per-user/leftuser/profile") == [False, False]
        # in use while its container runs
        assert there(guest_profile) == [True]
        host.succeed(f"rm {P}/system-10?-link {P}/system; [ ! -L /tmp/system.link ] || cp -P /tmp/system.link {P}/system")
        root("two", f"rm {P}/tool {P}/tool-1-link")

    with subtest("sweep: no link leads it out of its directories"):
        host.succeed(f"mkdir -p /etc/away && ln -s {repl} /etc/away/x && ln -s {repl} {G}/test-away")
        root("two", f"ln -s /etc/away {G}/dir; ln -s /etc/away/x {G}/hop; ln -s {G}/per-container/one {G}/neighbour; mkfifo {G}/fifo; "
                    f"touch {G}/$(basename {repl})")
        sweep()
        s = json.loads(host.succeed(f"cat {SWEEP}"))["ages"]
        # a second hop and a file named like a path hold nothing in there (only links into the store are copied)
        name = repl.split("/")[-1]
        assert not any("/hop" in p or name in p or "/dir/" in p or "/neighbour/" in p for p in s if p.startswith(c)), s
        assert there("/etc/away/x", f"{c}/dir") == [True, True]
        root("two", f"rm {G}/hop {G}/{name}")
        # a directory swapped for a link to the host's while it runs
        root("two", f"rm -r {G}/dir {G}/neighbour {G}/fifo; mkdir {G}/d; ln -s {repl} {G}/d/x; ln -s /etc/away {G}/e")
        sweep()
        older(31, f"{c}/d/x")
        root("two", f"systemd-run --unit=swap2 bash -c 'cd {G}; while :; do mv -T d d1; mv -T e d; mv -T d e; mv -T d1 d; done'")
        for _ in range(15):
            sweep()
            assert there("/etc/away/x") == [True]
        root("two", f"systemctl stop swap2; rm -rf {G}/d {G}/d1 {G}/e")
        host.succeed(f"rm -r /etc/away {G}/test-away")
        # its root works against the limit: links that change all the time,
        # a profile that names something else, a flood, any depth
        fat = [build("two", f"f{i}", mib=30) for i in range(2)]
        root("two", f"ln -s {fat[0]} {G}/f0; ln -s {fat[1]} {G}/f1; ln -s {fat[0]} {P}/t-1-link; ln -s x/t-1-link {P}/t; ln -s {fat[1]} {P}/u-1-link; ln -s x/u-1-link {P}/u")
        root("two", f"systemd-run --unit=touch bash -c 'while :; do touch -h {G}/f0 {G}/f1; done'")
        sweep()
        assert there(f"{c}/f0", f"{c}/f1").count(True) == 1, host.succeed("guest-gcroots all")
        older(100, f"{P}/per-container/two/t-1-link", f"{P}/per-container/two/u-1-link")
        sweep()
        assert there(f"{P}/per-container/two/t-1-link", f"{P}/per-container/two/u-1-link") == [False, False]
        root("two", f"systemctl stop touch; rm -f {G}/f0 {G}/f1 {P}/t {P}/u")
        d = "/".join(["d"] * 30)
        root("two", f"mkdir -p {G}/{d}; ln -s {repl} {G}/{d}/x")
        sweep()
        host.fail(f"test -e {c}/{d}/x")
        root("two", f"rm -rf {G}/d; mkdir {G}/many; cd {G}/many; for i in $(seq 10100); do echo l$i; done | xargs -n 500 bash -c 'for i; do ln -s {repl} $i; done' _")
        other = build("one", "z-other")
        root("one", f"ln -s {other} {G}/other")
        sweep()
        host.fail(f"test -e {c}/many")
        assert there(f"{G}/per-container/one/other") == [True]
        root("one", f"rm {G}/other")
        # a process in a cgroup of any name stops nothing
        host.succeed("${pkgs.python3}/bin/python3 /etc/odd-cgroup.py")
        sweep()
        # a damaged state ends nothing
        root("two", f"ln -s {repl} {G}/keep")
        sweep()
        host.succeed(f"echo '{{' > {SWEEP}")
        sweep()
        assert there(f"{c}/keep") == [True]
        root("two", f"rm {G}/keep")
        host.succeed(f"umount {G}/per-container/two")

    with subtest("sweep: links registered with the daemon count for the container whose they are"):
        # one's home and two's tree are directories here, so their paths name links that exist
        auto = f"{G}/auto"
        paths = [build("two", f"r{i}", mib=30) for i in range(2)]
        mine = build("one", "r-mine", mib=30)
        root("two", f"ln -s {paths[0]} /home/alice/r0; ln -s {paths[1]} /home/alice/r1")
        root("one", f"ln -s {mine} /home/alice/r-mine")
        # same uid on this host (1000), two owners
        host.succeed(f"ln -s {HOME['one']}/r-mine {auto}/m; ln -s {HOME['two']}/r0 {auto}/r0; sleep 1.1; ln -s {HOME['two']}/r1 {auto}/r1")
        sweep()
        # the damaged state above began a first day anew, on which nothing goes for its size
        assert there(f"{auto}/m", f"{auto}/r0", f"{auto}/r1") == [True, True, True], host.succeed("guest-gcroots all")
        older(2)
        sweep()
        assert there(f"{auto}/m", f"{auto}/r0", f"{auto}/r1") == [True, False, True], host.succeed("guest-gcroots all")
        # an active profile in its tree ends as well; a path itself is nobody's
        prof = build("two", "r-prof")
        root("two", f"ln -s {prof} /home/alice/q-1-link; ln -s q-1-link /home/alice/q")
        host.succeed(f"ln -s {HOME['two']}/q-1-link {auto}/q; ln -s {prof} {auto}/s")
        sweep()
        assert "registered with the daemon by nobody known" in host.succeed("guest-gcroots all")
        older(31, f"{auto}/q")
        sweep()
        assert there(f"{auto}/q", f"{auto}/m") == [False, True]
        host.succeed(f"rm -f {auto}/m {auto}/r1 {auto}/s")
        root("two", "rm /home/alice/r0 /home/alice/r1 /home/alice/q /home/alice/q-1-link")
        root("one", "rm /home/alice/r-mine")

    with subtest("sweep: what keeps a removal from happening does so for a day, or not at all"):
        mount = f"mount --bind {G}/per-container/two {G}/per-container/two"
        # the profile as the container sees it, and one with a dead lock
        gens = [build("two", f"v{i}") for i in range(4)]
        root("two", f"ln -s {gens[0]} {P}/abs-1-link; ln -s {P}/abs-1-link {P}/abs")
        host.succeed(f"mkdir -p {P}/per-user/root; for i in 1 2; do ln -s {gens[1]} {P}/per-user/root/dead-$i-link; done; "
                     f"ln -s dead-2-link {P}/per-user/root/dead; echo d > {P}/per-user/root/dead.lock; "
                     f"for i in 1 2; do ln -s {gens[2]} {P}/per-user/root/kept-$i-link; done; ln -s kept-2-link {P}/per-user/root/kept")
        host.succeed(f"systemd-run --unit=kept-lock ${pkgs.util-linux}/bin/flock -x {P}/per-user/root/kept.lock ${pkgs.coreutils}/bin/sleep 900")
        guest_abs = f"{P}/per-container/two/abs-1-link"
        dead, kept = f"{P}/per-user/root/dead-1-link", f"{P}/per-user/root/kept-1-link"
        host.succeed(f"systemctl stop container@two; {mount}")
        sweep()
        older(100, guest_abs, dead, kept)
        sweep()
        assert there(guest_abs, dead, kept) == [False, False, True], host.succeed("guest-gcroots all")
        # reported, and after a day of runs it goes
        assert "gcroots_problems 0" not in host.succeed("cat /run/gcroots-sweep/gcroots.prom")
        s = json.loads(host.succeed(f"cat {SWEEP}"))
        assert s["stuck"] == {kept: 1}, s["stuck"]
        s["stuck"][kept] = 24
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {SWEEP}")
        sweep()
        assert there(kept) == [False]
        host.succeed(f"systemctl stop kept-lock; rm -rf {P}/per-user/root/dead* {P}/per-user/root/kept*; umount {G}/per-container/two; systemctl start container@two")
        host.wait_until_succeeds("nixos-container run two -- systemctl is-active multi-user.target", timeout=120)

    with subtest("sweep: a devshell's last use is its owner's word on its own links only, and not of the future"):
        shell = build("two", "w-shell")
        root("two", f"mkdir -p /home/alice/p/.direnv; ln -s {shell} /home/alice/p/.direnv/sh; touch -d 2100-01-01 /home/alice/p/.direnv/x.rc; "
                    "ln -s /var/lib/one-home /home/alice/p/.direnv/j")
        root("one", f"ln -s {shell} /home/alice/w-one")
        d = f"{HOME['two']}/p/.direnv"
        host.succeed(f"ln -s {d}/sh {G}/auto/w1; ln -s {d}/j/w-one {G}/auto/w2")
        out = host.succeed("guest-gcroots all")
        line = [x for x in out.splitlines() if "/.direnv/j/" in x]
        assert len(line) == 1 and line[0].startswith("NOBODY"), out
        # registered 0 days ago, whatever its .rc says
        line = [x for x in out.splitlines() if "/.direnv/sh" in x]
        assert len(line) == 1 and "container two" in line[0] and "\t7 d left" in line[0], out
        host.succeed(f"rm {G}/auto/w1 {G}/auto/w2")
        # a time to come, seen before it came, never counts; a load beside it does
        root("two", "cd /home/alice/p/.direnv; rm x.rc; touch -d '-30 days' a.rc b.rc; touch -a -d '+1 hour' a.rc")
        w3 = f"ln -sfn {d}/sh {G}/auto/w3"
        host.succeed(w3)
        sweep()
        assert there(f"{G}/auto/w3") == [False]
        ahead = json.loads(host.succeed(f"cat {SWEEP}"))["ahead"]
        assert list(ahead) == ["container two"] and len(ahead["container two"]) == 1, ahead
        s = json.loads(host.succeed(f"cat {SWEEP}"))
        # as if its time had come
        root("two", "touch -a -d '-1 hour' /home/alice/p/.direnv/a.rc")
        atime = int(host.succeed(f"${pkgs.python3}/bin/python3 -c 'import os; print(os.stat(\"{d}/a.rc\").st_atime_ns)'"))
        s["ahead"] = {"container two": {k: atime for k in ahead["container two"]}}
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {SWEEP}")
        host.succeed(w3)
        sweep()
        assert there(f"{G}/auto/w3") == [False], "a time laid ahead counted"
        assert json.loads(host.succeed(f"cat {SWEEP}"))["ahead"] == s["ahead"]
        root("two", "touch -a /home/alice/p/.direnv/b.rc")
        host.succeed(w3)
        sweep()
        assert there(f"{G}/auto/w3") == [True], host.succeed("guest-gcroots all")
        host.succeed(f"rm {G}/auto/w3")
        root("two", "rm -r /home/alice/p")
        root("one", "rm /home/alice/w-one")

    with subtest("sweep: links in a removal's way, a profile that is a root itself, a devshell elsewhere"):
        pu = f"{P}/per-user/root"
        gens = [build("two", f"x{i}") for i in range(3)]
        # a lock that is no file
        host.succeed(f"mkdir -p {pu}; for i in 1 2; do ln -s {gens[0]} {pu}/odd-$i-link; done; ln -s odd-2-link {pu}/odd; ln -s nowhere {pu}/odd.lock")
        # the profile of a running container names a path itself, not its generation
        root("two", f"ln -s {gens[1]} {P}/own; ln -s {gens[2]} {P}/own-1-link")
        own = f"{P}/per-container/two/own"
        # .direnv is a link: still known as a devshell
        host.succeed(f"mkdir -p /root/p /root/cache; ln -s /root/cache /root/p/.direnv; ln -s {gens[2]} /root/cache/sh; touch /root/cache/x.rc; "
                     f"ln -s /root/p/.direnv/sh {G}/auto/x-shell")
        sweep()
        out = host.succeed("guest-gcroots all")
        assert any(f"'{own}' -> {gens[1]}" in x for x in out.splitlines()), out
        assert any("/root/p/.direnv/sh" in x and "devshell" in x for x in out.splitlines()), out
        odd = f"{pu}/odd-1-link"
        older(100, odd)
        s = json.loads(host.succeed(f"cat {SWEEP}"))
        s["stuck"][odd] = 24
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {SWEEP}")
        sweep()
        assert there(odd, own, f"{G}/auto/x-shell") == [False, True, True], host.succeed("guest-gcroots all")
        host.succeed(f"rm -rf {pu}/odd* /root/p /root/cache {G}/auto/x-shell")
        root("two", f"rm {P}/own {P}/own-1-link")

    with subtest("sweep: a profile that names another one's generation neither keeps it nor takes that one's link"):
        pu = f"{P}/per-user/root"
        gens = [build("two", f"y{i}") for i in range(4)]
        host.succeed(f"mkdir -p {pu}; ln -s {gens[0]} {P}/tool-3-link; ln -s {gens[1]} {P}/tool-5-link; ln -s tool-5-link {P}/tool; "
                     f"ln -s {gens[2]} {pu}/tool-9-link; ln -s {P}/tool-3-link {pu}/tool")
        # in a running container: old systems named by profiles of that name elsewhere
        root("two", f"mkdir -p {P}/x/sub; ln -s {gens[3]} {P}/x/system-9-link; ln -s sub/y-1-link {P}/x/system; ln -s {gens[2]} {P}/x/sub/y-1-link")
        sweep()
        old = f"{P}/per-container/two/x/sub/y-1-link"
        older(12, f"{P}/tool-3-link", old)
        sweep()
        assert there(f"{P}/tool-3-link", f"{P}/tool", f"{P}/tool-5-link", old) == [False, True, True, False], host.succeed("guest-gcroots all")
        host.succeed(f"rm -f {P}/tool {P}/tool-?-link {pu}/tool {pu}/tool-9-link")
        root("two", f"rm -r {P}/x")

    with subtest("sweep: a profile of another name beside a generation doesn't keep it"):
        gens = [build("two", f"z{i}") for i in range(3)]
        root("two", f"ln -s {gens[0]} {P}/app-1-link; ln -s {gens[1]} {P}/app-2-link; ln -s app-2-link {P}/app; "
                    f"ln -s {gens[2]} {P}/other-9-link; ln -s app-1-link {P}/other; ln -s {gens[2]} {P}/app-1-link-3-link")
        c1, c2 = (f"{P}/per-container/two/app-{i}-link" for i in (1, 2))
        sweep()
        older(12, c1, c2)
        sweep()
        assert there(c1, c2, f"{P}/per-container/two/app") == [False, True, True], host.succeed("guest-gcroots all")
        root("two", f"rm -f {P}/app* {P}/other*")

    with subtest("sweep: a link that only looks active when it is to go ends after a day of runs"):
        gens = [build("two", f"look{i}") for i in range(2)]
        root("two", f"ln -s {gens[0]} {G}/a-1-link; ln -s none/../a-1-link {G}/a; "
                    f"ln -s {gens[1]} {P}/b-1-link-2-link; ln -s {P}/b-1-link-2-link {P}/b-1-link")
        looks = [f"{G}/per-container/two/a-1-link", f"{P}/per-container/two/b-1-link-2-link"]
        sweep()
        older(100, *looks)
        sweep()
        assert there(*looks) == [True, True], host.succeed("guest-gcroots all")
        out = host.fail("guest-gcroots check 2>&1")
        assert "a-1-link" in out and "still there" in out, out
        s = json.loads(host.succeed(f"cat {SWEEP}"))
        s["stuck"] = {p: 24 for p in s["stuck"]}
        host.succeed(f"printf %s {shlex.quote(json.dumps(s))} > {SWEEP}")
        sweep()
        assert there(*looks) == [False, False], host.succeed("guest-gcroots all")
        root("two", f"rm -f {G}/a {P}/b-1-link")

    with subtest("sweep: a host user's profiles; his own stays, one in a home nobody uses ends"):
        # root's here, as the host has no other user
        gens = [build("two", f"home{i}") for i in range(2)]
        for home, p in (("/root", gens[0]), ("/root/box", gens[1])):
            d = f"{home}/.local/state/nix/profiles"
            host.succeed(f"mkdir -p {d}; ln -s {p} {d}/profile-7-link; ln -s profile-7-link {d}/profile; ln -s {d}/profile-7-link {G}/auto/{'own' if home == '/root' else 'box'}")
        own, box = f"{G}/auto/own", f"{G}/auto/box"
        sweep()
        # used today: stays however old
        older(100, own, box)
        sweep()
        assert there(own, box) == [True, True], host.succeed("guest-gcroots all")
        # nothing changed in that home for long
        sweep_with("m.lives = lambda home: False")
        older(100, own, box)
        sweep_with("m.lives = lambda home: False")
        assert there(own, box) == [True, False], host.succeed("guest-gcroots all")
        host.succeed(f"rm -rf {own} /root/box /root/.local/state/nix/profiles/profile*")

    with subtest("sweep: with too many registered links the oldest are read, the rest stays and has its turn"):
        links = [f"{G}/auto/turn{i}" for i in range(3)]
        for i, link in enumerate(links):
            p = build("two", f"turn{i}")
            root("two", f"ln -s {p} /home/alice/turn{i}-1-link; ln -s turn{i}-1-link /home/alice/turn{i}")
            host.succeed(f"ln -s {HOME['two']}/turn{i}-1-link {link}; sleep 1.1")
        # up to the first of the three
        limit = f"m.MAX_AUTO = {int(host.succeed(f'find {G}/auto -type l | wc -l')) - 2}"
        sweep_with(limit)
        assert "gcroots_problems 0" not in host.succeed("cat /run/gcroots-sweep/gcroots.prom")
        # what a run doesn't reach keeps its days
        sweep()
        older(20, links[2])
        older(31, links[0])
        sweep_with(limit)
        assert there(*links) == [False, True, True], host.succeed("guest-gcroots all")
        assert json.loads(host.succeed(f"cat {SWEEP}"))["ages"][links[2]]["age"] > 19 * 86400
        sweep_with(limit)
        older(31, links[1])
        sweep_with(limit)
        assert there(*links) == [False, False, True], host.succeed("guest-gcroots all")
        host.succeed(f"rm {links[2]}")
        root("two", "rm /home/alice/turn*")

    with subtest("sweep: registered links that never end by themselves don't hide those after them, nor cost the owner his"):
        p, small = build("two", "behind"), build("two", "front")
        home, d = HOME["two"], f"{HOME['two']}/front/.direnv"
        # a loaded devshell whose .direnv is a link: by its owner's name, by its real one and by names through
        # /proc; links to nothing in the store; all older than the profile behind
        root("two", f"mkdir -p /home/alice/front /home/alice/data; ln -sr /home/alice/data /home/alice/front/.direnv; ln -s {small} /home/alice/data/sh; touch /home/alice/data/x.rc; "
                    f"ln -s /etc/passwd /home/alice/no-1-link; ln -s no-1-link /home/alice/no; "
                    f"ln -s {p} /home/alice/behind-1-link; ln -s behind-1-link /home/alice/behind")
        host.succeed(f"ln -s {home}/data/sh {G}/auto/front-real")
        for i in range(1, 5):
            host.succeed(f"ln -s {'/proc/self/root' * i}{d}/sh {G}/auto/front{i}; ln -s {'/proc/self/root' * i}{home}/no-1-link {G}/auto/no{i}")
        host.succeed(f"ln -s {d}/sh {G}/auto/front-own; sleep 1.1; ln -s {home}/behind-1-link {G}/auto/behind")
        fronts = [f"{G}/auto/front{x}" for x in ("-own", "-real", 1, 2, 3, 4)]
        n = int(host.succeed(f"find {G}/auto -type l | wc -l"))
        clock = lambda days: [
            "import os, time", "real = time.time",
            f"class Clock: monotonic = staticmethod(time.monotonic); time = staticmethod(lambda: real() + {days} * 86400)",
            "m.time = Clock", f"os.utime('{home}/data/x.rc', (Clock.time() - 60, real()))",
        ]
        sweep()
        # not too many: every name of the loaded shell stays, those of nothing go
        sweep_with(*clock(8))
        assert there(*fronts) == [True] * 6, host.succeed(f"ls -l {G}/auto")
        assert there(*[f"{G}/auto/no{i}" for i in range(1, 5)]) == [False] * 4, host.succeed(f"ls -l {G}/auto")
        # too many: the owner's own name is the one that stays, beside the active profile
        few = ["m.MAX_AUTO = 1000", "m.MAX_OWNED = 2", "auto = m.Machine.auto", "def cut(self): auto(self); self.partly = True; self.crowd()", "m.Machine.auto = cut"]
        sweep_with(*clock(5), *few)
        assert there(*fronts) == [True] + [False] * 5, host.succeed(f"ls -l {G}/auto")
        assert there(f"{G}/auto/behind") == [True]
        host.succeed(f"rm -f {G}/auto/front* {G}/auto/behind {SWEEP}")
        root("two", "rm -r /home/alice/front /home/alice/data /home/alice/no /home/alice/no-1-link /home/alice/behind*")

    with subtest("sweep: roots below a linked .direnv live as long as its shell; a name of a plain file ends"):
        p, i = build("two", "shell"), build("two", "input")
        home = HOME["two"]
        root("two", f"mkdir -p /home/alice/in /home/alice/indata/flake-inputs; ln -sr /home/alice/indata /home/alice/in/.direnv; touch /home/alice/indata/x.rc; "
                    f"ln -s {p} /home/alice/indata/sh; ln -s {i} /home/alice/indata/flake-inputs/i; "
                    "touch /home/alice/plain-1-link; ln -s plain-1-link /home/alice/plain")
        host.succeed(f"ln -s {home}/in/.direnv/sh {G}/auto/in-sh; ln -s {home}/in/.direnv/flake-inputs/i {G}/auto/in-i; ln -s {home}/plain-1-link {G}/auto/plain")
        for day in (0, 6, 12, 18):
            sweep_with(
                "import os, time", "real = time.time",
                f"class Clock: monotonic = staticmethod(time.monotonic); time = staticmethod(lambda: real() + {day} * 86400)",
                "m.time = Clock", f"os.utime('{home}/indata/x.rc', (Clock.time() - 60, real()))",
            )
        older(7, f"{G}/auto/plain")
        sweep()
        assert there(f"{G}/auto/in-sh", f"{G}/auto/in-i", f"{G}/auto/plain") == [True, True, False], host.succeed("guest-gcroots all")
        host.succeed(f"rm {G}/auto/in-* {SWEEP}")
        root("two", "rm -r /home/alice/in /home/alice/indata /home/alice/plain*")

    with subtest("sweep: young entries and those that processes use can't crowd out the limits either"):
        paths = [build("two", f"crowd{i}") for i in range(6)]
        root("two", "mkdir -p /home/alice/crowd")
        for i, p in enumerate(paths):
            root("two", f"ln -s {p} /home/alice/crowd/c{i}; sleep 0.1")
            host.succeed(f"ln -s {HOME['two']}/crowd/c{i} {G}/auto/crowd{i}")
        cut = ["auto = m.Machine.auto", "def cut(self): auto(self); self.partly = True; self.crowd()", "m.Machine.auto = cut", "m.MAX_OWNED = 2"]
        used = ["names = m.Processes.names", f"m.Processes.names = lambda self, store, who: store in {paths[:4]!r} or names(self, store, who)"]
        sweep()
        older(2)
        entries = [f"{G}/auto/crowd{i}" for i in range(6)]
        sweep_with(*cut, *used)
        # the two made last, and two more that are in use
        left = there(*entries)
        assert left[4:] == [True, True] and left[:4].count(True) == 2, host.succeed(f"ls -l {G}/auto")
        sweep_with(*cut)
        assert there(*entries) == [False] * 4 + [True] * 2, host.succeed(f"ls -l {G}/auto")
        host.succeed(f"rm -f {G}/auto/crowd* {SWEEP}")
        root("two", "rm -r /home/alice/crowd")

    with subtest("sweep: others' names for a loaded shell, through gcroots too, never cost the owner his; what can't be opened ends"):
        p, home = build("two", "victim"), HOME["two"]
        root("two", f"mkdir -p /home/alice/v/.direnv; ln -s {p} /home/alice/v/.direnv/sh; touch /home/alice/v/.direnv/x.rc /home/alice/file; ln -s loop /home/alice/loop")
        host.succeed(f"ln -s {home}/file/x {G}/auto/bad1; ln -s {home}/loop/x {G}/auto/bad2; ln -s {home}/{'n' * 300}/x {G}/auto/bad3")
        sweep()
        older(2)
        for seconds in (10, -1):
            host.succeed(f"rm -f {G}/auto/v-own; ln -sfn {home}/v {G}/auto/way")
            for i in range(4):
                host.succeed(f"ln -sfn {'/proc/self/root' * i}{G}/auto/way/.direnv/sh {G}/auto/v{i}")
            host.succeed(f"sleep 1.1; ln -s {home}/v/.direnv/sh {G}/auto/v-own")
            sweep_with(
                "import os, time", "real = time.time",
                "class Clock: monotonic = staticmethod(time.monotonic); time = staticmethod(lambda: real() + 2 * 86400)",
                "m.time = Clock", f"os.utime('{home}/v/.direnv/x.rc', (Clock.time() - 60, real()))",
                "auto = m.Machine.auto", "def cut(self): auto(self); self.partly = True; self.crowd()", "m.Machine.auto = cut",
                "m.MAX_OWNED = 1", f"m.FOREIGN_SECONDS = {seconds}",
            )
            assert there(f"{G}/auto/v-own") == [True], host.succeed(f"ls -l {G}/auto")
            assert there(*[f"{G}/auto/bad{i}" for i in (1, 2, 3)]) == [False] * 3, host.succeed(f"ls -l {G}/auto")
        host.succeed(f"rm -f {G}/auto/v[0-9]* {G}/auto/v-own {G}/auto/way {SWEEP}")
        root("two", "rm -r /home/alice/v /home/alice/file /home/alice/loop")

    with subtest("sweep: a profile behind a link in a sticky directory is seen, as the GC sees it"):
        p, home = build("two", "sticky"), HOME["two"]
        root("two", f"mkdir -p /home/alice/st /home/alice/stdata; ln -s {p} /home/alice/stdata/q-1-link; ln -s q-1-link /home/alice/stdata/q; "
                    "ln -sr /home/alice/stdata /home/alice/st/l; chown -h alice /home/alice/st/l; chown root /home/alice/st; chmod 1777 /home/alice/st")
        # the kernel refuses it as the last part, to root too
        host.fail(f"ls {home}/st/l/")
        host.succeed(f"readlink {home}/st/l/q-1-link; ln -s {home}/st/l/q-1-link {G}/auto/sticky")
        line = [x for x in host.succeed("guest-gcroots all").splitlines() if "/st/l/q-1-link" in x]
        assert len(line) == 1 and "container two" in line[0], line
        sweep()
        older(31, f"{G}/auto/sticky")
        sweep()
        assert there(f"{G}/auto/sticky") == [False], host.succeed("guest-gcroots all")

        # a name through such a link is still its owner's own, whatever older names others made
        root("two", f"mkdir -p /home/alice/stdata/.direnv; ln -s {p} /home/alice/stdata/.direnv/sh; touch /home/alice/stdata/.direnv/x.rc; "
                    "chown -h alice /home/alice/stdata/.direnv/sh")
        host.succeed(f"ln -s /proc/self/root{home}/stdata/.direnv/sh {G}/auto/st-other; sleep 1.1; ln -s {home}/st/l/.direnv/sh {G}/auto/st-own")
        sweep_with("auto = m.Machine.auto", "def cut(self): auto(self); self.partly = True; self.crowd()", "m.Machine.auto = cut", "m.MAX_OWNED = 1")
        assert there(f"{G}/auto/st-own", f"{G}/auto/st-other") == [True, False], host.succeed(f"ls -l {G}/auto")
        host.succeed(f"rm {G}/auto/st-own")
        root("two", "rm -r /home/alice/st /home/alice/stdata")

    with subtest("the GC goes by the copies of the containers' own gcroots, within the limits"):
        paths = [build("two", f"own{i}", mib=14) for i in range(4)]
        for i, p in enumerate(paths):
            root("two", f"ln -s {p} {G}/own{i}; sleep 1.1")
        lone = build("two", "own-gone")
        host.succeed(f"mkdir -p {G}/per-container/gone; ln -s {lone} {G}/per-container/gone/x")
        gc()
        # 30 MiB for pins; the links themselves are all still there
        assert there(*[f"{c}/own{i}" for i in range(4)]) == [True] * 4
        assert [valid(p) for p in paths][:2] == [False, False] and valid(paths[3]), host.succeed("guest-gcroots list")
        # not configured, and yet not gone at once
        assert valid(lone)
        # made anew right before a GC, which waits for the count
        again = [build("two", f"anew{i}", mib=14) for i in range(4)]
        for i, p in enumerate(again):
            root("two", f"ln -sfn {p} {G}/own{i}; sleep 1.1")
        host.succeed("systemctl start fast-nix-gc.service")
        assert [valid(p) for p in again][:2] == [False, False] and valid(again[3]), host.succeed("guest-gcroots list")
        paths = again
        # made while a GC waits for the count: read once more after it
        late = build("two", "own-late")
        slow("closure")
        host.succeed("systemctl start --no-block fast-nix-gc.service")
        # the GC's own start of it, so after its first reading
        host.wait_until_succeeds("pgrep -f '[s]ystemctl start guest-gcroots-account.service'", timeout=60)
        root("two", f"ln -s {late} {G}/own9")
        host.wait_until_succeeds("systemctl show -p ActiveState --value fast-nix-gc.service | grep -qx inactive", timeout=200)
        assert valid(late), host.succeed("guest-gcroots list")
        slow("closure", False)
        sync()
        host.succeed(f"rm -r {G}/per-container/gone")
        root("two", f"rm {G}/own?")
        gc()
        assert not valid(lone) and not valid(paths[3])

    with subtest("sweep: a container's profiles: no way round by a directory's name; its system profile stays"):
        p, d = build("two", "round"), f"{P}/per-container/two"
        root("two", f"ln -s {p} /home/alice/round; mkdir -p {P}/gcroots/per-container; "
                    f"ln -s {HOME['two']}/round {P}/gcroots/per-container/x; ln -s {p} {P}/spell-1-link; "
                    f"s=spell-1-link; ln -s ./$s {P}/spell; ln -s {d}/spell-1-link {P}/spell2; "
                    f"test ! -e {P}/system; ln -s /home/alice/round {P}/system")
        sweep()
        assert there(f"{d}/gcroots/per-container/x", f"{d}/spell", f"{d}/spell2", f"{d}/system") == [False, True, True, True]
        assert "system profile that leads out" in host.fail("guest-gcroots check 2>&1")
        # its days don't run while its container does
        older(100, f"{d}/system")
        sweep()
        s = json.loads(host.succeed(f"cat {SWEEP}"))["ages"]
        assert there(f"{d}/system") == [True] and s[f"{d}/system"]["age"] < 86400, s.get(f"{d}/system")
        # it ends once its container is gone
        gone = f"{P}/per-container/gone"
        host.succeed(f"mkdir {gone}; ln -s {HOME['two']}/round {gone}/system")
        sweep()
        assert there(f"{gone}/system") == [True]
        older(31, f"{gone}/system")
        sweep()
        assert there(f"{gone}/system") == [False], host.succeed("guest-gcroots all")
        host.succeed(f"rm -r {gone}")
        root("two", f"rm -r {P}/gcroots {P}/spell* {P}/system /home/alice/round")

    with subtest("sweep: a name that is another one in each process ends at once, and the GC takes its path"):
        p, plain = build("two", "perproc"), build("two", "perproc-auto")
        tree = "/var/lib/nixos-containers/two/home/alice"
        root("two", f"ln -s {p} /home/alice/pp; ln -s {plain} /home/alice/pa; ln -s {tree} {G}/way; "
                    f"for n in $(seq 3 30); do ln -s /proc/self/fd/$n/way/pp {G}/pp$n; done")
        host.succeed(f"for n in $(seq 3 30); do ln -s /proc/self/fd/$n/per-container/two/way/pa {G}/auto/pa$n; done")
        sweep()
        assert host.succeed(f"find {G}/auto -name 'pa[0-9]*'").strip() == ""
        # those in its own gcroots are still there and hold nothing
        gc()
        assert not valid(p) and not valid(plain)
        root("two", f"rm {G}/way {G}/pp* /home/alice/pp /home/alice/pa")

    with subtest("sweep: a directory made by hand in gcroots/auto is reported and ends; a link hidden from sweeps ends"):
        p = build("two", "hidden")
        host.succeed(f"mkdir {G}/auto/byhand; ln -s {p} {G}/auto/byhand/x; ln -s {HOME['two']}/not-there {G}/auto/hidden")
        sweep()
        assert any(x.startswith("NOBODY") and "byhand" in x for x in host.succeed("guest-gcroots all").splitlines())
        older(31, f"{G}/auto/byhand/x", f"{G}/auto/hidden")
        sweep()
        assert there(f"{G}/auto/byhand/x", f"{G}/auto/hidden") == [False, False]
        host.succeed(f"rmdir {G}/auto/byhand; rm {SWEEP}")

    with subtest("sweep: an entry that can't be read stays for a bad run, and ends when that lasts"):
        p, entry = build("two", "blocked"), f"{G}/auto/blocked"
        root("two", f"ln -s {p} /home/alice/bl-1-link; ln -s bl-1-link /home/alice/bl")
        host.succeed(f"ln -s {HOME['two']}/bl-1-link {entry}")
        for code in ("EACCES", "EIO", "ENOTDIR"):
            bad = [
                "import errno", "resolve = m.Machine.resolve",
                "def fail(self, t):",
                f"    if t.endswith('/bl-1-link'): raise OSError(errno.{code}, 'put in')",
                "    return resolve(self, t)",
                "m.Machine.resolve = fail",
            ]
            sweep()
            older(20)
            sweep_with(*bad)
            assert there(entry) == [True], code
            # readable again: it starts anew
            sweep()
            assert entry not in json.loads(host.succeed(f"cat {SWEEP}"))["blocked"]
            sweep_with(*bad)
            older(8, entry)
            sweep_with(*bad)
            assert there(entry) == [False], code
            host.succeed(f"ln -s {HOME['two']}/bl-1-link {entry}")
        host.succeed(f"rm {entry} {SWEEP}")
        root("two", "rm /home/alice/bl /home/alice/bl-1-link")

    with subtest("sweep: with no time to read all devshells, one that nobody loads ends all the same"):
        for name in ("daily", "never"):
            p = build("two", name)
            root("two", f"mkdir -p /home/alice/{name}/.direnv; ln -s {p} /home/alice/{name}/.direnv/sh; touch /home/alice/{name}/.direnv/x.rc")
            host.succeed(f"ln -s {HOME['two']}/{name}/.direnv/sh {G}/auto/{name}")
        for day in range(0, 33, 4):
            sweep_with(
                "import os, time", "real = time.time",
                f"class Clock: monotonic = staticmethod(time.monotonic); time = staticmethod(lambda: real() + {day} * 86400)",
                "m.time = Clock", "m.DIRENV_SECONDS = -1",
                f"os.utime('{HOME['two']}/daily/.direnv/x.rc', (Clock.time() - 60, real()))",
            )
        assert there(f"{G}/auto/daily", f"{G}/auto/never") == [True, False], host.succeed("guest-gcroots all")
        host.succeed(f"rm {G}/auto/daily {SWEEP}")
        root("two", "rm -r /home/alice/daily /home/alice/never")

    with subtest("sweep: any number of names for someone's links take nothing from him"):
        p, big = build("one", "named"), build("one", "named-big", mib=15)
        root("one", f"ln -s {p} /home/alice/n0; ln -s {big} /home/alice/n1")
        host.succeed(f"ln -s {HOME['one']}/n1 {G}/auto/n1; sleep 1.1; for i in $(seq 300); do ln -s /proc/self/root{HOME['one']}/n0 {G}/auto/name$i; done")
        # links inside a store path aren't root's
        host.succeed(f"ln -s /run/current-system/sw/bin/bash {G}/auto/in-store")
        sweep()
        sweep()
        assert there(f"{G}/auto/n1") == [True], host.succeed("guest-gcroots all")
        line = [x for x in host.succeed("guest-gcroots all").splitlines() if "/sw/bin/bash" in x]
        assert line and all(x.startswith("NOBODY") for x in line), line
        host.succeed(f"rm -f {G}/auto/name* {G}/auto/n1 {G}/auto/in-store")
        root("one", "rm /home/alice/n0 /home/alice/n1")

    with subtest("sweep: a loaded devshell stays, also when there is no time to read them all"):
        p = build("two", "unread")
        root("two", f"mkdir -p /home/alice/u/.direnv; ln -s {p} /home/alice/u/.direnv/sh; touch /home/alice/u/.direnv/x.rc")
        shell = f"{G}/auto/unread"
        host.succeed(f"ln -s {HOME['two']}/u/.direnv/sh {shell}")
        # 20 days on, loaded a minute before, and tried for a day
        clock = [
            "import os, time",
            "real = time.time",
            "class Clock: monotonic = staticmethod(time.monotonic); time = staticmethod(lambda: real() + 20 * 86400)",
            "m.time = Clock",
        ]
        sweep()
        sweep_with(
            *clock,
            "m.DIRENV_SECONDS = -1",
            f"os.utime('{HOME['two']}/u/.direnv/x.rc', (Clock.time() - 60, real()))",
            "load = m.Machine.load",
            f"def tried(self): load(self); self.stuck = {{'{shell}': 24}}",
            "m.Machine.load = tried",
        )
        assert there(shell) == [True], host.succeed("guest-gcroots all")
        # it was up for removal, and seen to be loaded
        assert shell in json.loads(host.succeed(f"cat {SWEEP}"))["stuck"]
        host.succeed(f"rm {SWEEP}")
        host.succeed(f"rm {shell}")
        root("two", "rm -r /home/alice/u")

    with subtest("sweep: a container that starts during the run keeps its profiles"):
        p = build("two", "started")
        d = f"{P}/per-container/slot"
        host.succeed(f"mkdir -p {d} /etc/nixos-containers; touch /etc/nixos-containers/slot.conf; ln -s {p} {d}/tool-1-link; ln -s tool-1-link {d}/tool")
        sweep()
        older(100, f"{d}/tool-1-link")
        sweep_with(
            "old = m.Machine.sweep",
            "def started(self):",
            "    open('/run/systemd/machines/slot', 'w').close()",
            "    old(self)",
            "m.Machine.sweep = started",
        )
        assert there(f"{d}/tool", f"{d}/tool-1-link") == [True, True]
        host.succeed("rm /run/systemd/machines/slot")
        sweep()
        older(100, f"{d}/tool-1-link")
        sweep()
        assert there(f"{d}/tool", f"{d}/tool-1-link") == [False, False], host.succeed("guest-gcroots all")
        host.succeed(f"rm -r {d} /etc/nixos-containers/slot.conf")

    with subtest("sweep: a running container's system stays, also as a path itself"):
        system = host.succeed("readlink -f /run/current-system").strip()
        root("two", f"ln -s {system} {P}/system")
        bare = f"{P}/per-container/two/system"
        sweep()
        older(400, bare)
        sweep()
        assert there(bare) == [True], host.succeed("guest-gcroots all")
        root("two", f"rm {P}/system")

    with subtest("sweep: processes that take too long to read spare their owner's roots for a day of runs, nobody else's"):
        slow, fast = build("two", "slow-two"), build("one", "slow-one")
        root("two", f"ln -s {slow} {G}/slow")
        root("one", f"ln -s {fast} {G}/fast")
        a, b = f"{G}/per-container/two/slow", f"{G}/per-container/one/fast"
        sweep()
        older(31, a, b)
        # no time for container two
        sweep_with(
            "class P(m.Processes):",
            "    def read_paths(self, d, who, *rest):",
            "        super().read_paths(d, who, *rest)",
            "        if who == 'container two': self.seconds[who] = 99",
            "m.Processes = P",
        )
        assert there(a, b) == [True, False]
        assert json.loads(host.succeed(f"cat {SWEEP}"))["slow"] == {"container two": 1}
        # read again: nothing stands in the way
        sweep()
        assert there(a) == [False], host.succeed("guest-gcroots all")

    with subtest("sweep: a stopped container's system has its days from when it stopped"):
        # as a slot has it: its own system in its profile
        system = host.succeed("readlink -f /run/current-system").strip()
        host.succeed(f"mkdir -p {P}/per-container/slot; ln -s {system} {P}/per-container/slot/system-1-link; ln -s system-1-link {P}/per-container/slot/system")
        host.succeed(f"rm {SWEEP}; mkdir -p /etc/nixos-containers; touch /etc/nixos-containers/slot.conf")
        s = f"{P}/per-container/slot/system-1-link"
        sweep()
        older(80, s)
        sweep()
        assert there(s) == [True], host.succeed("guest-gcroots all")
        older(11, s)
        sweep()
        assert there(s) == [False]
        host.succeed(f"rm /etc/nixos-containers/slot.conf; rm -r {P}/per-container/slot")

    with subtest("sweep: a generation's days start when it is replaced; an odd profile keeps all"):
        def link(p):
            return f"{P}/system-{p}-link"
        gens = [build("two", f"q-sys{i}") for i in range(4)]
        host.succeed(f"cp -P {P}/system /tmp/system.link 2>/dev/null || true")
        host.succeed(f"ln -s {gens[0]} {link(200)}; ln -sfn system-200-link {P}/system")
        sweep()
        older(60, link(200))
        # two deploys between two sweeps
        host.succeed(f"ln -s {gens[1]} {link(201)}; ln -s {gens[2]} {link(202)}; ln -sfn system-202-link {P}/system")
        sweep()
        assert there(link(200), link(201), link(202)) == [True] * 3
        older(9, link(200), link(201), link(202))
        sweep()
        # 200 was the active one before
        assert there(link(200), link(201), link(202)) == [True, False, True]
        # for the daily GC, too
        host.succeed(f"touch -h -d '-30 days' {link(200)}")
        gc()
        assert there(link(200), link(202)) == [True, True]
        host.succeed(f"ln -s {gens[3]} {link(203)}; ln -sfn system-999-link {P}/system")
        sweep()
        older(100, link(200), link(202), link(203))
        sweep()
        assert there(link(200), link(202), link(203)) == [True] * 3
        host.fail("guest-gcroots check")
        host.succeed(f"rm {P}/system-20?-link {P}/system; [ ! -L /tmp/system.link ] || cp -P /tmp/system.link {P}/system")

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
