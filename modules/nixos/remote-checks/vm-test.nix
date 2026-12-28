# VM test of ./default.nix (check remote-checks-vm), what ./test.nix can't
# show: real sshd with the forced command, the real nix as an unprivileged
# user inside the service's sandboxing, a power cut in the middle of a
# build, and the cleanup of dead build directories at boot, only then.
{ pkgs }:
let
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  client = (import ./package.nix { inherit pkgs; }).client;
  # no inputs, so it evaluates offline
  flake = pkgs.writeText "flake.nix" ''
    {
      outputs = _: let
        run = name: script: derivation { inherit name; system = "x86_64-linux"; builder = "/bin/sh"; args = [ "-c" script ]; };
      in {
        nixosConfigurations.x.config.system.build.toplevel.drvPath = "evaluated-x";
        checks.x86_64-linux.good = run "good" "echo built > $out";
        checks.x86_64-linux.bad = run "bad" "exit 1";
        checks.x86_64-linux.big = run "big" "i=0; while [ $i -lt 300000 ]; do i=$((i+1)); echo 0123456789012345678901234567890123456789012345678901234567890123456789; done > f; i=0; while [ $i -lt 3000000 ]; do i=$((i+1)); done; echo built > $out";
        checks.x86_64-linux.slow = run "slow" "i=0; while [ $i -lt 3000000 ]; do i=$((i+1)); done; echo built > $out";
      };
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = "remote-checks-vm";
  nodes.machine = {
    imports = [ ./default.nix ];
    services.openssh.enable = true;
    services.openssh.authorizedKeysInHomedir = false;
    hyper.remoteChecks = {
      enable = true;
      keyFile = builtins.toFile "key.pub" keys.snakeOilEd25519PublicKey;
      keepMemoryGiB = 0;
      keepDiskGiB = 0;
      stopDiskGiB = 0;
      protect = [ "sshd.service" ];
    };
    # the VM is small: no room is reserved per item
    systemd.services.remote-checks.environment = {
      EVAL_MEM_GIB = "0";
      EVAL_DISK_GIB = "0";
      BUILD_MEM_GIB = "0";
      BUILD_DISK_GIB = "0";
      EVALS_DISK_GIB = "0";
    };
    systemd.services.remote-checks-usage.environment.USAGE_SECONDS = "0.5";
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    nix.settings.substituters = pkgs.lib.mkForce [ ];
    virtualisation.writableStore = true;
    virtualisation.writableStoreUseTmpfs = false;
    virtualisation.memorySize = 2048;
    environment.systemPackages = [
      client
      pkgs.git
    ];
  };
  testScript = ''
    machine.wait_for_unit("remote-checks.service")
    machine.wait_for_unit("sshd.service")
    machine.succeed(
        "install -Dm600 ${keys.snakeOilEd25519PrivateKey} /root/.ssh/id_ed25519",
        "printf 'Host *\\n  StrictHostKeyChecking no\\n' > /root/.ssh/config",
        "git init -q /root/src && cp ${flake} /root/src/flake.nix && cd /root/src && git add . && git -c user.name=t -c user.email=t@t commit -qm one",
    )
    rev = machine.succeed("git -C /root/src rev-parse HEAD").strip()
    run = f"REMOTE_CHECK_HOST=localhost REMOTE_CHECK_REPO=/root/src REMOTE_POLL=1 remote-check /root/%s.log {rev} %s"

    with subtest("evaluates and builds as its own user"):
        machine.succeed(run % ("a", "eval:x good") + " || { cat /root/a.log >&2; journalctl -u remote-checks >&2; false; }")
        text = machine.succeed("cat /root/a.log")
        assert "on localhost, job" in text and "evaluated-x" in text and "good rc=0" in text and text.endswith("exit=0\n"), text
        machine.fail(run % ("b", "bad"))
        assert "bad rc=1" in machine.succeed("cat /root/b.log")

    with subtest("what a build has on disk is measured, by a service that is not root"):
        machine.succeed("systemd-run --unit=big -E HOME=/root -E PATH=/run/current-system/sw/bin sh -c '" + run % ("big", "big") + "'")
        machine.wait_until_succeeds("grep -E '\"[0-9]+\": 0[.]0[12]' /run/remote-checks-usage/usage.json", timeout=120)
        machine.succeed("systemctl show remote-checks-usage -p MainPID --value | xargs -I{} stat -c %u /proc/{} | grep -vx 0")
        machine.wait_until_succeeds("tail -n1 /root/big.log | grep -x exit=0", timeout=240)
        machine.succeed("grep big /var/lib/remote-checks/peaks.json")

    with subtest("it can read what a protected service feels"):
        machine.succeed("ssh -n remote-checks@localhost ping | grep 'protected=1 felt='")
        pid = machine.succeed("systemctl show remote-checks -p MainPID --value").strip()
        machine.succeed(f"nsenter -t {pid} -m -S $(id -u remote-checks) grep avg60 /sys/fs/cgroup/system.slice/sshd.service/io.pressure")

    with subtest("the key opens nothing else"):
        for c in ["id", "cat /etc/shadow", "git-upload-pack 'repo.git'"]:
            code, out = machine.execute(f'ssh remote-checks@localhost "{c}" 2>&1')
            assert code == 2 and "remote-checks: commands" in out, (c, code, out)
        code, out = machine.execute("timeout 20 ssh -tt remote-checks@localhost 2>&1 </dev/null")
        assert "PTY allocation request failed" in out, out
        code, out = machine.execute("timeout 20 ssh -n remote-checks@localhost 2>&1")
        assert code == 2 and "remote-checks: commands" in out, (code, out)

    with subtest("a service that does not come back is a failed unit"):
        machine.succeed("systemctl start remote-checks-alive.service", "systemctl is-active remote-checks-alive.timer")
        machine.succeed("systemctl stop remote-checks.service", "touch -d '20 minutes ago' /var/lib/remote-checks/alive")
        # (the VM is up for less than the limit)
        machine.succeed("systemctl start remote-checks-alive.service")
        machine.succeed("mkdir -p /run/systemd/system/remote-checks-alive.service.d && printf '[Service]\\nEnvironment=SILENT_SECONDS=5\\n' > /run/systemd/system/remote-checks-alive.service.d/t.conf && systemctl daemon-reload")
        machine.fail("systemctl start remote-checks-alive.service")
        machine.succeed("systemctl is-failed remote-checks-alive.service", "journalctl -u remote-checks-alive | grep 'has not worked for'")
        machine.succeed("systemctl start remote-checks.service")
        machine.wait_until_succeeds("systemctl start remote-checks-alive.service", timeout=60)

    with subtest("a power cut: the job goes on by itself, dead build directories go"):
        machine.succeed("mkdir -p /nix/var/nix/builds/nix-1-1 && touch /nix/var/nix/builds/nix-1-1/disk")
        machine.succeed("systemd-tmpfiles --create --remove; test -e /nix/var/nix/builds/nix-1-1/disk")
        machine.succeed("systemd-run --unit=caller -E HOME=/root -E PATH=/run/current-system/sw/bin sh -c '" + run % ("c", "slow") + "'")
        job = machine.wait_until_succeeds("sed -n 's/^on localhost, job //p' /root/c.log | grep .", timeout=60).strip()
        machine.wait_until_succeeds(f"ssh -n remote-checks@localhost status {job} 0123456789ab | grep 'running slow'", timeout=60)
        machine.succeed("sync")
        machine.crash()
        machine.wait_for_unit("remote-checks.service")
        machine.wait_for_unit("sshd.service")
        machine.fail("test -e /nix/var/nix/builds/nix-1-1")
        machine.wait_until_succeeds(f"ssh -n remote-checks@localhost status {job} 0123456789ab | grep -x exit=0", timeout=240)
        assert "goes on by itself (2 of 3 tries)" in machine.succeed(f"ssh -n remote-checks@localhost log {job}")
  '';
}
