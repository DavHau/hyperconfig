# Entity storage's ext4 backend (./ext4.nix) on a plain ext4 root, as on
# vit: the initrd switches project quotas on only at a boot after every
# boot entry was found able to mount the root with them (the root still
# mounts, again after a reboot); alice's existing home is tagged in
# place (home vs. the scratch tier: ~/scratch, ~/.cache, a scratchPath),
# without following her symlinks, files of another uid left alone; limits
# hold (EDQUOT), never below current use; the quota series appear; and the
# first run ages scratch out before tagging resets its ctimes, deleting
# only idle top-level entries of the scratch tier, never the home's.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "entity-storage-ext4";
  nodes.machine = {
    imports = [ ./default.nix ];
    virtualisation.diskSize = 2048;
    users.users.alice = {
      isNormalUser = true;
      uid = 1101;
    };
    users.users.bob = {
      isNormalUser = true;
      uid = 1102;
    };
    hyper.entityStorage = {
      enable = true;
      backend = "ext4";
      defaults = {
        homeQuota = "50M";
        scratchQuota = "100M";
      };
      users.alice.scratchPaths = [
        "jobs"
        "run*"
      ];
      users.bob = { };
      # A service's state directory; its uid is nobody's business.
      users.svc = {
        projectId = 900001;
        homeQuota = "20M";
      };
    };
    users.users.svc = {
      isSystemUser = true;
      group = "svc";
      home = "/var/lib/svc";
      createHome = true;
    };
    users.groups.svc = { };
    # Under test control.
    systemd.timers.entity-storage-ext4.enable = false;
    systemd.timers.scratch-dirs-age-out.enable = false;
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    # No verdict yet that every boot entry can mount the root with the
    # feature on: the initrd leaves it off, the tool waits.
    machine.succeed("journalctl -b -o cat | grep -q 'not enabling project quotas yet'")
    machine.fail("dumpe2fs -h /dev/disk/by-label/nixos 2>/dev/null | grep -q '^Project quota inode:'")
    # Boot entries (the VM has no boot loader: a stand-in dir): one of
    # this system (marker), one of an older system without the modules.
    sys = machine.succeed("readlink -f /run/current-system").strip()
    machine.succeed(
        "mkdir -p /tmp/entries",
        f"echo 'options init={sys}/init' > /tmp/entries/new.conf",
        "echo 'options init=/nix/store/00000000000000000000000000000000-old/init' > /tmp/entries/old.conf",
    )
    out = machine.succeed("ENTITY_STORAGE_EXT4_ENTRIES=/tmp/entries entity-storage-ext4 2>&1")
    print(out)
    assert "without the quota modules in their initrd: 1 of 2" in out, out
    machine.fail("test -e /var/lib/entity-storage-ext4/initrd-ready")
    # Reported, by name and as a metric.
    machine.succeed("grep -qx old.conf /var/lib/entity-storage-ext4/blocked")
    machine.succeed("systemctl start entity-storage-ext4-metrics.service")
    prom = machine.succeed("cat /run/entity-storage-ext4/entity-storage-ext4.prom")
    assert "entity_storage_limits_active 0" in prom and "entity_storage_limits_blocked 1" in prom, prom
    # The old entry gone (store GC): ready; the next boot switches it on.
    # One whose kernel is gone can't boot and holds nothing back.
    machine.succeed(
        "rm /tmp/entries/old.conf",
        "printf 'linux /EFI/gone.efi\\noptions init=/nix/store/x/init\\n' > /tmp/entries/hand-made.conf",
    )
    # Entries that may still boot do: a kernel that is there, a path in a
    # spelling the check can't follow, a unified kernel image.
    for make, undo in [
        ("mkdir -p /EFI/Linux && touch /EFI/gone.efi", "rm /EFI/gone.efi"),
        ("printf 'linux \\\\EFI\\\\old.efi\\n' > /tmp/entries/odd.conf", "rm /tmp/entries/odd.conf"),
        ("touch /EFI/Linux/uki.efi", "rm /EFI/Linux/uki.efi"),
    ]:
        machine.succeed(make)
        out = machine.succeed("ENTITY_STORAGE_EXT4_ENTRIES=/tmp/entries entity-storage-ext4 2>&1")
        assert "initrd: 1 of 2" in out, out
        machine.fail("test -e /var/lib/entity-storage-ext4/initrd-ready")
        machine.succeed(undo)
    machine.succeed("ENTITY_STORAGE_EXT4_ENTRIES=/tmp/entries entity-storage-ext4")
    machine.succeed("grep -qx ready /var/lib/entity-storage-ext4/initrd-ready")
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("multi-user.target")
    print(machine.succeed("journalctl -b -o cat | grep -i 'project quota' || true"))
    machine.succeed("dumpe2fs -h /dev/disk/by-label/nixos 2>/dev/null | grep -q '^Project quota inode:'")
    machine.succeed("findmnt -n /")

    # alice's home before the first run: an old job, a live job, home data,
    # a symlink out of the tier to root's files, a file of another uid.
    machine.succeed(
        "su - alice -c 'mkdir -p ~/jobs/old ~/jobs/live ~/code ~/.cache/pip'",
        "su - alice -c 'head -c 20M /dev/zero > ~/jobs/old/blob && head -c 5M /dev/zero > ~/jobs/live/blob'",
        "su - alice -c 'head -c 5M /dev/zero > ~/code/src && head -c 3M /dev/zero > ~/.cache/pip/w; mkdir ~/.cache/stale'",
        "su - alice -c 'ln -s /etc ~/jobs/etc-link && ln -s /root ~/code/root-link'",
        "mkdir -p /home/alice/code/rootdir && echo r > /home/alice/code/rootdir/f",
        "mkdir -p /srv/outside && echo keep > /srv/outside/f && su - alice -c 'ln -s /srv/outside ~/jobs/out-link'",
    )
    machine.succeed("date -s \"$(date -d '+20 days')\"")
    machine.succeed("su - alice -c 'echo y >> ~/jobs/live/blob && echo y >> ~/.cache/pip/w && mkdir ~/.cache/new && echo l > ~/.cache/pip/linked && ln ~/.cache/pip/linked ~/code/w-link'")
    # The real first run comes after the age-out's boot grace (timer).
    out = machine.succeed("SCRATCH_BOOT_GRACE_SEC=0 entity-storage-ext4 2>&1")
    print(out)
    # Aged out before tagging: the idle job and cache entry, nothing else.
    machine.fail("test -e /home/alice/jobs/old")
    machine.fail("test -e /home/alice/.cache/stale")
    machine.succeed("test -e /home/alice/jobs/live/blob && test -e /home/alice/code/src && test -e /home/alice/.cache/pip/w")
    machine.succeed("test -L /home/alice/jobs/out-link && test \"$(cat /srv/outside/f)\" = keep")
    assert "alice: tagged /home/alice" in out and "foreign=2" in out, out

    def proj(p):
        return machine.succeed(f"lsattr -pd {p} | awk '{{print $1}}'").strip()
    assert proj("/home/alice") == "1101", proj("/home/alice")
    assert proj("/home/alice/code/src") == "1101"
    assert proj("/home/alice/jobs") == "1001101"
    assert proj("/home/alice/jobs/live/blob") == "1001101"
    assert proj("/home/alice/.cache/pip/w") == "1001101"
    assert proj("/home/alice/scratch") == "1001101"
    # Not followed, not taken: symlink targets and root's files.
    assert proj("/etc") == "0", proj("/etc")
    assert proj("/srv/outside/f") == "0"
    assert proj("/home/alice/code/rootdir/f") == "0"
    machine.succeed("lsattr -d /home/alice/jobs | grep -q P")
    # New files inherit.
    machine.succeed("su - alice -c 'mkdir ~/scratch/run && echo x > ~/scratch/run/f'")
    assert proj("/home/alice/scratch/run/f") == "1001101"

    # A file hardlinked into both tiers before tagging (new links across
    # projects are refused) keeps its project: no daily flip.
    before = proj("/home/alice/code/w-link")
    assert before in ("1101", "1001101"), before
    machine.succeed("touch -d '-2 days' /var/lib/entity-storage-ext4/alice && entity-storage-ext4")
    assert proj("/home/alice/code/w-link") == before
    machine.fail("su - alice -c 'ln ~/code/src ~/scratch/src-link'")

    # Limits: home 50M, scratch 100M.
    print(machine.succeed("repquota -P -n / -s"))
    machine.fail("su - alice -c 'head -c 60M /dev/zero > ~/code/big' 2>&1")
    machine.succeed("su - alice -c 'rm -f ~/code/big; head -c 60M /dev/zero > ~/scratch/run/big'")
    machine.fail("su - alice -c 'head -c 60M /dev/zero > ~/jobs/big2' 2>&1")
    machine.succeed("su - alice -c 'rm -f ~/jobs/big2'")
    # df on a dir of the tier shows the tier's limit.
    print(machine.succeed("su - alice -c 'df -h ~ ~/scratch'"))

    # Never below use: bob already holds more than his home limit (written
    # while his limit was lifted, as a home is before its first run).
    machine.succeed("setquota -P 1102 0 0 0 0 /")
    machine.succeed("su - bob -c 'head -c 70M /dev/zero > ~/big'")
    # And 95M of 100M scratch, a job still writing as the limits begin.
    machine.succeed("setquota -P 1001102 0 0 0 0 /; rm -f /var/lib/entity-storage-ext4/bob.scratch.*")
    machine.succeed("su - bob -c 'mkdir -p ~/scratch; head -c 95M /dev/zero > ~/scratch/run'")
    machine.succeed("rm -f /var/lib/entity-storage-ext4/bob")
    # A first tagging inside the age-out's boot grace waits.
    out = machine.succeed("entity-storage-ext4 2>&1")
    assert "bob: first tagging waits" in out, out
    out = machine.succeed("SCRATCH_BOOT_GRACE_SEC=0 entity-storage-ext4 2>&1")
    print(out)
    assert "bob home: uses" in out, out
    machine.succeed("su - bob -c 'echo more >> ~/small'")
    machine.succeed("entity-storage-ext4")
    machine.succeed("su - bob -c 'head -c 8M /dev/zero >> ~/scratch/run'")
    machine.fail("su - bob -c 'head -c 20M /dev/zero >> ~/scratch/run' 2>&1")
    # A raised limit helps at once also who was over the old one.
    machine.succeed(
        "tool=$(readlink -f $(command -v entity-storage-ext4)); cfg=$(grep -oE '/nix/store/[^ \"]*entity-storage-ext4.json' $tool | head -n1);"
        " ${pkgs.jq}/bin/jq '.users.bob.scratchQuota = \"108M\"' $cfg > /tmp/raised.json; sed \"s#$cfg#/tmp/raised.json#\" $tool > /tmp/raised; bash /tmp/raised",
        "su - bob -c 'head -c 5M /dev/zero > ~/scratch/more'",
        "test -s /var/lib/entity-storage-ext4/bob.scratch.over",
        "su - bob -c 'rm ~/scratch/more ~/scratch/run'",
        "bash /tmp/raised",
        "test ! -e /var/lib/entity-storage-ext4/bob.scratch.over",
        "entity-storage-ext4",
        "test ! -e /var/lib/entity-storage-ext4/bob.scratch.over",
    )

    # A service user: a limit, no ~/scratch.
    assert proj("/var/lib/svc") == "900001", proj("/var/lib/svc")
    machine.fail("test -e /var/lib/svc/scratch")
    machine.fail("runuser -u svc -- dd if=/dev/zero of=/var/lib/svc/big bs=1M count=30")
    # Full is full: the next run gives nothing extra.
    machine.succeed("sync; entity-storage-ext4")
    machine.fail("runuser -u svc -- dd if=/dev/zero of=/var/lib/svc/more bs=1M count=3")
    # A pattern in scratchPaths.
    machine.succeed("su - alice -c 'mkdir ~/run1' && touch -d '-2 days' /var/lib/entity-storage-ext4/alice && entity-storage-ext4")
    assert proj("/home/alice/run1") == "1001101", proj("/home/alice/run1")

    # Metrics in the same shape as the ZFS hosts'.
    machine.succeed("systemctl start entity-storage-ext4-metrics.service")
    prom = machine.succeed("cat /run/entity-storage-ext4/entity-storage-ext4.prom")
    print(prom)
    assert 'zfs_dataset_quota_bytes{dataset="ext4:/home/alice",kind="quota"} 52428800' in prom, prom
    assert 'dataset="ext4:/scratch/alice"' in prom, prom
    assert "entity_storage_limits_active 1" in prom, prom

    # Idempotent; project ids reset by the owner are put back, also into
    # a project at its limit (60M of 100M used, 50M moved out and back).
    machine.succeed("su - alice -c 'chattr -p 0 ~/scratch/run/f ~/scratch/run/big'")
    machine.succeed("su - alice -c 'head -c 35M /dev/zero > ~/scratch/run/fill'")
    machine.succeed("touch -d '-2 days' /var/lib/entity-storage-ext4/alice")
    out = machine.succeed("entity-storage-ext4 2>&1")
    print(out)
    assert proj("/home/alice/scratch/run/f") == "1001101"
    assert proj("/home/alice/scratch/run/big") == "1001101", out

    # A reboot: the feature stays, the root mounts, the initrd step is a no-op.
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("dumpe2fs -h /dev/disk/by-label/nixos 2>/dev/null | grep -q '^Project quota inode:'")
    # Enforced again at boot, before the hourly run.
    machine.wait_for_unit("entity-storage-ext4-enforce.service")
    assert proj("/home/alice/jobs/live/blob") == "1001101"
    machine.fail("su - alice -c 'head -c 60M /dev/zero > ~/code/big' 2>&1")
    machine.succeed("entity-storage-ext4")
  '';
}
