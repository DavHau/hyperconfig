# Directory scratch age-out (./scratch-dirs-age-out.sh, scratchDirs) on a
# plain filesystem, no ZFS: an entry idle for 20 days goes (as the dir's
# owner), one written or only read recently stays, so do one a process
# has as its cwd or keeps open (bob's other entries are idle and go),
# a symlink entry and its target, and
# entries of a scratch dir that is itself a symlink. Globs expand; nothing
# is deleted in the first hour after boot. Files of root's inside don't keep
# an entry; a dir outside the list is never touched; an idle Hugging Face
# model goes with its files in the shared store, one read through its links
# stays; engine stores go only without a container or volume; the list of
# what went; caches while the disk is tight; read-quietly.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "scratch-dirs-age-out";
  nodes.machine = {
    imports = [ ./default.nix ];
    users.users.alice.isNormalUser = true;
    users.users.bob.isNormalUser = true;
    users.users.carol.isNormalUser = true;
    hyper.entityStorage = {
      scratchDirs = [
        "/home/*/jobs"
        "/srv/linked"
        "/home/*/up/x/jobs"
        "/home/alice/rootjobs"
        "/home/alice/tree"
        "/home/alice/tree/tmp"
        "/var/lib/work"
      ];
      caches = [
        "/home/*/.cache"
        "/home/*/.cache/huggingface/hub"
        {
          path = "/home/bob/slow";
          maxAgeDays = 40;
        }
      ];
      engineStores = [
        "/home/*/.local/share/docker"
        "/home/*/.local/share/containers"
      ];
      # More than the disk has: --pressure always finds it tight.
      pressure.freeBelow = 1000 * 1000 * 1000 * 1000 * 1000;
    };
    systemd.timers.scratch-dirs-pressure.enable = false;
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed("systemctl stop scratch-dirs-age-out.timer")
    for u in ["alice", "bob"]:
        machine.succeed(f"su - {u} -c 'mkdir -p ~/jobs/old/sub ~/jobs/read ~/jobs/live ~/jobs/cwd ~/jobs/open"
                        f" && echo x > ~/jobs/old/sub/f && echo x > ~/jobs/read/f && echo x > ~/jobs/live/f"
                        f" && echo x > ~/jobs/cwd/f && echo x > ~/jobs/open/f && chmod a-w ~/jobs/old/sub'")
    machine.succeed(
        "mkdir -p /srv/outside /srv/real && echo keep > /srv/outside/f && ln -s /srv/real /srv/linked",
        "mkdir /srv/real/old && echo x > /srv/real/old/f",
        "su alice -c 'ln -s /srv/outside /home/alice/jobs/link'",
    )
    # Patterns reaching outside a home through a user's symlink, or onto a
    # dir in a home its user does not own: left alone.
    machine.succeed(
        "mkdir -p /srv/x/jobs/old && echo x > /srv/x/jobs/old/f",
        "su alice -c 'ln -s /srv /home/alice/up'",
        "mkdir -p /home/alice/rootjobs/old && echo x > /home/alice/rootjobs/old/f",
    )
    # Root's files inside a user's entry, with a link out of the tree; a dir
    # nobody listed; a listed dir inside a listed tree; root's work dir.
    machine.succeed(
        "su alice -c 'mkdir -p /home/alice/jobs/mixed/pyc /home/alice/unlisted/old /home/alice/tree/a /home/alice/tree/tmp/x'",
        "su alice -c 'echo x | tee /home/alice/jobs/mixed/f /home/alice/unlisted/old/f /home/alice/tree/a/f /home/alice/tree/tmp/x/f'",
        "chown root /home/alice/jobs/mixed/pyc && echo r > /home/alice/jobs/mixed/pyc/f && ln -s /srv/outside /home/alice/jobs/mixed/pyc/out",
        "mkdir -p /var/lib/work/venv && echo x > /var/lib/work/venv/f",
    )
    # Hugging Face: two models, their files in the shared store, laid out as
    # huggingface_hub does (utils/_shared_blobs.py).
    hub = "/home/alice/.cache/huggingface/hub"
    up = "/".join([".."] * 2)
    stored = {"idle": "blobs/1d/" + "1d" * 32, "used": "blobs/2e/" + "2e" * 32, "oldfile": "blobs/3f/" + "3f" * 32}
    for m, b in stored.items():
        d = f"{hub}/models--org--{m}"
        machine.succeed(
            f"su alice -c 'mkdir -p $(dirname {hub}/{b}) {d}/blobs {d}/snapshots/rev-{m}'",
            f"su alice -c 'head -c 1M /dev/zero > {hub}/{b} && ln -s {up}/{b} {d}/blobs/data'",
            f"su alice -c 'ln -s {up}/blobs/data {d}/snapshots/rev-{m}/model.bin'",
            f"su alice -c 'echo models--org--{m}/blobs/data > {hub}/{b}.refs; touch {hub}/{b}.lock; echo 1 > {hub}/blobs/.huggingface-shared-blobs'",
        )
    machine.succeed(
        "su alice -c 'echo t > /home/alice/.cache/huggingface/token; mkdir /home/alice/.cache/pip; echo x > /home/alice/.cache/pip/f'",
        "su bob -c 'mkdir -p /home/bob/slow/m && echo x > /home/bob/slow/m/f'",
    )
    # Engines: alice's store has images only (and a container uid's file),
    # bob's a volume, carol's a container.
    for u, d in [("alice", "containerd/images"), ("bob", "volumes/data"), ("carol", "containers/abc")]:
        s = f"/home/{u}/.local/share/docker"
        machine.succeed(f"su {u} -c 'mkdir -p {s}/{d} {s}/volumes && echo x > {s}/{d}/f && echo x > {s}/volumes/metadata.db'")
    s = "/home/alice/.local/share/docker/sub"
    machine.succeed(f"mkdir -m 700 {s} && echo x > {s}/f && chown -R 231072 {s}")

    # Podman: the same below storage/.
    for u, d in [("alice", "overlay-images"), ("bob", "overlay-containers/abc")]:
        s = f"/home/{u}/.local/share/containers/storage"
        machine.succeed(f"su {u} -c 'mkdir -p {s}/{d} && echo x > {s}/{d}/f'")
    # Used by a process that has none of its files open; mounted into later.
    machine.succeed("su alice -c 'mkdir -p ~alice/jobs/argv ~alice/jobs/venv ~alice/late/a/m && touch ~alice/jobs/argv/f ~alice/jobs/venv/f ~alice/late/a/f'")

    # A model kept for a fresh note of its own, its stored file old; and stored
    # files without a link: one just noted by a download, one it has locked.
    machine.succeed(f"su alice -c 'mkdir {hub}/models--org--oldfile/refs; echo rev > {hub}/models--org--oldfile/refs/main'")
    noted, locked = [f"{hub}/blobs/{x}/" + x * 32 for x in ("4a", "5b")]
    for p in (noted, locked):
        machine.succeed(f"su alice -c 'mkdir -p $(dirname {p}); echo x > {p}; echo old > {p}.refs'")

    machine.succeed("date -s \"$(date -d '+20 days')\"")
    # Their process numbers sort after those of the short-lived ones below: a
    # scan that stops at a process that has ended never gets to them.
    machine.succeed("echo 990000 > /proc/sys/kernel/ns_last_pid")
    machine.succeed("systemd-run --uid=alice --unit=argv ${pkgs.bash}/bin/bash -c 'while :; do sleep 100; done' /home/alice/jobs/argv/bin/tool")
    machine.succeed("systemd-run --uid=alice --unit=venv -E VIRTUAL_ENV=/home/alice/jobs/venv sleep 100000")
    machine.succeed("echo 10000 > /proc/sys/kernel/ns_last_pid")
    for unit in ["argv", "venv"]:
        machine.succeed(f"systemctl show -P MainPID {unit} | grep -q ^99")
    machine.succeed(f"cat {hub}/models--org--used/snapshots/rev-used/model.bin >/dev/null")
    machine.succeed(f"su alice -c 'echo new >> {noted}.refs; echo rev > {hub}/models--org--oldfile/refs/main'")
    machine.succeed(f"cat {hub}/models--org--used/snapshots/rev-used/model.bin >/dev/null")
    machine.succeed(f"systemd-run --uid=alice --unit=download ${pkgs.util-linux}/bin/flock {locked}.lock ${pkgs.coreutils}/bin/sleep 100000")
    machine.wait_until_succeeds(f"! flock -n {locked}.lock true", timeout=10)
    machine.succeed("echo y >> /home/alice/jobs/live/f")
    machine.succeed("cat /home/alice/jobs/read/f >/dev/null")
    machine.succeed("systemd-run --uid=alice -p WorkingDirectory=/home/alice/jobs/cwd --unit=parked sleep 100000")
    machine.succeed("systemd-run --uid=bob --unit=holder ${pkgs.bash}/bin/bash -c 'exec 3</home/bob/jobs/open/f; exec ${pkgs.coreutils}/bin/sleep 100000'")
    machine.wait_until_succeeds("ls -l /proc/$(systemctl show -P MainPID holder.service)/fd | grep -q /home/bob/jobs/open/f", timeout=10)

    with subtest("housekeeping's reads don't count"):
        atime = "stat -c %X /home/alice/jobs/old/sub/f"
        before = machine.succeed(atime)
        machine.succeed("read-quietly grep -r x /home/alice/jobs/old")
        assert machine.succeed(atime) == before
        machine.fail("findmnt -no OPTIONS / | grep noatime")

    out = machine.succeed("scratch-dirs-age-out --dry-run 2>&1")
    print(out)
    assert "unlisted" not in out and "WOULD DELETE /home/bob/slow" not in out, out
    assert "WOULD DELETE /home/alice/jobs/old " in out, out
    assert "WOULD DELETE /home/bob/jobs/old " in out, out
    assert "/home/alice/jobs/read" not in out and "/home/alice/jobs/live" not in out, out
    assert "KEPT (a process uses it): /home/alice/jobs/cwd" in out, out
    assert "KEPT (a process uses it): /home/bob/jobs/open" in out, out
    assert "SKIPPED /srv/linked: a symlink on the path" in out, out
    assert "SKIPPED /home/alice/up/x/jobs: a symlink on the path" in out, out
    assert "SKIPPED /home/alice/rootjobs: owned by root, not alice" in out, out
    machine.succeed("test -e /home/alice/jobs/old/sub/f")

    # The boot grace: the VM is up for minutes, but its clock jumped 20
    # days; uptime counts, so the real run still refuses.
    machine.succeed("systemctl start scratch-dirs-age-out.service")
    machine.wait_until_succeeds("journalctl -o cat -t scratch-dirs-age-out | grep -q 'after boot'", timeout=30)
    machine.succeed("test -e /home/alice/jobs/old/sub/f")

    # Past the grace.
    machine.succeed("systemctl set-environment SCRATCH_BOOT_GRACE_SEC=0")
    machine.succeed("systemctl start scratch-dirs-age-out.service")
    jlog = machine.wait_until_succeeds(
        "journalctl -o cat -t scratch-dirs-age-out | grep -q '^/home/bob/jobs: deleted 4 ' && journalctl -o cat -t scratch-dirs-age-out", timeout=30)
    print(jlog)
    machine.fail("test -e /home/alice/jobs/old")
    machine.fail("test -e /home/bob/jobs/old")
    machine.succeed("test -e /home/alice/jobs/read/f && test -e /home/alice/jobs/live/f && test -e /home/alice/jobs/cwd/f && test -e /home/bob/jobs/open/f")
    machine.succeed("test -e /srv/x/jobs/old/f && test -e /home/alice/rootjobs/old/f")
    machine.succeed("test -L /home/alice/jobs/link && test \"$(cat /srv/outside/f)\" = keep && test -e /srv/real/old/f")

    with subtest("root's files don't keep an entry, a listed dir stays, others are not touched"):
        for gone in ["/home/alice/jobs/mixed", "/home/alice/tree/a", "/home/alice/tree/tmp/x", "/var/lib/work/venv"]:
            machine.fail(f"test -e {gone}")
        machine.succeed("test -d /home/alice/tree/tmp && test -e /home/alice/unlisted/old/f && test -e /home/bob/slow/m/f")

    with subtest("used without an open file, while processes come and go"):
        for i in range(4):
            machine.succeed(f"systemd-run --unit=churn{i} ${pkgs.bash}/bin/bash -c 'while :; do ${pkgs.coreutils}/bin/true; done'")
        for _ in range(15):
            out = machine.succeed("scratch-dirs-age-out --dry-run /home/alice/jobs 2>&1")
            assert out.count("KEPT (a process uses it)") == 3, out
        machine.succeed("systemctl stop churn0 churn1 churn2 churn3")

    with subtest("many small files take one scan, not one each"):
        machine.succeed("su alice -c 'mkdir ~alice/many && cd ~alice/many && touch $(seq 300) && mkdir a b'")
        machine.succeed("date -s \"$(date -d '+20 days')\"")
        machine.succeed("systemd-run --uid=alice --unit=reader ${pkgs.bash}/bin/bash -c 'exec 3>>/home/alice/many/7; exec ${pkgs.coreutils}/bin/sleep 100000'")
        machine.wait_until_succeeds("ls -l /proc/$(systemctl show -P MainPID reader)/fd | grep -q many/7", timeout=10)
        out = machine.succeed("${pkgs.strace}/bin/strace -f -qq -e trace=execve -o /tmp/trace scratch-dirs-age-out --dry-run /home/alice/many 2>&1")
        assert "would delete 301 entries" in out and "KEPT (a process uses it): /home/alice/many/7" in out, out[-500:]
        scans = int(machine.succeed("grep -c 'mindepth\", \"3\"' /tmp/trace"))
        assert 2 <= scans <= 6, scans  # a fresh one for each of the two directories
        machine.succeed("date -s \"$(date -d '-20 days')\"")
        machine.succeed("test -e /home/alice/jobs/argv/f && test -e /home/alice/jobs/venv/f")

    with subtest("root's delete stops at a mount made meanwhile, and at a symlink"):
        bin = machine.succeed("grep -oE '/nix/store/[^:\"]*tree-rm[^:\"/]*/bin' $(readlink -f $(command -v scratch-dirs-age-out)) | head -n1").strip()
        machine.succeed("mount --bind /srv/outside /home/alice/late/a/m")
        machine.fail(f"{bin}/tree-rm /home/alice/late $(id -u alice) a")
        machine.succeed("test -e /srv/outside/f && umount /home/alice/late/a/m")
        machine.succeed("ln -s /srv/outside /home/alice/late/a/l")
        machine.succeed(f"{bin}/tree-rm /home/alice/late $(id -u alice) a")
        machine.succeed("test -e /srv/outside/f && test ! -e /home/alice/late/a")

    with subtest("no user can hold the lock"):
        machine.fail("su alice -c 'flock -n /run/scratch-dirs-age-out.lock true'")

    with subtest("a model goes with its files, one in use stays whole"):
        machine.fail(f"test -e {hub}/models--org--idle")
        machine.fail(f"test -e {hub}/{stored['idle']}")
        machine.fail(f"test -e {hub}/{stored['idle']}.refs")
        # Old, but linked; without a link, but a download is at it.
        machine.succeed(f"test $(stat -Lc %s {hub}/models--org--oldfile/snapshots/rev-oldfile/model.bin) = 1048576")
        machine.succeed(f"test -e {hub}/{stored['oldfile']}.refs && test -e {noted} && test -e {locked}")
        # The library's notes: without them it gives the store up.
        machine.succeed(f"test -s {hub}/{stored['used']}.refs && test -s {hub}/blobs/.huggingface-shared-blobs")
        machine.succeed(f"test $(stat -Lc %s {hub}/models--org--used/snapshots/rev-used/model.bin) = 1048576")
        machine.succeed("test -e /home/alice/.cache/huggingface/token")
        machine.fail("test -e /home/alice/.cache/pip")

    with subtest("engine stores: images only"):
        machine.succeed("test -z \"$(ls -A /home/alice/.local/share/docker /home/alice/.local/share/containers | grep -v :)\"")
        machine.succeed("test -e /home/bob/.local/share/containers/storage/overlay-containers/abc/f")
        machine.succeed("test -e /home/bob/.local/share/docker/volumes/data/f && test -e /home/carol/.local/share/docker/containers/abc/f")
        assert "KEPT (a container, volume or secret" in jlog, jlog

    with subtest("the list, for its owner only"):
        tsv = machine.succeed("su alice -c 'cat /var/lib/scratch-removed/alice.tsv'")
        print(tsv)
        assert "hf download org/idle (had revision rev-idle" in tsv, tsv
        assert "/home/alice/jobs/old\t" in tsv and "run the job again" in tsv, tsv
        assert "/home/bob" not in tsv, tsv
        machine.fail("su bob -c 'cat /var/lib/scratch-removed/alice.tsv'")
        machine.fail("su alice -c 'echo x >> /var/lib/scratch-removed/alice.tsv'")

    with subtest("a tight disk: caches after 3 days, scratch as ever"):
        machine.succeed("su bob -c 'mkdir -p ~/.cache/npm ~/jobs/new && echo x | tee ~/.cache/npm/f ~/jobs/new/f'")
        machine.succeed("cat /home/bob/slow/m/f")
        machine.succeed("date -s \"$(date -d '+5 days')\"")
        machine.succeed("systemctl start scratch-dirs-pressure.service")
        machine.fail("test -e /home/bob/.cache/npm")
        machine.fail("test -e /home/bob/slow/m")
        machine.succeed("test -e /home/bob/jobs/new/f")

    machine.fail("scratch-dirs-age-out --dry-run --unknown")
    machine.fail("scratch-dirs-age-out --dry-run --days 0")
  '';
}
