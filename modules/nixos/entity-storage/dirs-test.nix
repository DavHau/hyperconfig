# Directory scratch age-out (./scratch-dirs-age-out.sh, scratchDirs) on a
# plain filesystem, no ZFS: an entry idle for 20 days goes (as the dir's
# owner), one written or only read recently stays, so do one a process
# has as its cwd or keeps open (bob's other entries are idle and go),
# a symlink entry and its target, and
# entries of a scratch dir that is itself a symlink. Globs expand; nothing
# is deleted in the first hour after boot.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "scratch-dirs-age-out";
  nodes.machine = {
    imports = [ ./default.nix ];
    users.users.alice.isNormalUser = true;
    users.users.bob.isNormalUser = true;
    hyper.entityStorage.scratchDirs = [
      "/home/*/jobs"
      "/srv/linked"
      "/home/*/up/x/jobs"
      "/home/alice/rootjobs"
    ];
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
    machine.succeed("date -s \"$(date -d '+20 days')\"")
    machine.succeed("echo y >> /home/alice/jobs/live/f")
    machine.succeed("cat /home/alice/jobs/read/f >/dev/null")
    machine.succeed("systemd-run --uid=alice -p WorkingDirectory=/home/alice/jobs/cwd --unit=parked sleep 100000")
    machine.succeed("systemd-run --uid=bob --unit=holder ${pkgs.bash}/bin/bash -c 'exec 3</home/bob/jobs/open/f; exec ${pkgs.coreutils}/bin/sleep 100000'")
    machine.wait_until_succeeds("ls -l /proc/$(systemctl show -P MainPID holder.service)/fd | grep -q /home/bob/jobs/open/f", timeout=10)

    out = machine.succeed("scratch-dirs-age-out --dry-run 2>&1")
    print(out)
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
    machine.fail("scratch-dirs-age-out --dry-run --days 0")
  '';
}
