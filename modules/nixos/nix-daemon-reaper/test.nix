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
# build survives; metrics count it. Free-space GC: back on the fleet's
# daemon config, fast-nix-gc-pressure (threshold above the VM's free
# space) deletes a dead path, and a second run right after skips.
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
      systemd.timers.fast-nix-gc-pressure.enable = false;
      systemd.timers.fast-nix-gc.enable = false;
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
      users.users.alice = {
        isNormalUser = true;
      };
      environment.systemPackages = [ pkgs.util-linux ];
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
        "printf '[Service]\\nEnvironment=NIX_CONFIG=\\n' > /run/systemd/system/nix-daemon.service.d/clear.conf && "
        "systemctl daemon-reload && systemctl restart nix-daemon.service"
    )
    machine.wait_until_succeeds("! grep -q -- '->' /proc/locks", timeout=60)
    dead = machine.succeed("echo dead-$RANDOM > /tmp/d; nix-store --add /tmp/d").strip()
    machine.succeed(f"test -e {dead}")
    # --keep-recent 0h keeps what was registered this very second
    t0 = int(machine.succeed("date +%s"))
    machine.wait_until_succeeds(f"test $(date +%s) -gt {t0}")
    machine.succeed("systemctl start fast-nix-gc-pressure.service")
    machine.fail(f"test -e {dead}")
    out = machine.succeed("journalctl -u fast-nix-gc-pressure -o cat")
    print(out)
    assert "collecting until" in out, out
    machine.succeed("systemctl start fast-nix-gc-pressure.service")
    out = machine.succeed("journalctl -u fast-nix-gc-pressure -o cat")
    assert "nothing new to free; skip" in out, out
    # builds work afterwards
    machine.succeed("echo after > /tmp/a; nix-store --add /tmp/a")
  '';
}
