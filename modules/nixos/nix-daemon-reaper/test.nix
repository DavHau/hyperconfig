# VM test of ./default.nix (check nix-daemon-reaper) and of the
# free-space GC in ../fast-nix-gc, on one machine with its own daemon.
# Reaper: the daemon first gets nix's old in-daemon auto-GC (min-free via
# NIX_CONFIG, the fleet forbids it in nix.settings), another process
# holds gc.lock shared (as a GC-socket client or a builder would), and a
# client adding a path is killed by `timeout` while its worker waits for
# its own auto-GC (that GC queues for gc.lock exclusive): som's orphan of
# 2026-12-18. A live client
# (a build sleeping 600 s) runs alongside. The reaper's first run only
# records the dead-client worker, a run after --after reaps it; the live
# build survives; metrics count it. Free-space GC, back on the fleet's
# daemon config, with a threshold above the VM's free space (every run
# is short of its target): it deletes a dead path; runs that free less
# than pressureMinGain double the wait (up to the max), new collectable
# paths bring a run forward, a productive run resets it, below the floor
# no backoff holds and the floor's own keep-recent applies, sparing a
# live temp root. Daily and free-space GC concurrently, both orders:
# neither queues on gc.lock behind the other (only on their own lock),
# the free-space GC skips, the daily run's end counts as a run. The
# gc.lock holder metric tells a GC unit from anything else.
# Disk images of finished VM tests go after an hour, one in use stays.
# Build directories: a killed worker's goes, a live build's stays, one of
# --keep-failed goes after its week.
{ pkgs, inputs }:
let
  inherit (pkgs) lib;
in
pkgs.testers.runNixOSTest {
  name = "nix-daemon-reaper";
  node.specialArgs = { inherit inputs; };

  nodes.machine =
    { config, pkgs, ... }:
    {
      imports = [
        ../fast-nix-gc
        ./default.nix
      ];
      virtualisation.memorySize = 2048;
      virtualisation.writableStore = true;
      virtualisation.useNixStoreImage = true;
      nix.settings.experimental-features = [ "nix-command" ];
      nix.settings.sandbox = false;
      # timers off: the script runs the units by hand
      systemd.timers.nix-daemon-reaper.enable = false;
      systemd.timers.nix-build-dirs-clean.enable = false;
      systemd.timers.fast-nix-gc-pressure.enable = false;
      systemd.timers.fast-nix-gc.enable = false;
      systemd.timers.nix-test-images-clean.enable = false;
      # The old configuration, for the orphan only: the daemon gets nix's
      # in-daemon auto-GC through NIX_CONFIG (nix.settings must keep
      # min-free 0, the assertion).
      systemd.services.nix-daemon.environment.NIX_CONFIG = ''
        min-free = 1000000000000000
        max-free = 1000000000000001
        min-free-check-interval = 0
      '';
      # absurd threshold: every run of the free-space GC wants to collect
      hyper.fastNixGc.freeBelow = 1000 * 1000 * 1000 * 1000 * 1000;
      hyper.fastNixGc.pressureKeepRecent = "0h";
      hyper.fastNixGc.pressureMinGain = 1024 * 1024;
      hyper.fastNixGc.pressureMinInterval = 10;
      hyper.fastNixGc.pressureMaxInterval = 20;
      hyper.fastNixGc.pressureFloor = 0;
      # the skips log at info, which the fleet drops
      systemd.services.fast-nix-gc-pressure.serviceConfig.LogLevelMax = lib.mkForce "debug";
      users.users.alice = {
        isNormalUser = true;
      };
      environment.systemPackages = [ pkgs.util-linux ];
      # exec: without a sandbox only the builder itself dies with its worker
      environment.etc."sleep.nix".text = ''
        { secs }:
        derivation {
          name = "sleep-" + secs;
          system = builtins.currentSystem;
          builder = "/bin/sh";
          args = [ "-c" "exec ${pkgs.coreutils}/bin/sleep ''${secs}" ];
        }
      '';
      # a test driver that refers to its disk image
      environment.etc."image.nix".text = ''
        { n }:
        let
          sh = name: cmd: derivation {
            inherit name n;
            system = builtins.currentSystem;
            builder = "/bin/sh";
            args = [ "-c" cmd ];
          };
          image = sh "nixos-disk-image" "echo image $n > $out";
        in
        sh "nixos-test-driver" "echo ${"$"}{image} > $out"
      '';
      environment.etc."failing.nix".text = ''
        derivation {
          name = "failing";
          system = builtins.currentSystem;
          builder = "/bin/sh";
          args = [ "-c" "echo x > f; exit 1" ];
        }
      '';
      environment.etc."long.nix".text = ''
        derivation {
          name = "long";
          system = builtins.currentSystem;
          builder = "/bin/sh";
          args = [ "-c" "${pkgs.coreutils}/bin/sleep 600; echo > $out" ];
        }
      '';
    };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("nix-daemon.socket")

    # --- a live long client: its build sleeps 600 s, the client stays connected
    machine.succeed(
        "su - alice -c 'setsid nix-build --no-out-link /etc/long.nix > /tmp/long.log 2>&1 < /dev/null &'"
    )
    # anchored: a bare pattern also matches the test's own sh -c
    rc, _ = machine.execute("timeout 60 sh -c 'until pgrep -f \"bin/sleep 600$\"; do sleep 1; done'")
    print(machine.execute("cat /tmp/long.log")[1])
    assert rc == 0, "the long build did not start"

    # --- the orphan: gc.lock held shared, a client adds a path, its worker
    # waits for its own auto-GC; the client is killed, the worker stays
    machine.succeed("setsid flock -o -s /nix/var/nix/gc.lock sleep 3600 >/dev/null 2>&1 < /dev/null &")
    machine.wait_until_succeeds("grep -Eq '^[0-9]+: FLOCK +ADVISORY +READ' /proc/locks")
    machine.fail(
        "su - alice -c 'echo orphan-$RANDOM > /tmp/o; timeout 5 nix-store --add /tmp/o'"
    )
    # its GC thread queues for gc.lock: the gc_lock_waiters metric sees it
    machine.wait_until_succeeds("grep -q -- '-> FLOCK' /proc/locks", timeout=30)
    out = machine.succeed("nix-daemon-reaper --dry-run --after 0 --state /tmp/s0.json")
    print(out)
    assert out.count("would reap worker") == 1, out
    assert "gc_lock_waiters=0" not in out, out

    # --- reaper: first run records, second (after --after) reaps
    out = machine.succeed(
        "nix-daemon-reaper --after 3 --state /tmp/s.json --prom /tmp/m.prom"
    )
    print(out)
    assert "reaped=0" in out and "client_closed=1" in out, out
    machine.wait_until_succeeds(
        "nix-daemon-reaper --after 3 --state /tmp/s.json --prom /tmp/m.prom | grep -q 'reaped=1'",
        timeout=30,
    )
    m = machine.succeed("cat /tmp/m.prom")
    print(m)
    assert "nix_daemon_workers_reaped_total 1" in m, m
    assert "nix_daemon_workers_client_closed 1" in m, m
    out = machine.succeed("nix-daemon-reaper --after 3 --state /tmp/s.json --prom /tmp/m.prom")
    assert "client_closed=0" in out and "reaped_total=1" in out, out
    # the live build is untouched
    machine.succeed("pgrep -f 'bin/sleep 600$'")
    machine.succeed("pgrep -f '^nix-build --no-out-link /etc/long.nix'")

    # the systemd unit (the timer's path) runs and writes its textfile
    machine.succeed("systemctl start nix-daemon-reaper.service")
    machine.succeed("grep -q '^nix_gc_lock_waiters ' /run/nix-daemon-reaper/nix-daemon.prom")

    # --- release the lock; the live build is still connected and alive
    # -o above: the lock dies with flock, not with its sleep
    machine.succeed("pkill -f '^flock -o -s /nix/var/nix/gc.lock'")
    machine.wait_until_succeeds("! pgrep -f '^flock -o -s'")
    machine.succeed("pgrep -f 'bin/sleep 600$'")
    machine.succeed("pkill -f '^nix-build --no-out-link /etc/long.nix'")

    # --- free-space GC: back to the fleet's daemon config (no in-daemon
    # auto-GC, which would delete the dead path itself)
    machine.succeed("pkill -KILL -f '^nix-daemon [0-9]' || true")
    machine.succeed(
        "mkdir -p /run/systemd/system/nix-daemon.service.d && "
        "printf '[Service]\\nEnvironment=NIX_CONFIG=\\n' > /run/systemd/system/nix-daemon.service.d/zz-clear.conf && "
        "systemctl daemon-reload && systemctl restart nix-daemon.service"
    )
    # zz: after NixOS' own overrides.conf, which sets the test's min-free
    env = machine.succeed("systemctl show -p Environment --value nix-daemon.service")
    assert "min-free" not in env, env
    machine.wait_until_succeeds("! grep -q -- '->' /proc/locks", timeout=60)
    # --- build directories (with the fleet's daemon config: nothing waits
    # for a GC): a killed worker's goes; a live build's stays, and so does
    # what nix kept for its user, and what is no such directory
    builds = "/nix/var/nix/builds"

    def build_dirs():
        return set(machine.succeed(f"find {builds} -mindepth 1 -maxdepth 1 -name 'nix-*'").split())

    def start_build(secs):
        before = build_dirs()
        machine.succeed(
            f"su - alice -c 'setsid nix-build --no-out-link --argstr secs {secs} /etc/sleep.nix > /tmp/{secs}.log 2>&1 < /dev/null &'"
        )
        rc, _ = machine.execute(f"timeout 60 sh -c 'until pgrep -f \"bin/sleep {secs}$\"; do sleep 1; done'")
        assert rc == 0, machine.succeed(f"cat /tmp/{secs}.log")
        new = build_dirs() - before
        assert len(new) == 1, new
        return new.pop()

    machine.succeed(f"rm -rf {builds}/nix-*")
    live = start_build(602)
    dead = start_build(601)
    machine.succeed("systemctl start nix-build-dirs-clean.service")
    assert build_dirs() == {live, dead}
    # that worker is really killed in the middle of its build
    worker = dead.split("-")[1]
    machine.succeed(f"mkdir /tmp/target; touch /tmp/target/file; ln -s /tmp/target {dead}/link")
    machine.succeed(f"kill -KILL {worker}")
    machine.wait_until_succeeds(f"! test -e /proc/{worker}", timeout=30)
    machine.wait_until_succeeds("! pgrep -f 'bin/sleep 601$'", timeout=30)
    assert dead in build_dirs(), "nix removes it itself now?"
    # --keep-failed: its worker leaves with the client
    machine.fail("su - alice -c 'nix-build --keep-failed --no-out-link /etc/failing.nix'")
    kept = build_dirs() - {live, dead}
    assert len(kept) == 1, kept
    kept = kept.pop()
    machine.wait_until_succeeds(f"! test -e /proc/{kept.split('-')[1]}", timeout=30)
    link = f"{builds}/nix-{worker}-9"
    machine.succeed(f"mkdir -m 0700 {builds}/other; ln -s /tmp/target {link}")
    machine.succeed("systemctl start nix-build-dirs-clean.service")
    assert build_dirs() == {live, kept, link}, build_dirs()
    machine.succeed(f"test -d {builds}/other && test -e /tmp/target/file")
    # a kept one goes a week after nix kept it
    clean = machine.succeed("systemctl cat nix-build-dirs-clean.service | sed -n 's/^ExecStart=//p'").strip()
    machine.succeed(f"{clean} {builds} 0")
    assert build_dirs() == {live, link}, build_dirs()
    machine.succeed("pgrep -f 'bin/sleep 602$'")
    machine.succeed("pkill -f '^nix-build .*/etc/sleep.nix'")

    st_file = "/var/lib/fast-nix-gc-pressure/state"

    def pressure():
        cur = machine.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        machine.succeed("systemctl start fast-nix-gc-pressure.service")
        # every path ends with a "skip" or the "backoff <n> s" summary
        # line; wait for it to reach the journal
        q = f"journalctl -u fast-nix-gc-pressure -o cat --after-cursor='{cur}'"
        machine.wait_until_succeeds(f"{q} | grep -Eq 'skip$|backoff [0-9]+ s$'", timeout=30)
        out = machine.succeed(q)
        print(out)
        return out

    def state():
        # (end of the last run, backoff)
        _, e, b, _ = machine.succeed(f"cat {st_file}").split()
        return int(e), int(b)

    def wait_since(t, s):
        machine.wait_until_succeeds(f"test $(date +%s) -ge {t + s}", timeout=s + 30)

    def next_second():
        # --keep-recent 0h keeps what was registered this very second
        t0 = int(machine.succeed("date +%s"))
        machine.wait_until_succeeds(f"test $(date +%s) -gt {t0}")

    gc_ino = machine.succeed("stat -c %i /nix/var/nix/gc.lock").strip()

    def gc_lock_waiters():
        return int(machine.succeed(f"grep -- '->' /proc/locks | grep -c ':{gc_ino} ' || true").strip())

    # --- B2: a first run clears what the reaper part left behind
    next_second()
    pressure()
    machine.succeed(f"rm {st_file}")
    # one unproductive run (frees < 1 MiB, still below freeBelow)
    dead = machine.succeed("echo dead-$RANDOM > /tmp/d; nix-store --add /tmp/d").strip()
    machine.succeed(f"test -e {dead}")
    next_second()
    out = pressure()
    machine.fail(f"test -e {dead}")
    assert "collecting until" in out and "still only" in out, out
    t, b = state()
    assert b == 20, (t, b)
    # within the minimum interval: skip
    out = pressure()
    assert "(< 10 s); skip" in out, out
    assert state() == (t, b)
    # past it, inside the backoff, nothing new: skip
    wait_since(t, 10)
    out = pressure()
    assert "backoff 20 s" in out and "skip" in out and "collecting" not in out, out
    # 1.5 MiB of new paths (>= minGain, 1 MiB) bring the run forward; it
    # frees them (>= minGain): the backoff resets
    big = machine.succeed("head -c 1536K /dev/urandom > /tmp/big; nix-store --add /tmp/big").strip()
    next_second()
    # the db scan behind it runs at most every min interval
    machine.succeed("rm -f /run/fast-nix-gc/early-check")
    # (free space unknown, as in an old state file: only the scan counts)
    machine.succeed(f"cut -d' ' -f1-3 {st_file} > /tmp/st && cp /tmp/st {st_file}")
    out = pressure()
    assert "left the keep-recent window" in out and "collecting until" in out, out
    machine.fail(f"test -e {big}")
    t, b = state()
    assert b == 10, (t, b)
    # unproductive again: 20, then capped at the max (20)
    wait_since(t, 10)
    pressure()
    t, b = state()
    assert b == 20, (t, b)
    wait_since(t, 20)
    pressure()
    t, b = state()
    assert b == 20, (t, b)
    # the backoff ends early when free space fell by minGain since the
    # last run, never within the minimum interval
    free = int(machine.succeed("df -B1 --output=avail /nix/store | tail -n1"))
    now = int(machine.succeed("date +%s"))
    machine.succeed(f"echo {now - 2} {now - 1} 20 {free + 50 * 2**20} > {st_file}")
    out = pressure()
    assert "(< 10 s); skip" in out, out
    now = int(machine.succeed("date +%s"))
    machine.succeed(f"echo {now - 14} {now - 12} 20 {free + 50 * 2**20} > {st_file}")
    out = pressure()
    assert "less than after the last run" in out and "collecting until" in out, out
    t, b = state()
    # below the floor (here: the script with floor = everything) no
    # backoff holds, only the minimum interval
    wait_since(t, 10)
    import shlex
    exec_start = machine.succeed("systemctl show -p ExecStart --value fast-nix-gc-pressure.service")
    argv = shlex.split(exec_start.split("argv[]=", 1)[1].split(" ;", 1)[0])
    # ... and FLOOR_KEEP_RECENT replaces KEEP_RECENT: a fresh dead path
    # survives 1h above the floor, and goes with 0h below it
    argv[3], argv[7], argv[8] = "1h", "0", "0h"
    fresh = machine.succeed("echo fresh-$RANDOM > /tmp/f; nix-store --add /tmp/f").strip()
    next_second()
    machine.succeed(f"rm {st_file}")
    machine.succeed(" ".join(shlex.quote(a) for a in argv) + " 2>&1")
    machine.succeed(f"test -e {fresh}")
    t, b = state()
    wait_since(t, 10)
    argv[7] = str(10**18)
    # a running build's path: its client holds a temp root
    held = machine.succeed("echo held-$RANDOM > /tmp/h; nix-store --add /tmp/h").strip()
    machine.succeed(
        "mkdir -p /nix/var/nix/temproots; "
        f"setsid bash -c 'f=/nix/var/nix/temproots/$$; printf \"{held}\\0\" > $f; exec 8>>$f; flock 8; exec sleep 3600' >/dev/null 2>&1 </dev/null &"
    )
    machine.wait_until_succeeds(f"grep -qr {held} /nix/var/nix/temproots", timeout=30)
    next_second()
    out = machine.succeed(" ".join(shlex.quote(a) for a in argv) + " 2>&1")
    print(out)
    assert "collecting until" in out and "keeping the last 0h" in out, out
    machine.fail(f"test -e {fresh}")
    machine.succeed(f"test -e {held}")
    # ... also with a min interval above 5 min: 5 min apart, no backoff
    argv[5], argv[6] = "600", "2400"
    cmd = " ".join(shlex.quote(a) for a in argv) + " 2>&1"
    now = int(machine.succeed("date +%s"))
    machine.succeed(f"echo {now - 400} {now - 100} 2400 > {st_file}")
    out = machine.succeed(cmd)
    print(out)
    assert "(< 300 s); skip" in out, out
    machine.succeed(f"echo {now - 400} {now - 310} 2400 > {st_file}")
    out = machine.succeed(cmd)
    print(out)
    assert "collecting until" in out, out

    # --- images of finished VM tests go after their first hour, with what
    # refers to them; one in use (temp root on its test driver) stays
    done = machine.succeed("nix-build --no-out-link --argstr n done /etc/image.nix").strip()
    used = machine.succeed("nix-build --no-out-link --argstr n used /etc/image.nix").strip()
    img_done, img_used = [machine.succeed(f"cat {p}").strip() for p in (done, used)]
    assert img_done.endswith("-nixos-disk-image") and img_done != img_used, (img_done, img_used)
    # an unrelated dead path stays
    other = machine.succeed("echo other-$RANDOM > /tmp/other; nix-store --add /tmp/other").strip()
    machine.succeed(
        f"setsid bash -c 'f=/nix/var/nix/temproots/$$; printf \"{used}\\0\" > $f; exec 8>>$f; flock 8; exec sleep 3601' >/dev/null 2>&1 </dev/null &"
    )
    machine.wait_until_succeeds(f"grep -qr {used} /nix/var/nix/temproots", timeout=30)
    # not beside a GC
    machine.succeed("setsid flock -o /run/fast-nix-gc/lock sleep 3602 >/dev/null 2>&1 </dev/null &")
    machine.wait_until_fails("flock -n /run/fast-nix-gc/lock true", timeout=30)
    clean = machine.succeed("systemctl cat nix-test-images-clean.service | sed -n 's/^ExecStart=//p'").strip()
    machine.succeed(f"{clean} 0")
    machine.succeed(f"test -e {img_done}")
    machine.succeed("pkill -f '^sleep 3602'")
    machine.wait_until_succeeds("flock -n /run/fast-nix-gc/lock true", timeout=30)
    # nor behind another holder of gc.lock
    machine.succeed("setsid flock -o -s /nix/var/nix/gc.lock sleep 3603 >/dev/null 2>&1 </dev/null &")
    machine.wait_until_fails("flock -n /nix/var/nix/gc.lock true", timeout=30)
    machine.succeed(f"timeout 20 {clean} 0")
    machine.succeed(f"test -e {img_done}")
    machine.succeed("pkill -f '^sleep 3603'")
    machine.wait_until_succeeds("flock -n /nix/var/nix/gc.lock true", timeout=30)
    # nor on a nearly full disk
    machine.succeed(f"FLOOR=$((10**17)) {clean} 0 && test -e {img_done}")
    # the unit spares it in its first hour
    machine.succeed("systemctl start nix-test-images-clean.service")
    machine.succeed(f"test -e {img_done}")
    machine.succeed(f"{clean} 0")
    machine.succeed(f"! test -e {img_done} && ! test -e {done}")
    machine.succeed(f"test -e {img_used} && test -e {used} && test -e {other}")
    machine.succeed("pkill -f '^sleep 3601'")

    # --- B1: the daily GC runs (queued on gc.lock behind a reader):
    # the free-space GC skips and adds no gc.lock waiter
    machine.succeed("setsid flock -o -s /nix/var/nix/gc.lock sleep 3600 >/dev/null 2>&1 < /dev/null &")
    machine.wait_until_succeeds(f"grep -E 'FLOCK +ADVISORY +READ .*:{gc_ino} ' /proc/locks")
    machine.succeed("systemctl start --no-block fast-nix-gc.service")
    machine.wait_until_succeeds(f"grep -- '->' /proc/locks | grep -q ':{gc_ino} '", timeout=60)
    assert gc_lock_waiters() == 1
    machine.fail("flock -n /run/fast-nix-gc/lock true")
    # nobody but root can open the lock (and hold it)
    assert machine.succeed("stat -c %a:%U /run/fast-nix-gc").strip() == "700:root"
    machine.fail("su - alice -c 'flock -n /run/fast-nix-gc/lock true'")
    machine.succeed(f"echo 0 0 10 > {st_file}")
    out = pressure()
    assert "another fast-nix-gc runs; skip" in out, out
    assert gc_lock_waiters() == 1
    # holder is no GC unit: the alert's exemption doesn't apply
    out = machine.succeed("nix-daemon-reaper --state /tmp/s2.json --prom /tmp/m2.prom")
    assert "gc_lock_waiters=1 " in out and "gc_lock_held_by_gc_unit=0" in out, out
    machine.succeed("systemctl stop fast-nix-gc.service")

    # --- B1 reversed: a free-space GC runs, the daily one starts: it
    # waits on /run/fast-nix-gc/lock, not on gc.lock
    t = int(machine.succeed("date +%s"))
    wait_since(t, 10)  # the stopped daily run counts as a run
    machine.succeed(f"echo 0 0 10 > {st_file}")
    machine.succeed("systemctl start --no-block fast-nix-gc-pressure.service")
    machine.wait_until_succeeds(f"grep -- '->' /proc/locks | grep -q ':{gc_ino} '", timeout=60)
    machine.succeed("systemctl start --no-block fast-nix-gc.service")
    run_ino = machine.succeed("stat -c %i /run/fast-nix-gc/lock").strip()
    machine.wait_until_succeeds(f"grep -- '->' /proc/locks | grep -q ':{run_ino} '", timeout=30)
    assert gc_lock_waiters() == 1
    # release the reader: the free-space GC, then the daily one run through
    machine.succeed("pkill -f '^flock -o -s /nix/var/nix/gc.lock'")
    for u in ["fast-nix-gc-pressure", "fast-nix-gc"]:
        machine.wait_until_succeeds(f"test $(systemctl show -p ActiveState --value {u}.service) = inactive", timeout=120)
        assert machine.succeed(f"systemctl show -p Result --value {u}.service").strip() == "success"
    # the daily run's end counts as the last run
    machine.succeed(f"echo 0 0 10 > {st_file}")
    out = pressure()
    assert "(< 10 s); skip" in out, out

    # --- the holder metric names a GC unit (a stand-in unit, as the real
    # ones hold gc.lock only briefly in the VM)
    machine.succeed("systemd-run --unit=fake-gc $(command -v flock) /nix/var/nix/gc.lock $(command -v sleep) 600")
    machine.wait_until_succeeds(f"grep -E 'FLOCK +ADVISORY +WRITE .*:{gc_ino} ' /proc/locks", timeout=30)
    out = machine.succeed("nix-daemon-reaper --state /tmp/s3.json --gc-unit fake-gc.service")
    assert "gc_lock_held_by_gc_unit=1" in out, out
    out = machine.succeed("nix-daemon-reaper --state /tmp/s3.json")
    assert "gc_lock_held_by_gc_unit=0" in out, out
    machine.succeed("systemctl stop fake-gc.service")

    # builds work afterwards
    machine.succeed("echo after > /tmp/a; nix-store --add /tmp/a")
  '';
}
