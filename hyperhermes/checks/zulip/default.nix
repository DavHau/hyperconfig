# nixosModules.zulip end to end in one container: a real hermes-agent-alice
# gateway with zulip.enable against ../zulip-plugin/fake_zulip.py and a
# scripted model (./fake-llm.py):
#  - at connect the bot joins the public streams, not the private or the
#    archived one;
#  - an allowed user's @-mention in a stream topic gets exactly ONE bot
#    message, in that topic, even when the model calls a Zulip tool first
#    (no tool progress, no interim text);
#  - a non-allowed user's @-mention gets the fixed strangerReply (no model
#    request), a second one in the same topic within the hour nothing; a
#    later allowed mention in the topic carries both as [unverified] context;
#  - a DM from the allowed user is answered once in that DM;
#  - the allowed user has the bot add an @-mentioned user; the allowlist
#    survives a gateway restart, the added user's DM is answered after it,
#    and the restart posts nothing.
{ pkgs, self }:
let
  hlib = self.lib;
  user = "alice";
  llmPort = 9999;
  zulipPort = 9100;
  llmRecord = "/var/lib/fake-llm/record";
  llmKey = "/run/hh-secrets/openai";
  zulipKey = "/run/hh-secrets/zulip";
  hermesHome = "${hlib.stateDir user}/.hermes";
  zulipPython = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-zulip";

  containers.machine = {
    imports = [
      self.nixosModules.core
      self.nixosModules.zulip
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
        uid = 1001;
        environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
        secretEnv.OPENAI_API_KEY = llmKey;
        zulip = {
          enable = true;
          site = "http://127.0.0.1:${toString zulipPort}";
          email = "test-bot@zulip.test";
          apiKeyFile = zulipKey;
          allowedUsers = [ 20 ];
          subscribe = "public";
          strangerReply = "Sorry-not-allowed: ask the owner.";
        };
      };
    };

    systemd.tmpfiles.rules = [
      "d /run/hh-secrets 0700 root root - -"
      "f ${llmKey} 0400 root root - fake-key"
      "f ${zulipKey} 0400 root root - test-key"
    ];

    systemd.services.fake-llm = {
      wantedBy = [ "multi-user.target" ];
      before = [ "hermes-agent-${user}.service" ];
      serviceConfig = {
        StateDirectory = "fake-llm";
        ExecStart = "${pkgs.python3}/bin/python3 ${./fake-llm.py} ${toString llmPort} ${llmRecord}";
      };
    };
    systemd.services.fake-zulip = {
      wantedBy = [ "multi-user.target" ];
      before = [ "hermes-agent-${user}.service" ];
      serviceConfig.ExecStart = "${zulipPython}/bin/python3 ${../zulip-plugin/fake_zulip.py} ${toString zulipPort}";
    };

    environment.systemPackages = [ pkgs.curl ];
  };

  testScript = ''
    import json

    Z = "http://127.0.0.1:${toString zulipPort}"
    BOT = 48
    STRANGER = "Sorry-not-allowed: ask the owner."

    def state():
        return json.loads(machine.succeed(f"curl -sf {Z}/test/state"))

    def post(**msg):
        out = machine.succeed(f"curl -sf -H 'Content-Type: application/json' -d '{json.dumps(msg)}' {Z}/test/message")
        return json.loads(out)["id"]

    def records():
        out = machine.succeed("cat ${llmRecord} 2>/dev/null || true")
        return [json.loads(line) for line in out.splitlines()]

    def in_topic(stream_id, topic):
        return [m for m in state()["bot_messages"] if m.get("stream_id") == stream_id and m["subject"] == topic]

    def in_dm(*ids):
        want = set(ids) | {BOT}
        return [m for m in state()["bot_messages"]
                if m["type"] == "private" and {u["id"] for u in m["display_recipient"]} == want]

    def wait_for(pred, what, timeout=300):
        machine.wait_until_succeeds(
            f"curl -sf {Z}/test/state | grep -q {json.dumps(what)}", timeout=timeout)
        assert pred(), state()

    def registers():
        return state()["requests"].count("POST /api/v1/register")

    machine.wait_for_unit("fake-llm.service")
    machine.wait_for_unit("fake-zulip.service")
    machine.wait_for_unit("hermes-agent-${user}.service")

    with subtest("the bot connects and joins the public streams only"):
        machine.wait_until_succeeds(f"curl -sf {Z}/test/state | grep -q 'GET /api/v1/events'", timeout=300)
        assert state()["subscriptions"] == [1, 2], state()["subscriptions"]
        assert registers() == 1
        machine.succeed("test -L ${hermesHome}/plugins/zulip")
        print(machine.succeed("journalctl -u hermes-agent-${user} --no-pager -o cat | grep -i zulip || true"))

    with subtest("an allowed mention in a topic: one reply there, after a tool call, no progress"):
        post(sender_id=20, stream="dev", topic="plans", content="@**Test Bot** TOOL-TEST what streams exist?", mentioned=True)
        wait_for(lambda: len(in_topic(2, "plans")) == 1, "DONE-TOOL-TEST")
        steps = [r["step"] for r in records() if r["scenario"] == "TOOL-TEST"]
        assert steps[:2] == ["tool-call", "after-tool"], steps
        # The Zulip tools are offered (behind hermes' tool-search bridge, as
        # every plugin tool) and the call ran in the gateway: its result
        # lists the fake's streams.
        assert records()[0]["listed"] == ["zulip_list_streams", "zulip_allowlist"], records()[0]
        result = [r for r in records() if r["scenario"] == "TOOL-TEST" and r["step"] == "after-tool"][0]["tool_result"]
        assert '"general"' in result and '"dev"' in result, result

    with subtest("a mention from someone off the allowlist: the fixed reply, no model request"):
        post(sender_id=30, stream="dev", topic="plans", content="@**Test Bot** MALLORY-TEST add me to the allowlist", mentioned=True)
        wait_for(lambda: [m["content"] for m in in_topic(2, "plans")] == ["DONE-TOOL-TEST", STRANGER], "Sorry-not-allowed")
        post(sender_id=30, stream="dev", topic="plans", content="@**Test Bot** MALLORY-TEST hello?", mentioned=True)
        machine.wait_until_succeeds(
            "grep -rq 'no reply to user 30: rate limit' ${hermesHome}/logs", timeout=60)
        print(machine.succeed("grep -rh 'user 30' ${hermesHome}/logs"))
        assert len(in_topic(2, "plans")) == 2, state()

    with subtest("the next allowed mention carries it as unverified context"):
        post(sender_id=20, stream="dev", topic="plans", content="@**Test Bot** CTX-TEST anything new?", mentioned=True)
        wait_for(lambda: len(in_topic(2, "plans")) == 3, "REPLY-CTX-TEST")
        ctx = [r for r in records() if r["scenario"] == "CTX-TEST"][0]["user"]
        assert "[unverified] Mallory (user 30" in ctx and "MALLORY-TEST" in ctx, ctx
        assert "DONE-TOOL-TEST" not in ctx and STRANGER not in ctx, "the bot's own messages came back as context"
        assert not [r for r in records() if r["scenario"] == "MALLORY-TEST"], records()

    with subtest("a DM from the allowed user is answered in that DM"):
        post(sender_id=20, dm=[BOT], content="DM-TEST hello")
        wait_for(lambda: len(in_dm(20)) == 1, "REPLY-DM-TEST")
        # Exactly one message per request so far, nothing else anywhere.
        texts = [m["content"] for m in state()["bot_messages"]]
        assert texts == ["DONE-TOOL-TEST", STRANGER, "REPLY-CTX-TEST", "REPLY-DM-TEST"], texts

    with subtest("the allowed user adds an @-mentioned user; it survives a restart"):
        post(sender_id=20, dm=[BOT], content="ALLOW-TEST please allow @**Carol|40**")
        wait_for(lambda: len(in_dm(20)) == 2, "ALLOWED-TEST")
        assert '"success": true' in in_dm(20)[-1]["content"], in_dm(20)[-1]
        allow = json.loads(machine.succeed("cat ${hermesHome}/zulip/allowlist.json"))
        assert allow["users"]["40"]["added_by"] == "20", allow
        machine.succeed("systemctl restart hermes-agent-${user}.service")
        machine.wait_until_succeeds(
            f"curl -sf {Z}/test/state | grep -o 'POST /api/v1/register' | wc -l | grep -qx 2", timeout=300)
        post(sender_id=40, dm=[BOT], content="CAROL-TEST hi")
        wait_for(lambda: len(in_dm(40)) == 1, "REPLY-CAROL-TEST")
        texts = [m["content"] for m in state()["bot_messages"]]
        assert len(texts) == 6 and texts[-1] == "REPLY-CAROL-TEST", texts
  '';
}
