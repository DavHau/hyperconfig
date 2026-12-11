# Restart durability of the real gateway unit (hermes-agent-<user>.service)
# on hermes 1.0 (modules/core/patches/hermes-restart-durability-v1.patch,
# with this module's defaults: agent.restart_auto_continue,
# delegation.auto_resume, terminal.background_restart_safe). One agent
# chats over a fake ntfy server (./fake-ntfy.py, the upstream ntfy
# platform plugin) with a scripted model (./fake-llm.py):
#  (a) a background subagent running when the unit is restarted continues
#      in its own conversation (same child session) and its result reaches
#      the chat;
#  (b) a chat turn running at the restart continues by itself, once;
#  (c) a running background job survives the restart and its output is
#      delivered when it ends;
#  (d) after a SIGKILL mid-turn the turn continues and a follow-up message
#      is answered (upstream: the session waits for /discard).
# The unit's drain is shortened to 10 s (deployed: 90 s).
{ pkgs, self }:
let
  hlib = self.lib;
  user = "alice";
  uid = 1001;
  llmPort = 9999;
  ntfyPort = 9998;
  llmDir = "/var/lib/fake-llm";
  ntfyDir = "/var/lib/fake-ntfy";
  secret = "/run/hh-secrets/openai";
  hermesHome = "${hlib.stateDir user}/.hermes";
  unit = "hermes-agent-${user}.service";
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-restart-durability";

  # A container test (systemd-nspawn): unit restarts and user scopes, no
  # kernel of its own.
  containers.machine = {
    imports = [
      self.nixosModules.core
      ../container-pam.nix
    ];

    services.hyperhermes = {
      pythonPackages = _: [ ];
      initialModel = {
        provider = "custom";
        base_url = "http://127.0.0.1:${toString llmPort}/v1";
        default = "fake-model";
      };
      agents.${user} = {
        inherit uid;
        environment = {
          OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
          NTFY_TOPIC = "live";
          NTFY_SERVER_URL = "http://127.0.0.1:${toString ntfyPort}";
          NTFY_ALLOW_ALL_USERS = "true";
        };
        secretEnv.OPENAI_API_KEY = secret;
        settings = {
          plugins.enabled = [
            "ntfy-platform"
            "ntfy"
          ];
          agent.restart_drain_timeout = 10;
        };
      };
    };

    systemd.tmpfiles.rules = [
      "d /run/hh-secrets 0700 root root - -"
      "f ${secret} 0400 root root - fake-key"
    ];

    systemd.services.fake-llm = {
      wantedBy = [ "multi-user.target" ];
      before = [ unit ];
      environment.SMOKE = llmDir;
      serviceConfig = {
        StateDirectory = "fake-llm";
        ExecStart = "${pkgs.python3}/bin/python3 ${./fake-llm.py} ${toString llmPort}";
      };
    };
    systemd.services.fake-ntfy = {
      wantedBy = [ "multi-user.target" ];
      before = [ unit ];
      environment.LIVE = ntfyDir;
      serviceConfig = {
        StateDirectory = "fake-ntfy";
        ExecStart = "${pkgs.python3}/bin/python3 ${./fake-ntfy.py} ${toString ntfyPort}";
      };
    };

    environment.systemPackages = [
      pkgs.curl
      pkgs.sqlite
      pkgs.procps
    ];
  };

  testScript = ''
    import json

    unit = "${unit}"
    llm_log = "${llmDir}/llm.log"
    out_log = "${ntfyDir}/ntfy-out.log"
    db = "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "

    def subscribed():
        machine.wait_until_succeeds(
            "test \"$(curl -s -XPOST -d ''' http://127.0.0.1:${toString ntfyPort}/inject/none | grep -o '[0-9]\\+')\" -gt 0",
            timeout=240,
        )

    def inject(text):
        machine.succeed(f"curl -sf -XPOST --data-binary '{text}' http://127.0.0.1:${toString ntfyPort}/inject/live")

    def replies():
        out = machine.succeed(f"cat {out_log} 2>/dev/null || true")
        return [json.loads(l)["text"] for l in out.splitlines() if l.strip()]

    def wait_reply(needle, timeout=120):
        machine.wait_until_succeeds(f"grep -q '{needle}' {out_log}", timeout=timeout)

    def llm_count(needle):
        return int(machine.succeed(f"grep -c '{needle}' {llm_log} || true").strip() or 0)

    def bg_pid():
        return machine.succeed("pgrep -u ${user} -xf 'sleep 150'").split()[0]

    machine.wait_for_unit("fake-llm.service")
    machine.wait_for_unit("fake-ntfy.service")
    machine.wait_for_unit(unit)
    subscribed()
    inject("hello")
    wait_reply("pong: hello")

    with subtest("the gateway unit drains below its stop timeout"):
        props = machine.succeed(f"systemctl show -p TimeoutStopUSec {unit}")
        assert "TimeoutStopUSec=3min" in props, props
        print(machine.succeed("grep -A3 '^agent:' ${hermesHome}/config.yaml || true"))

    # Set up the three kinds of work, then restart once.
    inject("BG-JOB please")
    machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 150'", timeout=90)
    wait_reply("ok after tool")
    bg = bg_pid()
    print("bg job cgroup:", machine.succeed(f"cat /proc/{bg}/cgroup"))

    inject("DELEGATE-SLOW please")
    machine.wait_until_succeeds(f"grep -q CHILD-SLOW {llm_log}", timeout=120)
    machine.wait_until_succeeds(f"test $(grep -c . {out_log}) -ge 3", timeout=90)
    child_sessions = machine.succeed(db + "\"select id from sessions where source='subagent'\"").split()
    assert len(child_sessions) == 1, child_sessions
    stopped0 = llm_count("Your run was stopped")

    inject("TURN-SLOW please")
    machine.wait_until_succeeds("grep -q TURN-SLOW ${llmDir}/started.log", timeout=90)

    machine.succeed(f"systemctl restart {unit}")
    machine.succeed("touch ${llmDir}/release-turn")
    machine.wait_for_unit(unit)
    subscribed()

    with subtest("(c) the background job survives the restart"):
        machine.succeed(f"kill -0 {bg}")

    with subtest("(b) the interrupted turn continues by itself"):
        wait_reply("RESUMED-TURN", timeout=180)

    with subtest("(a) the subagent continues in its own conversation, result reaches the chat"):
        machine.succeed("touch ${llmDir}/release")
        machine.wait_until_succeeds(
            f"test $(grep -c 'Your run was stopped' {llm_log}) -gt {stopped0}", timeout=300)
        machine.wait_until_succeeds(f"grep -q 'child done' {llm_log}", timeout=120)
        after = machine.succeed(db + "\"select id from sessions where source='subagent'\"").split()
        assert after == child_sessions, (child_sessions, after)
        # The parent's turn on the completion notice (the scripted model
        # echoes it).
        wait_reply("ASYNC DELEGATION BATCH COMPLETE", timeout=180)
        machine.wait_until_succeeds(
            db + "\"select group_concat(state) from resumable_subagents\" | grep -qx completed", timeout=120)

    with subtest("(c) the background job's output is delivered"):
        wait_reply("saw BGOUT-42", timeout=240)

    with subtest("(b) the turn was continued exactly once"):
        assert llm_count("RESUMED-TURN") == 1, llm_count("RESUMED-TURN")

    with subtest("(d) SIGKILL mid-turn: continued, follow-up answered"):
        machine.succeed("rm -f ${llmDir}/release-turn")
        n0 = len(replies())
        inject("TURN-SLOW again")
        machine.wait_until_succeeds("test $(grep -c TURN-SLOW ${llmDir}/started.log) -ge 2", timeout=90)
        machine.succeed(f"systemctl kill -s KILL {unit}")
        machine.succeed("touch ${llmDir}/release-turn")
        machine.wait_until_succeeds(f"systemctl is-active {unit}", timeout=60)
        subscribed()
        machine.wait_until_succeeds(f"test $(grep -c RESUMED-TURN {out_log}) -ge 2", timeout=180)
        inject("hello again")
        wait_reply("pong: hello again", timeout=120)
        print("\n".join(r[:120] for r in replies()[n0:]))
        assert llm_count("RESUMED-TURN") == 2, llm_count("RESUMED-TURN")
  '';
}
