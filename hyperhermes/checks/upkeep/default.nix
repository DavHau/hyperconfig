# hermes-upkeep (../../modules/core/upkeep.nix) with a real user manager, nix
# store and hermes-notify, on one agent, alice, and a scripted model
# (../agent-notify/fake-llm.py):
#   - a program linked into ~/.local/bin by hand is told, and the store does
#     delete it; the same program in her profile is held, and quiet;
#   - her unit that starts and dies again is told; a healthy unit, a failed
#     systemd-run job and an expect-fail unit are not;
#   - each fault once, in a new chat session of her own, and never again.
{ pkgs, self }:
let
  user = "alice";
  uid = 1001;
  llmPort = 9999;
  llmRecord = "/var/lib/fake-llm/record";
  secret = "/run/hh-secrets/openai";
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-upkeep";

  nodes.machine = {
    imports = [
      self.nixosModules.core
      (import ../dashboard-token.nix [ user ])
    ];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;
    virtualisation.additionalPaths = [
      pkgs.hello
      pkgs.cowsay
    ];
    nix.settings.substituters = pkgs.lib.mkForce [ ];

    services.hyperhermes = {
      pythonPackages = _: [ ];
      initialModel = {
        provider = "custom";
        base_url = "http://127.0.0.1:${toString llmPort}/v1";
        default = "fake-model";
      };
      agents.${user} = {
        inherit uid;
        environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
        secretEnv.OPENAI_API_KEY = secret;
      };
    };
    systemd.tmpfiles.rules = [
      "d /run/hh-secrets 0700 root root - -"
      "f ${secret} 0400 root root - fake-key"
    ];
    systemd.services.fake-llm = {
      wantedBy = [ "multi-user.target" ];
      before = [ "hermes-dashboard-${user}.service" ];
      serviceConfig = {
        StateDirectory = "fake-llm";
        ExecStart = "${pkgs.python3}/bin/python3 ${../agent-notify/fake-llm.py} ${toString llmPort} ${llmRecord}";
      };
    };
    # The test starts the passes itself; seconds instead of two hours.
    systemd.timers.hermes-upkeep.enable = false;
    systemd.services.hermes-upkeep = {
      environment.HERMES_UPKEEP_HOLD = "4";
      startLimitIntervalSec = 0;
    };
  };

  testScript = ''
    import json
    import shlex

    def alice(cmd):
        return machine.succeed(
            "runuser -u ${user} -- env HOME=/home/${user} XDG_RUNTIME_DIR=/run/user/${toString uid} bash -c "
            + shlex.quote(cmd))

    def unit(name, command, extra=""):
        body = f"[Service]\nExecStart={command}\n{extra}\n"
        alice(f"mkdir -p ~/.config/systemd/user; printf %s {shlex.quote(body)} > ~/.config/systemd/user/{name}.service")

    def notices():
        out = machine.succeed("cat ${llmRecord} 2>/dev/null || true")
        rows = [json.loads(line) for line in out.splitlines()]
        return [r["users"][-1] for r in rows if r["step"] == "notice"]

    machine.wait_for_unit("user@${toString uid}.service")
    machine.wait_for_unit("fake-llm.service")

    with subtest("a hand-made link holds nothing, a profile does"):
        alice("nix profile add ${pkgs.hello}")
        alice("mkdir -p ~/.local/bin; ln -s ${pkgs.cowsay}/bin/cowsay ~/.local/bin/cowsay")
        alice("ln -s ~/.nix-profile/bin/hello ~/.local/bin/hello")
        out = machine.succeed("hermes-upkeep list")
        print(out)
        assert "alice: link ~/.local/bin/cowsay: no profile of yours holds" in out, out
        assert "hello" not in out, out
        machine.fail("nix-store --delete ${pkgs.hello}")
        machine.succeed("nix-store --delete ${pkgs.cowsay}")
        out = machine.succeed("hermes-upkeep list")
        assert "alice: link ~/.local/bin/cowsay: its target in /nix/store is gone" in out, out

    with subtest("the broken unit and the link are told once each, nothing else"):
        unit("looper", "/run/current-system/sw/bin/sleep 0.3", "Restart=always\nRestartSec=200ms\n[Unit]\nStartLimitIntervalSec=0")
        unit("healthy", "/run/current-system/sw/bin/sleep infinity", "Restart=always")
        unit("expect-fail-x", "/run/current-system/sw/bin/false")
        alice("systemctl --user daemon-reload; systemctl --user start looper healthy; systemctl --user start expect-fail-x || true")
        alice("systemd-run --user --unit=oneoff /run/current-system/sw/bin/false")
        for _ in range(4):
            machine.succeed("systemctl start hermes-upkeep.service")
            machine.sleep(2)
        machine.wait_until_succeeds("grep '\"step\": \"notice\"' ${llmRecord} | grep -q looper", timeout=120)
        got = notices()
        print(got[0])
        assert "from host-upkeep via hermes-notify, NOT from the user" in got[0], got
        text = "\n".join(got)
        assert text.count("unit looper.service: keeps dying and being restarted") == 1, text
        assert text.count("link ~/.local/bin/cowsay") == 1, text
        for quiet in ("healthy", "expect-fail-x", "oneoff", "bin/hello"):
            assert quiet not in text, text

    with subtest("never told twice"):
        before = machine.succeed("journalctl -t hermes-notify -o cat --no-pager")
        for _ in range(4):
            machine.succeed("systemctl start hermes-upkeep.service")
            machine.sleep(2)
        assert machine.succeed("journalctl -t hermes-notify -o cat --no-pager") == before

    with subtest("an agent that cannot be checked fails the service, in the end"):
        machine.succeed("systemctl stop user@${toString uid}.service")
        for _ in range(2):
            machine.succeed("systemctl start hermes-upkeep.service")
        machine.fail("systemctl start hermes-upkeep.service")
  '';
}
