# services.hyperhermes.stt end to end in a container (no VM): the shared
# server answers over its socket; an agent's own hermes, through the
# built-in `openai` STT provider its managed config points at the server,
# transcribes English, German and Thai voice notes (synthetic, ./*.ogg:
# vit's local TTS, Opus like a Telegram voice note) with the language
# detected among en/de/th, roughly right (WER/CER bounds in ./stt-check.py);
# another agent may use it too; an hour of compressed silence and one
# huge low-rate PCM frame are refused while decoding without the server
# dying; a uid that is no agent gets a reset; the
# server itself has no network; idle, it exits (status 0) and the socket
# starts it again for the next request.
{ pkgs, self }:
let
  port = 8660;
  # An hour of silence as 6 kbit/s Opus (~1.3 MB): would decode to ~230 MB
  # of samples; the server must refuse it while decoding.
  longClip = pkgs.runCommand "long.ogg" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    ffmpeg -loglevel error -f lavfi -i anullsrc=r=16000:cl=mono -t 3600 -c:a libopus -b:a 6k $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-stt";

  containers.machine = {
    imports = [
      self.nixosModules.core
      self.nixosModules.stt
      ../container-pam.nix
    ];
    services.hyperhermes = {
      pythonPackages = _: [ ];
      agents.alice.uid = 1001;
      agents.bob.uid = 1002;
      stt = {
        enable = true;
        inherit port;
        threads = 4;
        # Long enough for the subtests' gaps, short for the idle subtest.
        idleExit = 60;
      };
    };
    users.users.eve = {
      isNormalUser = true;
      uid = 1003;
    };
    environment.systemPackages = [ pkgs.curl ];
  };

  testScript =
    { containers, ... }:
    let
      venv = containers.machine.services.hyperhermes.package.hermesVenv;
      # ./crafted-frame.py with the server's own PyAV.
      craftedClip = pkgs.runCommand "crafted.mkv" { } "${venv}/bin/python3 ${./crafted-frame.py} $out";
    in
    ''
      import json

      machine.wait_for_unit("hermes-firewall.service")
      machine.wait_for_unit("hermes-stt.socket")
      machine.wait_for_unit("hermes-agent-alice.service")

      def post(user, clip):
          return (f"runuser -u {user} -- curl -sS --max-time 300 -F file=@${./.}/{clip}.ogg -F model=x"
                  " http://127.0.0.1:${toString port}/v1/audio/transcriptions")

      with subtest("the agent's config points hermes at the server"):
          cfg = machine.succeed("cat /var/lib/hermes/alice/state/.hermes/config.yaml")
          assert "base_url: http://127.0.0.1:${toString port}/v1" in cfg, cfg
          assert "provider: openai" in cfg, cfg

      with subtest("the agent's own hermes transcribes en, de and th"):
          out = machine.succeed(
              "cd /tmp && runuser -u alice -- env HOME=/home/alice"
              " HERMES_HOME=/var/lib/hermes/alice/state/.hermes"
              " ${venv}/bin/python3 ${./stt-check.py} ${./.}"
          )
          print(out)

      with subtest("another agent may use it"):
          r = json.loads(machine.succeed(post("bob", "de")))
          assert r["language"] == "de", r

      with subtest("audio over maxSeconds is refused while decoding, the server stays up"):
          pid = machine.succeed("systemctl show -p MainPID --value hermes-stt").strip()
          code = machine.succeed(
              "runuser -u alice -- curl -sS -o /dev/null -w '%{http_code}' --max-time 120"
              " -F file=@${longClip} -F model=x http://127.0.0.1:${toString port}/v1/audio/transcriptions"
          )
          assert code == "413", code
          # One huge low-rate frame: refused from its input length.
          code = machine.succeed(
              "runuser -u alice -- curl -sS -o /dev/null -w '%{http_code}' --max-time 120"
              " -F file=@${craftedClip} -F model=x http://127.0.0.1:${toString port}/v1/audio/transcriptions"
          )
          assert code == "413", code
          assert machine.succeed("systemctl show -p MainPID --value hermes-stt").strip() == pid

      with subtest("a container outside the voice-note formats is refused"):
          machine.succeed("head -c 4096 /dev/urandom > /tmp/junk.bin && chmod 644 /tmp/junk.bin")
          code = machine.succeed(
              "runuser -u alice -- curl -sS -o /dev/null -w '%{http_code}' --max-time 60"
              " -F file=@/tmp/junk.bin -F model=x http://127.0.0.1:${toString port}/v1/audio/transcriptions"
          )
          assert code == "400", code

      with subtest("a uid that is no agent gets a reset"):
          machine.fail(post("eve", "en"))

      with subtest("the server has no network of its own"):
          machine.succeed("runuser -u alice -- curl -sS --max-time 120 http://127.0.0.1:${toString port}/health")
          assert machine.succeed("systemctl show -p PrivateNetwork --value hermes-stt").strip() == "yes"
          pid = machine.succeed("systemctl show -p MainPID --value hermes-stt").strip()
          up = machine.succeed(f"nsenter -t {pid} -n ip -o link show up").strip().splitlines()
          assert len(up) == 1 and " lo:" in up[0], up
          # Not even the host's loopback (its own namespace's lo is empty).
          machine.fail(f"nsenter -t {pid} -n curl -sS --max-time 5 http://127.0.0.1:${toString port}/health")

      with subtest("logs carry no transcript"):
          journal = machine.succeed("journalctl -u hermes-stt --no-pager")
          assert "plumber" not in journal and "Zahnarzt" not in journal, journal
      with subtest("idle, the server exits; the next request starts it again"):
          before = machine.succeed("systemctl show -p InvocationID --value hermes-stt").strip()
          machine.wait_until_fails("systemctl is-active --quiet hermes-stt.service", timeout=240)
          assert machine.succeed("systemctl show -p Result --value hermes-stt").strip() == "success"
          assert "exiting until the next request" in machine.succeed("journalctl -u hermes-stt --no-pager")
          machine.succeed("systemctl is-active --quiet hermes-stt.socket")
          r = json.loads(machine.succeed(post("bob", "de")))
          assert r["language"] == "de", r
          machine.succeed("systemctl is-active --quiet hermes-stt.service")
          assert machine.succeed("systemctl show -p InvocationID --value hermes-stt").strip() != before
          assert machine.succeed("systemctl show -p NRestarts --value hermes-stt").strip() == "0"
    '';
}
