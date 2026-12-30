# VM test of ./default.nix: a real borg job pushing over ssh to a real
# borg server, both with the module. Checks, in order:
#  1. the client goes down mid-run (clean shutdown): the stop commits a
#     checkpoint, the run is resumed after boot and completes;
#  2. the client loses power mid-run (crash): resumed after boot, completes;
#  3. the TARGET loses power mid-run: the client's run fails, is retried
#     with backoff while the server is down, and completes once it is back;
#  4. a stale repo lock that borg itself refuses to break (a foreign host
#     id) is broken by the server's sweep, a live client's lock never is;
#     a stale client cache lock is removed at the job's start;
#  5. no double runs: a resume check while the job runs starts nothing and
#     counts nothing; with no marker it does nothing; the bound holds.
{ pkgs }:
let
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  repoPath = "/var/lib/borg-repo";
  common = {
    imports = [ ./default.nix ];
    virtualisation.memorySize = 1536;
    virtualisation.diskSize = 2048;
  };
in
pkgs.testers.runNixOSTest {
  name = "borgbackup-resume";

  nodes.server = {
    imports = [ common ];
    services.openssh.enable = true;
    services.borgbackup.repos.client = {
      path = repoPath;
      authorizedKeys = [ keys.snakeOilEd25519PublicKey ];
    };
    hyper.borgbackupResume.sweepSec = 10;
  };

  nodes.client = {
    imports = [ common ];
    environment.etc."borg-ssh-key" = {
      source = keys.snakeOilEd25519PrivateKey;
      mode = "0600";
    };
    services.borgbackup.jobs.remote = {
      paths = [ "/data" ];
      repo = "borg@server:.";
      encryption = {
        mode = "repokey";
        passphrase = "test";
      };
      environment.BORG_RSH = "ssh -i /etc/borg-ssh-key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null";
      # slow enough to be cut off mid-run (~1.5 MB/s), checkpoints often
      extraArgs = "--lock-wait 600 --upload-ratelimit 1500";
      extraCreateArgs = [
        "--checkpoint-interval"
        "10"
      ];
      compression = "none";
      # a calendar slot that never comes during the test; its timer is
      # what the resume check looks at
      startAt = "*-01-01 00:00:00";
    };
    hyper.borgbackupResume = {
      bootDelaySec = 15;
      pollSec = 5;
      retryBaseSec = 10;
      retryMaxSec = 40;
      maxAttempts = 6;
    };
  };

  testScript = ''
    import time

    job = "borgbackup-job-remote.service"
    marker = "/var/lib/borgbackup-resume/remote"

    def repo_mb():
        return int(server.succeed("du -sm ${repoPath}/data 2>/dev/null | cut -f1 || echo 0").strip() or 0)

    def wait_progress(mb):
        base = repo_mb()
        server.wait_until_succeeds(f"[ $(du -sm ${repoPath}/data | cut -f1) -ge {base + mb} ]", timeout=240)

    def wait_done():
        client.wait_until_succeeds(f"test ! -e {marker}", timeout=600)
        client.wait_until_succeeds(f"[ \"$(systemctl show -P ActiveState {job})\" = inactive ]", timeout=60)
        assert client.succeed(f"systemctl show -P Result {job}").strip() == "success"

    def archives(extra=""):
        return client.succeed(f"borg-job-remote list --short {extra}").split()

    start_all()
    server.wait_for_unit("sshd.service")
    server.wait_until_succeeds("test -d ${repoPath}")
    client.wait_for_unit("multi-user.target")
    client.succeed("mkdir -p /data && head -c 120M /dev/urandom > /data/a && head -c 40M /dev/urandom > /data/b")

    with subtest("units: restartIfChanged off, resume timer, persistent job timer"):
        client.succeed(f"systemctl cat {job} | grep -qx 'X-RestartIfChanged=false'")
        client.succeed("systemctl cat borgbackup-job-remote.timer | grep -qx 'Persistent=true'")
        client.succeed("systemctl is-active borgbackup-resume-remote.timer")
        server.succeed("systemctl is-active borgbackup-lock-sweep.timer")
        server.succeed("sshd -T -C user=borg,host=client,addr=10.0.0.1 | grep -qix 'clientaliveinterval 15'")

    with subtest("1: client shut down mid-run: checkpoint, resumed after boot, completes"):
        client.succeed(f"systemctl start --no-block {job}")
        wait_progress(25)
        client.succeed(f"test -e {marker}")
        client.shutdown()
        client.start()
        client.wait_for_unit("multi-user.target")
        client.succeed(f"test -e {marker}")
        client.wait_until_succeeds("journalctl -b -u borgbackup-resume-remote -o cat | grep -q 'interrupted by a reboot'", timeout=120)
        wait_done()
        # the stop interrupted borg (SIGINT: it commits a checkpoint) and
        # the cut run kept its marker
        client.succeed(f"journalctl -b -1 -u {job} -o cat | grep -q 'SIGINT to borg'")
        client.succeed(f"journalctl -b -1 -u {job} -o cat | grep -q 'run ended early'")
        a = archives("--consider-checkpoints")
        print(a)
        assert any(x.endswith(".checkpoint") for x in a), "no checkpoint archive"
        assert len(archives()) == 1, archives()

    with subtest("1b: a stop by hand: no failed unit, resumed from the checkpoint"):
        client.succeed("head -c 60M /dev/urandom > /data/b2")
        client.succeed(f"systemctl start --no-block {job}")
        wait_progress(25)
        client.succeed(f"systemctl stop {job}")
        client.fail(f"systemctl is-failed {job}")
        client.succeed(f"test -e {marker}")
        client.fail(f"journalctl -u {job} -o cat | grep 'No such file or directory'")
        rx = lambda: int(server.succeed("cat /sys/class/net/eth1/statistics/rx_bytes")) >> 20
        before = rx()
        wait_done()
        assert len(archives()) == 2, archives()
        # what was sent before the stop was not sent again
        assert rx() - before < 50, rx() - before

    with subtest("2: client loses power mid-run: resumed after boot, completes"):
        client.succeed("head -c 60M /dev/urandom > /data/c")
        client.succeed(f"systemctl start --no-block {job}")
        wait_progress(15)
        client.crash()
        client.start()
        client.wait_for_unit("multi-user.target")
        client.wait_until_succeeds("journalctl -b -u borgbackup-resume-remote -o cat | grep -q 'interrupted by a reboot'", timeout=120)
        wait_done()
        assert len(archives()) == 3, archives()

    with subtest("3: the target loses power mid-run: retried with backoff, completes"):
        client.succeed("head -c 60M /dev/urandom > /data/d")
        client.succeed(f"systemctl start --no-block {job}")
        wait_progress(15)
        server.crash()
        # the run notices the dead link (ssh keepalive, at most ~1 min) and
        # keeps its marker
        client.wait_until_succeeds(f"[ \"$(systemctl show -P ActiveState {job})\" != active ]", timeout=150)
        client.succeed(f"test -e {marker}")
        # at least one retry while the server is still down (fails fast)
        client.wait_until_succeeds("journalctl -b -u borgbackup-resume-remote -o cat | grep -q 'retry after 10s'", timeout=120)
        server.start()
        server.wait_for_unit("sshd.service")
        wait_done()
        assert len(archives()) == 4, archives()
        client.succeed("journalctl -b -u borgbackup-resume-remote -o cat | grep 'resume [0-9]/6' >&2")

    with subtest("4a: stale repo lock borg refuses to break: the sweep breaks it"):
        # a foreign host id: borg assumes the holder alive and waits for
        # ever; pid 1 is alive but no borg process of the repo user. The
        # sweep is held while borg alone is shown to stay stuck.
        server.succeed("systemctl stop borgbackup-lock-sweep.timer")
        server.succeed("mkdir ${repoPath}/lock.exclusive && touch ${repoPath}/lock.exclusive/elsewhere@1.1-0")
        server.succeed("echo '{\"exclusive\": [[\"elsewhere@1\", 1, 0]]}' > ${repoPath}/lock.roster")
        out = client.fail("timeout 60 borg-job-remote --lock-wait 3 list 2>&1")
        print(out)
        server.succeed("test -d ${repoPath}/lock.exclusive")
        server.succeed("systemctl start borgbackup-lock-sweep.timer")
        server.wait_until_succeeds("test ! -e ${repoPath}/lock.exclusive && test ! -e ${repoPath}/lock.roster", timeout=60)
        server.succeed("journalctl -u borgbackup-lock-sweep -o cat | grep -q 'breaking it'")
        client.succeed("borg-job-remote list")

    with subtest("4b: a live client's lock is never broken"):
        client.succeed("head -c 40M /dev/urandom > /data/e")
        client.succeed(f"systemctl start --no-block {job}")
        server.wait_until_succeeds("test -d ${repoPath}/lock.exclusive", timeout=60)
        broke = lambda: int(server.succeed("journalctl -u borgbackup-lock-sweep -o cat | grep -c 'breaking it' || true").strip())
        b0 = broke()
        for _ in range(3):
            server.succeed("systemctl start borgbackup-lock-sweep.service")
            server.succeed("test -d ${repoPath}/lock.exclusive")
            time.sleep(1)
        assert broke() == b0, "the sweep broke a live client's lock"
        wait_done()

    with subtest("4b2: a live borg outside the repo's cwd keeps its lock"):
        # e.g. `borg check --repair` by hand: not a borg serve in the repo
        # (cwd /), still a holder. As the repo user, so it leaves no
        # foreign-owned files in the repo.
        server.succeed("systemd-run --unit=holdlock --uid=borg --working-directory=/ -p PrivateTmp=yes -E BORG_BASE_DIR=/tmp ${pkgs.borgbackup}/bin/borg with-lock ${repoPath} ${pkgs.coreutils}/bin/sleep 60")
        server.wait_until_succeeds("ls ${repoPath}/lock.exclusive/ | grep -q .", timeout=60)
        b0 = broke()
        for _ in range(3):
            server.succeed("systemctl start borgbackup-lock-sweep.service")
            server.succeed("ls ${repoPath}/lock.exclusive/ | grep -q .")
            time.sleep(1)
        assert broke() == b0, "the sweep broke a live borg's lock"
        server.succeed("systemctl stop holdlock")
        server.wait_until_succeeds("test ! -e ${repoPath}/lock.exclusive", timeout=30)

    with subtest("4c: a stale client cache lock is removed at the start"):
        cache = client.succeed("ls -d /root/.cache/borg/*/ | head -1").strip()
        client.succeed(f"mkdir {cache}lock.exclusive && touch {cache}lock.exclusive/elsewhere@1.1-0")
        client.succeed(f"systemctl start {job}")
        wait_done()
        client.succeed(f"test ! -e {cache}lock.exclusive")
        client.succeed(f"journalctl -u {job} -o cat | grep -q 'removing stale cache lock'")

    with subtest("4d: a client cache a power cut damaged is dropped and rebuilt"):
        cache = client.succeed("ls -d /root/.cache/borg/*/ | head -1").strip()
        client.succeed(f": > {cache}config")
        client.succeed(f"systemctl start {job}")
        wait_done()
        client.succeed(f"journalctl -u {job} -o cat | grep -q 'dropping the client cache'")
        client.succeed(f"grep -q '^version = 1$' {cache}config")

    with subtest("5: no double runs, nothing without a marker, bounded"):
        inv = lambda: client.succeed(f"systemctl show -P InvocationID {job}").strip()
        before = inv()
        client.succeed("systemctl start borgbackup-resume-remote.service")
        assert inv() == before, "resumed without a marker"
        client.succeed("head -c 30M /dev/urandom > /data/f")
        client.succeed(f"systemctl start --no-block {job}")
        client.wait_until_succeeds(f"[ \"$(systemctl show -P ActiveState {job})\" = active ]")
        running = inv()
        m1 = client.succeed(f"cat {marker}")
        client.succeed("systemctl start borgbackup-resume-remote.service")
        assert inv() == running and client.succeed(f"cat {marker}") == m1, "a check during a run acted"
        wait_done()
        # the bound: a marker that used up its resumes is left to the next
        # calendar run
        now = int(client.succeed("date +%s"))
        client.succeed(f"printf 'since={now}\\nattempts=6\\nlast=0\\nboot=x\\n' > {marker}")
        before = inv()
        client.succeed("systemctl start borgbackup-resume-remote.service")
        assert inv() == before, "resumed past maxAttempts"
        client.succeed(f"grep -q '^gaveup=' {marker}")
        # and a calendar (or manual) start is a fresh run: count reset
        client.succeed(f"systemctl start {job}")
        wait_done()
  '';
}
