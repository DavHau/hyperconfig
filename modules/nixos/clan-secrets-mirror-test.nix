# The secrets mirror (./clan-secrets-mirror.nix) against a local bare repo
# standing in for GitHub: an empty remote is fine, then the first clone, a
# fast-forward, a force push (old tip kept under refs/backup/, main follows),
# a remote that becomes reachable late (as at boot: the run waits and
# succeeds) and one that stays unreachable (unit fails after the retries,
# later runs after one try, also when the first was killed; mirror untouched).
#
# A container test (systemd-nspawn, no VM): git, a timer and a bare repo
# need no kernel of their own.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "clan-secrets-mirror";

  containers.machine = { lib, ... }: {
    imports = [ ./clan-secrets-mirror.nix ];
    # What clan would provide: the generator declaration is ignored here,
    # and a file:// remote needs no deploy key.
    options.clan.core.vars.generators = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
    };
    config = {
      clan.core.vars.generators.clan-secrets-pull.files.id_ed25519.path = "/nonexistent";
      clanSecretsMirror.url = "file:///srv/remote.git";
      programs.git = {
        enable = true;
        config.user = { name = "test"; email = "test@test"; };
      };
    };
  };

  testScript = ''
    import re

    def mirror_main():
        return machine.succeed("git -C /var/lib/clan-secrets rev-parse refs/heads/main").strip()

    def push(*commands):
        machine.succeed("cd /srv/work && " + " && ".join(commands))
        return machine.succeed("git -C /srv/remote.git rev-parse refs/heads/main").strip()

    machine.wait_for_unit("clan-secrets-mirror.timer")
    # Runs are started by hand from here on.
    machine.succeed("systemctl stop clan-secrets-mirror.timer")
    machine.succeed(
        "git init --quiet --bare --initial-branch=main /srv/remote.git",
        "git init --quiet --initial-branch=main /srv/work",
        "git -C /srv/work remote add origin /srv/remote.git",
    )

    with subtest("an empty remote is no failure"):
        machine.succeed("systemctl start clan-secrets-mirror.service")
        machine.fail("git -C /var/lib/clan-secrets rev-parse --verify --quiet refs/heads/main")
        assert machine.succeed("stat -c %a:%U /var/lib/clan-secrets").strip() == "700:root"

    with subtest("first clone"):
        first = push("echo 1 > f", "git add f", "git commit -qm 1", "git push -q origin main")
        machine.succeed("systemctl start clan-secrets-mirror.service")
        assert mirror_main() == first
        machine.succeed("git clone -q /var/lib/clan-secrets /tmp/clone && test \"$(cat /tmp/clone/f)\" = 1")

    with subtest("fast-forward"):
        second = push("echo 2 > f", "git commit -qam 2", "git push -q origin main")
        machine.succeed("systemctl start clan-secrets-mirror.service")
        assert mirror_main() == second
        machine.fail("git -C /var/lib/clan-secrets for-each-ref refs/backup | grep -q .")

    with subtest("a force push is followed, the old tip kept"):
        rewritten = push("git commit -q --amend -m 2b", "git push -qf origin main")
        machine.succeed("systemctl start clan-secrets-mirror.service")
        assert mirror_main() == rewritten
        backups = machine.succeed(
            "git -C /var/lib/clan-secrets for-each-ref --format='%(refname) %(objectname)' refs/backup"
        ).strip().splitlines()
        assert len(backups) == 1, backups
        name, target = backups[0].split()
        assert target == second, backups
        assert re.fullmatch(r"refs/backup/[0-9]{8}T[0-9]{6}Z", name), name

    def show(prop):
        return machine.succeed(f"systemctl show -p {prop} --value clan-secrets-mirror.service").strip()

    with subtest("a remote reachable only later is no failure"):
        third = push("echo 3 > f", "git commit -qam 3", "git push -q origin main")
        machine.succeed("mv /srv/remote.git /srv/gone.git")
        # Starts this close together hit systemd's start limit (reset-failed
        # clears the count); the timer's never do.
        machine.succeed("systemctl reset-failed clan-secrets-mirror.service")
        machine.succeed("systemctl start --no-block clan-secrets-mirror.service")
        machine.wait_until_succeeds(
            "journalctl -u clan-secrets-mirror.service | grep 'not readable yet.*/srv/remote.git'"
        )
        # Still waiting after a few tries.
        machine.succeed("sleep 3")
        assert show("ActiveState") == "activating", show("ActiveState")
        invocation = show("InvocationID")
        machine.succeed("mv /srv/gone.git /srv/remote.git")
        machine.wait_until_succeeds(
            "systemctl show -p ActiveState clan-secrets-mirror.service | grep -x ActiveState=inactive",
            timeout=30,
        )
        # The same run, not a later one.
        assert show("InvocationID") == invocation
        assert show("Result") == "success", show("Result")
        assert mirror_main() == third

    with subtest("a remote that stays unreachable fails the unit, the mirror stays"):
        machine.succeed("mv /srv/remote.git /srv/gone.git")
        machine.succeed("systemctl reset-failed clan-secrets-mirror.service")
        # `timeout` exits 124 if the retries did not end.
        status, _ = machine.execute("timeout 180 systemctl start clan-secrets-mirror.service", timeout=200)
        assert status == 1, status
        machine.succeed("systemctl is-failed clan-secrets-mirror.service")
        assert mirror_main() == third

    with subtest("the next run fails after one try: no gap in `failed` for the alert"):
        status, _ = machine.execute("timeout 10 systemctl start clan-secrets-mirror.service")
        assert status == 1, status
        machine.succeed("systemctl is-failed clan-secrets-mirror.service")

    with subtest("back again: success, the marker is gone"):
        machine.succeed("mv /srv/gone.git /srv/remote.git")
        machine.succeed("systemctl reset-failed clan-secrets-mirror.service")
        machine.succeed("systemctl start clan-secrets-mirror.service")
        assert show("Result") == "success", show("Result")
        machine.fail("test -e /run/clan-secrets-mirror/unread")

    with subtest("a run killed while waiting is not followed by another wait"):
        machine.succeed("mv /srv/remote.git /srv/gone.git")
        machine.succeed("systemctl start --no-block clan-secrets-mirror.service")
        machine.wait_until_succeeds("test -e /run/clan-secrets-mirror/unread", timeout=30)
        machine.succeed("systemctl stop clan-secrets-mirror.service")
        status, _ = machine.execute("timeout 10 systemctl start clan-secrets-mirror.service")
        assert status == 1, status
  '';
}
