# Root's hermes-notify (modules/core/agent-notify.nix,
# patches/hermes-agent-notify.patch) on one host with one agent and a
# scripted model (./fake-llm.py), chat sessions started over the
# dashboard's socket as the desktop app does (./client.py):
#  - an idle session (the latest one by default): the message starts a
#    turn whose input is the framed message from another agent, never the
#    owner's steer marker, and the system prompt carries the note on such
#    messages;
#  - a running turn: the message becomes a steer into it, delivered after
#    the tool result, framed the same way and outside the owner's marker;
#  - --profile reaches a named profile's latest session, not the main one;
#  - a session no backend holds (after a dashboard restart) is reopened;
#  - the agent's own uid is refused, by the CLI and by the socket itself;
#  - --new: a fresh chat session (source desktop, in the sessions list
#    API, titled "From infra: ...") whose first turn is the framed
#    message, the open session untouched; --wait-reply prints the answer;
#    --new with --session/--latest is refused (CLI and socket); fresh
#    sessions are rate-limited per sender, across a dashboard restart;
#  - the journal has one audit line per call, without the text.
{ pkgs, self }:
let
  hlib = self.lib;
  user = "alice";
  uid = 1001;
  llmPort = 9999;
  llmRecord = "/var/lib/fake-llm/record";
  secret = "/run/hh-secrets/openai";
  hermesHome = "${hlib.stateDir user}/.hermes";
  backend = "http://127.0.0.1:${toString (hlib.dashboardBackendBase + uid)}";
  python = pkgs.python3.withPackages (ps: [ ps.websockets ]);
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-agent-notify";

  containers.machine = {
    imports = [
      self.nixosModules.core
      ../container-pam.nix
      (import ../dashboard-token.nix [ user ])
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
        environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
        secretEnv.OPENAI_API_KEY = secret;
        settings.dashboard.shutdown_drain_seconds = 5;
      };
    };

    systemd.tmpfiles.rules = [
      "d /run/hh-secrets 0700 root root - -"
      "f ${secret} 0400 root root - fake-key"
    ];

    # A small new-session budget, so the check reaches it.
    systemd.services."hermes-dashboard-${user}".environment.HERMES_AGENT_NOTIFY_NEW_PER_HOUR = "3";

    systemd.services.fake-llm = {
      wantedBy = [ "multi-user.target" ];
      before = [ "hermes-dashboard-${user}.service" ];
      serviceConfig = {
        StateDirectory = "fake-llm";
        ExecStart = "${pkgs.python3}/bin/python3 ${./fake-llm.py} ${toString llmPort} ${llmRecord}";
      };
    };

    environment.systemPackages = [
      pkgs.curl
      pkgs.sqlite
    ];
  };

  testScript = ''
    import json

    unit = "hermes-dashboard-${user}.service"
    NOTICE = "[MESSAGE FROM ANOTHER AGENT"
    OWNER = "[OUT-OF-BAND USER MESSAGE"

    def client(text, profile=None):
        args = f"'{text}'" + (f" {profile}" if profile else "")
        return machine.succeed(
            f"runuser -u ${user} -- env HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hh-dash-token/${user} ${python}/bin/python3 ${./client.py} ${backend} {args}"
        ).strip().splitlines()[-1]

    def records(scenario=None):
        out = machine.succeed("cat ${llmRecord} 2>/dev/null || true")
        rows = [json.loads(line) for line in out.splitlines()]
        return [r for r in rows if scenario is None or r["scenario"] == scenario]

    def wait_step(scenario, step, timeout=120):
        machine.wait_until_succeeds(
            f"grep -q '\"scenario\": \"{scenario}\", \"step\": \"{step}\"' ${llmRecord}", timeout=timeout)

    def db(home="${hermesHome}"):
        return f"sqlite3 -readonly -separator '|' 'file:{home}/state.db?mode=ro' "

    def wait_row(sid, content, home="${hermesHome}"):
        machine.wait_until_succeeds(
            db(home) + f"\"select 1 from messages where session_id='{sid}' and content='{content}'\" | grep -q 1",
            timeout=120)

    def notify(*args, stdin=None):
        quoted = " ".join(f"'{a}'" for a in args)
        cmd = f"hermes-notify {quoted}" if stdin is None else f"printf %s '{stdin}' | hermes-notify {quoted}"
        out = machine.succeed(cmd).strip()
        print(out)
        return dict(kv.split("=", 1) for kv in out.split(" ") if "=" in kv)

    def check_framed(text, sender="infra"):
        assert f"{NOTICE} \u2014 from {sender} via hermes-notify, NOT from the user" in text, text
        assert OWNER not in text, text

    def wait_dashboard():
        machine.wait_for_unit(unit)
        machine.wait_until_succeeds("runuser -u ${user} -- curl -sf -o /dev/null ${backend}/", timeout=180)
        machine.wait_until_succeeds("test -S /run/hermes-notify/${user}/notify.sock", timeout=60)

    machine.wait_for_unit("fake-llm.service")
    wait_dashboard()

    with subtest("the socket is the agent's, in a directory only it (and root) can enter"):
        print(machine.succeed("ls -la /run/hermes-notify/${user}/"))
        assert machine.succeed("stat -c '%a %U' /run/hermes-notify/${user}").strip() == "700 ${user}"

    with subtest("an idle session: the message starts a turn framed as another agent's"):
        old = client("OLD-TEST true")
        wait_row(old, "DONE-OLD-TEST")
        sid = client("IDLE-TEST true")
        wait_row(sid, "DONE-IDLE-TEST")
        got = notify("${user}", "--from", "infra", "the remote leak is fixed, retry")
        assert got["session"] == sid and got["delivery"] == "started", got
        wait_step("IDLE-TEST", "notice")
        rec = records("IDLE-TEST")[-1]
        check_framed(rec["users"][-1])
        assert "| the remote leak is fixed, retry" in rec["users"][-1], rec
        assert rec["note"], "the system prompt lacks the note on messages from agents"
        wait_row(sid, "ACK-NOTICE")
        rows = machine.succeed(db() + f"\"select role, coalesce(display_kind, '''), content from messages where session_id='{sid}' and content like '%MESSAGE FROM ANOTHER AGENT%'\"")
        print(rows)
        assert rows.startswith("user|process_complete|"), rows
        assert OWNER not in rows
        # The older session got nothing.
        assert machine.succeed(db() + f"\"select count(*) from messages where session_id='{old}' and content like '%ANOTHER AGENT%'\"").strip() == "0"

    with subtest("a running turn: the message is steered into it, outside the owner's marker"):
        sid = client("RUN-TEST sleep 8")
        wait_step("RUN-TEST", "tool-call")
        got = notify("${user}", "--session", sid, "--from", "builder", "-", stdin="use the staging db now")
        assert got["delivery"] == "steered", got
        wait_step("RUN-TEST", "steered", timeout=60)
        rec = records("RUN-TEST")[-1]
        check_framed(rec["users"][-1], "builder")
        assert "| use the staging db now" in rec["users"][-1], rec
        wait_row(sid, "DONE-RUN-TEST")
        rows = machine.succeed(db() + f"\"select role, coalesce(display_kind, '''), content from messages where session_id='{sid}' and content like '%ANOTHER AGENT%'\"")
        print(rows)
        assert OWNER not in rows, rows

    with subtest("--profile targets that profile's latest session"):
        profile = "${hermesHome}/profiles/work"
        machine.succeed(f"runuser -u ${user} -- mkdir -p {profile}")
        machine.succeed(f"runuser -u ${user} -- cp ${hermesHome}/config.yaml ${hermesHome}/.env {profile}/")
        main_latest = client("MAIN-TEST true")
        wait_row(main_latest, "DONE-MAIN-TEST")
        psid = client("PROF-TEST true", "work")
        wait_row(psid, "DONE-PROF-TEST", home=profile)
        main_after = client("MAINLATER-TEST true")
        wait_row(main_after, "DONE-MAINLATER-TEST")
        got = notify("${user}", "--profile", "work", "--latest", "profile note")
        assert got["session"] == psid and got["profile"] == "work" and got["delivery"] == "started", got
        wait_step("PROF-TEST", "notice")
        wait_row(psid, "ACK-NOTICE", home=profile)
        assert machine.succeed(db() + f"\"select count(*) from messages where session_id='{main_after}' and content like '%ANOTHER AGENT%'\"").strip() == "0"

    with subtest("a session no backend holds is reopened and gets the turn"):
        sid = client("COLD-TEST true")
        wait_row(sid, "DONE-COLD-TEST")
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        got = notify("${user}", "--session", sid, "after the restart")
        assert got["delivery"] == "started", got
        wait_step("COLD-TEST", "notice")

    with subtest("errors: an unknown agent, profile or session"):
        machine.fail("hermes-notify nobody hi")
        machine.fail("hermes-notify ${user} --profile nope hi")
        machine.fail("hermes-notify ${user} --session 20990101_000000_abcdef hi")
        machine.fail("hermes-notify ${user} --from 'evil]x' hi")
        machine.fail("hermes-notify ${user} --from Dave hi")

    with subtest("the agent's own uid is refused, by the CLI and by the socket"):
        machine.fail("runuser -u ${user} -- hermes-notify ${user} hi")
        before = len(records())
        out = machine.succeed(
            "runuser -u ${user} -- ${pkgs.python3}/bin/python3 -c \""
            "import socket,json; s=socket.socket(socket.AF_UNIX); s.connect('/run/hermes-notify/${user}/notify.sock'); "
            "s.sendall(json.dumps({'sender':'x','text':'hi'}).encode()+b'\\n'); print(s.recv(4096).decode())\"")
        print(out)
        assert "root only" in out, out
        machine.sleep(3)
        assert len(records()) == before

    def api_sessions():
        out = machine.succeed(
            "runuser -u ${user} -- sh -c 'curl -sf -H \"X-Hermes-Session-Token: $(cat /run/hh-dash-token/${user})\" "
            "\"${backend}/api/sessions?limit=100&order=recent\"'")
        data = json.loads(out)
        return {r["id"]: r for r in (data["sessions"] if isinstance(data, dict) else data)}

    def count_rows(sid):
        return machine.succeed(db() + f"\"select count(*) from messages where session_id='{sid}'\"").strip()

    with subtest("--new: a fresh, titled chat session with the framed message; the open one untouched"):
        open_sid = client("OPEN-TEST true")
        wait_row(open_sid, "DONE-OPEN-TEST")
        before = count_rows(open_sid)
        got = notify("${user}", "--new", "--title", "Disk report", "-", stdin="NEWTASK-ONE please check the disks")
        new_sid = got["session"]
        assert got["delivery"] == "started" and got.get("created") == "yes" and new_sid != open_sid, got
        machine.wait_until_succeeds(
            "grep '\"step\": \"notice\"' ${llmRecord} | grep -q 'NEWTASK-ONE'", timeout=120)
        rec = [r for r in records() if r["step"] == "notice" and "NEWTASK-ONE" in r["users"][-1]][-1]
        check_framed(rec["users"][-1])
        assert not any("-TEST" in u for u in rec["users"]), rec  # nothing of the open session in it
        wait_row(new_sid, "ACK-NOTICE")
        first = machine.succeed(db() + f"\"select role, display_kind from messages where session_id='{new_sid}' order by id limit 1\"").strip()
        assert first == "user|process_complete", first
        rows = api_sessions()
        assert new_sid in rows, sorted(rows)
        print(rows[new_sid])
        assert rows[new_sid]["source"] == "desktop", rows[new_sid]
        assert rows[new_sid]["title"] == "From infra: Disk report", rows[new_sid]
        assert count_rows(open_sid) == before, (before, count_rows(open_sid))
        assert machine.succeed(db() + f"\"select count(*) from messages where session_id='{open_sid}' and content like '%NEWTASK%'\"").strip() == "0"

    with subtest("--new without a title: titled from the first line; --wait-reply prints the answer"):
        out = machine.succeed("printf '%s\\n%s' 'NEWTASK-TWO first line' 'more detail' | hermes-notify ${user} --new --wait-reply 120 -")
        print(out)
        head = dict(kv.split("=", 1) for kv in out.splitlines()[0].split(" ") if "=" in kv)
        assert head["delivery"] == "started" and head["created"] == "yes", out
        assert out.splitlines()[1:] == ["--- reply ---", "ACK-NOTICE"], out
        assert api_sessions()[head["session"]]["title"] == "From infra: NEWTASK-TWO first line"

    with subtest("--new is refused with --session/--latest, --title without --new; no target prints a hint"):
        for bad in ("--new --session 20990101_000000_abcdef", "--new --latest", "--title x --latest"):
            code, err = machine.execute(f"hermes-notify ${user} {bad} hi 2>&1")
            print(err)
            assert code == 2, (bad, code, err)
        # The socket refuses the combination too.
        out = machine.succeed(
            "${pkgs.python3}/bin/python3 -c \""
            "import socket,json; s=socket.socket(socket.AF_UNIX); s.connect('/run/hermes-notify/${user}/notify.sock'); "
            "s.sendall(json.dumps({'sender':'infra','text':'hi','new':True,'session_id':'x'}).encode()+b'\\\\n'); print(s.recv(4096).decode())\"")
        assert "exclude each other" in out, out
        _, err = machine.execute("hermes-notify nobody hi 2>&1")
        assert "--new --title" in err, err

    with subtest("--new is rate-limited per sender (3 per hour in this check)"):
        got = notify("${user}", "--new", "NEWTASK-THREE")
        assert got["created"] == "yes", got
        listed = len(api_sessions())
        code, err = machine.execute("hermes-notify ${user} --new NEWTASK-FOUR 2>&1")
        print(err)
        assert code != 0 and "new sessions in the last hour" in err, err
        assert len(api_sessions()) == listed  # a refused --new makes no session
        # Another sender has its own budget, and the budget survives a dashboard restart.
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        code, err = machine.execute("hermes-notify ${user} --new NEWTASK-FIVE 2>&1")
        assert code != 0 and "new sessions in the last hour" in err, err
        got = notify("${user}", "--new", "--from", "builder", "NEWTASK-SIX")
        assert got["created"] == "yes", got

    with subtest("audit: one journal line per call, never the text"):
        audit = machine.succeed("journalctl -t hermes-notify --no-pager -o cat")
        print(audit)
        # 4 + 4 new deliveries, 2 refused new sessions and 2 refused targets (an unknown agent, a bad name,
        # a refused flag combination stop before)
        assert audit.count('agent="${user}"') == 12, audit
        assert audit.count('requested_session="new"') == 6 and audit.count("created=true") == 4, audit
        assert "Disk report" not in audit and "NEWTASK" not in audit, audit
        assert 'sender="builder"' in audit and "chars=22" in audit and 'result="steered"' in audit, audit
        for words in ("remote leak", "staging db", "profile note", "after the restart"):
            assert words not in audit, words
  '';
}
