# A dashboard restart does not lose the chat turn it interrupts
# (modules/core/patches/hermes-dashboard-resume-after-restart.patch), on
# one host with one agent and a scripted model (./fake-llm.py): a turn is
# started over the dashboard's chat socket (./client.py) and the client
# leaves, as a closed browser tab does.
#  - drain: a restart while the turn runs a short command lets the command
#    finish and the turn complete in the old process;
#  - resume: a stop while the turn runs a long command keeps the turn's
#    restart marker; the next start continues the turn by itself, with no
#    client, through hermes' auto-continue note, and the answer is
#    recorded;
#  - a user Stop retires the marker, and a restart then continues nothing.
#  - subagents (modules/core/patches/hermes-subagents-resume-after-restart.patch):
#    background subagents a restart kills are re-dispatched and the parent
#    gets the original call's result, for one consolidated unit (alice) and
#    for per-task units (bob, delegation.independent_completions as on som);
#    the parent dispatching a re-dispatched task again starts no second child,
#    a steer the parent sent before the restart reaches the re-dispatched
#    child, and a steer to the killed child's id after it reaches its
#    successor (modules/core/patches/hermes-subagents-resume-every-turn.patch).
#  - background jobs (modules/core/patches/hermes-background-jobs-survive-restart.patch):
#    a terminal(background=true) job keeps running through a restart in a
#    user scope of its own and reports its exit to the next process; a PTY
#    job dies and is reported killed; the session is told about both
#    without a client.
{ pkgs, self }:
let
  hlib = self.lib;
  user = "alice";
  uid = 1001;
  llmPort = 9999;
  llmRecord = "/var/lib/fake-llm/record";
  secret = "/run/hh-secrets/openai";
  hermesHome = "${hlib.stateDir user}/.hermes";
  workspace = hlib.workspace user;
  backend = "http://127.0.0.1:${toString (hlib.dashboardBackendBase + uid)}";
  # A second agent with som's delegation settings
  # (machines/som/hermes-agents.nix): every background task its own unit.
  user2 = "bob";
  uid2 = 1002;
  hermesHome2 = "${hlib.stateDir user2}/.hermes";
  workspace2 = hlib.workspace user2;
  backend2 = "http://127.0.0.1:${toString (hlib.dashboardBackendBase + uid2)}";
  python = pkgs.python3.withPackages (ps: [ ps.websockets ]);
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-resume";

  # A container test (systemd-nspawn, no VM): unit restarts, no kernel of
  # its own.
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
        environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
        secretEnv.OPENAI_API_KEY = secret;
        # Shorter than the deployed 60s, so the resume case does not wait
        # out a full drain.
        settings.dashboard.shutdown_drain_seconds = 20;
        # The resume audit 30 s after each start instead of 15 min.
        settings.desktop.auto_continue.audit_after_seconds = 30;
      };
      agents.${user2} = {
        uid = uid2;
        environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
        secretEnv.OPENAI_API_KEY = secret;
        settings.dashboard.shutdown_drain_seconds = 20;
        settings.delegation = {
          max_concurrent_children = 20;
          independent_completions = true;
        };
        # Low, so a session's compression lineage can cross it in the
        # test (som: 20000 rows over weeks of compactions).
        settings.sessions.max_resume_messages = 40;
      };
    };

    systemd.tmpfiles.rules = [
      "d /run/hh-secrets 0700 root root - -"
      "f ${secret} 0400 root root - fake-key"
    ];

    systemd.services.fake-llm = {
      wantedBy = [ "multi-user.target" ];
      before = [
        "hermes-dashboard-${user}.service"
        "hermes-dashboard-${user2}.service"
      ];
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
    markers = "${hermesHome}/desktop/interrupted_turns.json"

    def client(*args, user="${user}", backend="${backend}"):
        quoted = " ".join(f"'{a}'" for a in args)
        return machine.succeed(
            f"runuser -u {user} -- ${python}/bin/python3 ${./client.py} {backend} {quoted}"
        ).strip().splitlines()[-1]

    def record(scenario):
        out = machine.succeed("cat ${llmRecord} 2>/dev/null || true")
        return [r["step"] for r in map(json.loads, out.splitlines()) if r["scenario"] == scenario]

    def wait_step(scenario, step, timeout=120):
        machine.wait_until_succeeds(
            f"grep -q '\"scenario\": \"{scenario}\", \"step\": \"{step}\"' ${llmRecord}", timeout=timeout
        )

    def marker_keys():
        out = machine.succeed(f"cat {markers} 2>/dev/null || echo '{{}}'")
        return set(json.loads(out))

    def rows(sid):
        return machine.succeed(
            "sqlite3 -readonly -separator '|' 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select role, coalesce(display_kind, '''), substr(coalesce(content, '''), 1, 80) "
            f"from messages where session_id='{sid}' order by id\""
        )

    def wait_dashboard(unit=unit, user="${user}", backend="${backend}"):
        machine.wait_for_unit(unit)
        machine.wait_until_succeeds(f"runuser -u {user} -- curl -sf -o /dev/null {backend}/", timeout=180)

    machine.wait_for_unit("fake-llm.service")
    wait_dashboard()
    config = machine.succeed("cat ${hermesHome}/config.yaml")
    print(config)

    with subtest("the dashboard unit drains: SIGTERM to the main process only, stop timeout above the drain"):
        props = machine.succeed(f"systemctl show -p KillMode -p TimeoutStopUSec {unit}")
        assert "KillMode=mixed" in props, props
        assert "TimeoutStopUSec=2min" in props, props

    with subtest("a restart lets a running tool call finish and the turn complete"):
        sid = client("start", "DRAIN-TEST", "sleep 10; echo ran >> ${workspace}/drain.count")
        wait_step("DRAIN-TEST", "tool-call")
        machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 10'")
        machine.succeed(f"systemctl restart {unit}")
        drained = machine.succeed("cat ${workspace}/drain.count").strip()
        assert drained == "ran", repr(drained)
        assert record("DRAIN-TEST") == ["tool-call", "after-tool"], record("DRAIN-TEST")
        assert sid not in marker_keys()
        print(rows(sid))
        assert "DONE-DRAIN-TEST" in rows(sid)
        wait_dashboard()

    with subtest("a stop mid-turn keeps the turn's restart marker"):
        sid = client("start", "RESUME-TEST", "sleep 300; echo ran >> ${workspace}/resume.count")
        wait_step("RESUME-TEST", "tool-call")
        machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 300'")
        machine.succeed(f"systemctl stop {unit}")
        assert sid in marker_keys(), machine.succeed(f"cat {markers}")
        machine.fail("test -e ${workspace}/resume.count")
        # Nothing the turn started outlives the dashboard (KillMode=mixed).
        machine.fail("pgrep -u ${user} -f 'sleep 300'")

    with subtest("the next start continues the turn without a client and records the answer"):
        machine.succeed(f"systemctl start {unit}")
        wait_step("RESUME-TEST", "resume")
        # hermes logs to $HERMES_HOME/logs, not to the journal.
        machine.wait_until_succeeds(f"grep -q 'startup resume: reopened session {sid}' ${hermesHome}/logs/agent.log")
        machine.wait_until_succeeds(f"! grep -q {sid} {markers} 2>/dev/null", timeout=60)
        machine.wait_until_succeeds(
            "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select 1 from messages where session_id='{sid}' and content='RESUMED-RESUME-TEST'\" | grep -q 1",
            timeout=60,
        )
        log = rows(sid)
        print(log)
        assert "user|auto_continue|[System note: Your previous turn was interrupted" in log, log
        # One continuation, no loop; the scripted model answers it without
        # re-running the command (what a real model does is its call: the
        # note tells it to check the state first).
        assert record("RESUME-TEST") == ["tool-call", "resume"], record("RESUME-TEST")
        machine.fail("test -e ${workspace}/resume.count")

    with subtest("a user Stop retires the marker and a restart continues nothing"):
        wait_dashboard()
        sid = client("start", "STOP-TEST", "sleep 600")
        wait_step("STOP-TEST", "tool-call")
        assert sid in marker_keys()
        client("stop", sid)
        assert sid not in marker_keys(), machine.succeed(f"cat {markers}")
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        machine.sleep(20)
        assert record("STOP-TEST") == ["tool-call"], record("STOP-TEST")
        assert "auto_continue" not in rows(sid)

    with subtest("a restart re-dispatches the unfinished subagent and the parent gets the original call's result"):
        wait_dashboard()
        ws = "${workspace}"
        child_a = f"CHILDA-TEST echo a >> {ws}/childa.count"
        # The first run leaves a mark and hangs until the restart kills it; the re-dispatched run finds the mark.
        # The re-dispatched run takes a while (sleep 45), so the parent can dispatch it again and steer it meanwhile.
        child_b = (f"CHILDB-TEST if test -e {ws}/childb.mark; then sleep 45; else touch {ws}/childb.mark; sleep 300; fi; "
                   f"echo b >> {ws}/childb.count")
        sid = client("start", "DELEG-TEST", f"{child_a} ||| {child_b}")
        wait_step("CHILDA-TEST", "after-tool")
        wait_step("CHILDB-TEST", "tool-call")
        wait_step("DELEG-TEST", "after-tool")
        machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 300'")
        # The parent's turn has ended (its dispatch returned): only the subagent unit is running.
        machine.wait_until_succeeds(
            "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select 1 from messages where session_id='{sid}' and content='DONE-DELEG-TEST'\" | grep -q 1",
            timeout=60)
        # The parent steers child B while it sits in its long command: the text waits for the command's end, which
        # the restart prevents. The re-dispatched child must still get it (in its context).
        client("send", sid, "STEER-TEST", "2 STEERMARK-1 use the staging db")
        machine.wait_until_succeeds(
            "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select 1 from messages where session_id='{sid}' and content='DONE-STEER-TEST'\" | grep -q 1",
            timeout=60)
        machine.succeed(f"systemctl restart {unit}")
        machine.fail("pgrep -u ${user} -f 'sleep 300'")
        wait_dashboard()
        db0 = "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
        # A turn right after the start (ahead of the idle poller's first pass) re-dispatches the parked unit itself
        # before its model call; the turn's own session context must survive that: its terminal tool still sees
        # the session's key and UI session id (the in-turn re-dispatch once cleared them for the rest of the turn).
        client("send", sid, "ENV-TEST", f"echo key=$HERMES_SESSION_KEY ui=$HERMES_UI_SESSION_ID > {ws}/env.out")
        wait_step("ENV-TEST", "after-tool", timeout=120)
        env_out = machine.succeed(f"cat {ws}/env.out").strip()
        print(env_out, machine.succeed("grep 'subagent re-dispatch' ${hermesHome}/logs/agent.log || true"))
        assert f"key={sid} " in env_out and not env_out.endswith("ui="), env_out
        # While the re-dispatched child runs, the parent's next turn dispatches the same task again (as the model
        # did on som when the re-dispatch note never reached it): delegate_task must not start a second child
        # (modules/core/patches/hermes-subagents-resume-every-turn.patch).
        wait_step("CHILDB-TEST", "resume-tool-call", timeout=240)
        client("send", sid, "DELEGR-TEST", child_b)
        wait_step("DELEGR-TEST", "after-tool", timeout=120)
        # A steer addressed to the killed child's id (the first dispatch's) reaches its re-dispatched successor.
        client("send", sid, "STEER-TEST", "2 STEERMARK-2 skip the backfill")
        wait_step("CHILDB-TEST", "after-tool", timeout=240)
        assert "context-1" in record("STEER-SEEN"), record("STEER-SEEN")
        assert "live-2" in record("STEER-SEEN"), record("STEER-SEEN")
        steers = machine.succeed(
            db0 + f"\"select content from messages where session_id='{sid}' and role='tool' and content like '%steer%'\"")
        print(steers)
        assert "No live subagent" not in steers and "routed_to" in steers, steers
        wait_step("DELEGATION-RESULT", "result", timeout=180)
        assert record("DELEGR-TEST") == ["tool-call", "after-tool"], record("DELEGR-TEST")
        db = "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
        again = machine.succeed(
            db + f"\"select content from messages where session_id='{sid}' and role='tool' and content like '%already_running%'\"")
        assert "Not dispatched again" in again, again
        assert record("CHILDA-TEST") == ["tool-call", "after-tool"], record("CHILDA-TEST")
        assert record("CHILDB-TEST") == ["tool-call", "resume-tool-call", "after-tool"], record("CHILDB-TEST")
        assert machine.succeed(f"cat {ws}/childa.count").split() == ["a"]
        assert machine.succeed(f"cat {ws}/childb.count").split() == ["b"]
        assert record("DELEGATION-RESULT") == ["result"], record("DELEGATION-RESULT")
        db = "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
        print(machine.succeed(db + "\"select delegation_id, state, delivery_state from async_delegations\""))
        ledger = machine.succeed(db + "\"select state from async_delegations\"").split()
        assert "unknown" not in ledger and "resumed" in ledger, ledger
        machine.wait_until_succeeds(
            db + f"\"select 1 from messages where session_id='{sid}' and content='GOT-RESULT'\" | grep -q 1",
            timeout=60)
        delivered = machine.succeed(
            db + f"\"select content from messages where session_id='{sid}' and content like '%ASYNC DELEGATION%'\"")
        print(delivered)
        assert delivered.count("[ASYNC DELEGATION BATCH COMPLETE") == 1, delivered
        assert "Resumed after a restart (attempt 1)" in delivered, delivered
        for part in ("TASK 1/2: CHILDA-TEST", "TASK 2/2: CHILDB-TEST", "DONE-CHILDA-TEST", "DONE-CHILDB-TEST"):
            assert part in delivered, part
        assert "outcome unknown" not in delivered, delivered
        machine.succeed("grep -q 'subagent re-dispatch: .* resumed as' ${hermesHome}/logs/agent.log")

    with subtest("per-task units (independent_completions, as on som): each one resumes, one result per task"):
        unit2 = "hermes-dashboard-${user2}.service"
        wait_dashboard(unit2, "${user2}", "${backend2}")
        print(machine.succeed("cat ${hermesHome2}/config.yaml"))
        ws = "${workspace2}"
        db2 = "sqlite3 -readonly 'file:${hermesHome2}/state.db?mode=ro' "
        # One task finishes before the restart; two hang until it kills them and finish when re-dispatched.
        hang = lambda name: (f"{name}-TEST test -e {ws}/{name}.mark || {{ touch {ws}/{name}.mark; sleep 300; }}; "
                             f"echo {name} >> {ws}/{name}.count")
        sid = client("start", "DELEGI-TEST",
                     f"CHILDC-TEST echo c >> {ws}/childc.count ||| {hang('CHILDD')} ||| {hang('CHILDE')}",
                     user="${user2}", backend="${backend2}")
        wait_step("CHILDC-TEST", "after-tool")
        wait_step("CHILDD-TEST", "tool-call")
        wait_step("CHILDE-TEST", "tool-call")
        machine.wait_until_succeeds(f"test -e {ws}/CHILDD.mark && test -e {ws}/CHILDE.mark")
        machine.wait_until_succeeds("pgrep -u ${user2} -x sleep")
        # The parent's turn has ended, and task 1's own unit has delivered its result to it (that turn is over too,
        # so the restart leaves no turn to continue).
        wait_step("DELEGI-TEST", "after-tool")
        machine.wait_until_succeeds(
            db2 + f"\"select count(*) from messages where session_id='{sid}' and content='GOT-RESULT'\" | grep -qx 1",
            timeout=120)
        machine.succeed(f"systemctl restart {unit2}")
        machine.fail("pgrep -u ${user2} -x sleep")
        wait_dashboard(unit2, "${user2}", "${backend2}")
        wait_step("CHILDD-TEST", "after-tool", timeout=240)
        wait_step("CHILDE-TEST", "after-tool", timeout=240)
        # The parent has all three results (one model turn each, or fewer when they arrive together).
        machine.wait_until_succeeds(
            db2 + f"\"select content from messages where session_id='{sid}'\" "
            "| grep -c 'ASYNC DELEGATION BATCH COMPLETE' | grep -qx 3", timeout=180)
        machine.wait_until_succeeds(
            db2 + f"\"select count(*) from messages where session_id='{sid}' and content='GOT-RESULT'\" | grep -qvx 1",
            timeout=60)
        assert record("CHILDC-TEST") == ["tool-call", "after-tool"], record("CHILDC-TEST")
        # "resume-tool-call": the re-dispatch note frames the old transcript tail as untrusted data (fake-llm.py).
        for name in ("CHILDD-TEST", "CHILDE-TEST"):
            assert record(name) == ["tool-call", "resume-tool-call", "after-tool"], (name, record(name))
        for name in ("childc", "CHILDD", "CHILDE"):
            assert len(machine.succeed(f"cat {ws}/{name}.count").split()) == 1, name
        print(machine.succeed(db2 + "\"select delegation_id, state, delivery_state from async_delegations\""))
        ledger = machine.succeed(db2 + "\"select state from async_delegations\"").split()
        assert "unknown" not in ledger and ledger.count("resumed") == 2, ledger
        delivered = machine.succeed(
            db2 + f"\"select content from messages where session_id='{sid}' and content like '%ASYNC DELEGATION%'\"")
        print(delivered)
        # One result per original task, under its original number; the two re-dispatched ones say so.
        assert delivered.count("[ASYNC DELEGATION BATCH COMPLETE") == 3, delivered
        assert delivered.count("Resumed after a restart (attempt 1)") == 2, delivered
        for part in ("TASK 1/3: CHILDC-TEST", "TASK 2/3: CHILDD-TEST", "TASK 3/3: CHILDE-TEST",
                     "DONE-CHILDC-TEST", "DONE-CHILDD-TEST", "DONE-CHILDE-TEST"):
            assert delivered.count(part) == 1, (part, delivered)
        assert "outcome unknown" not in delivered and "TASK FAILED" not in delivered, delivered
        machine.succeed("test $(grep -c 'subagent re-dispatch: .* resumed as' ${hermesHome2}/logs/agent.log) -eq 2")

    with subtest("a long profile session (lineage over max_resume_messages) resumes its subagent without a client"):
        # som 2026-12-06: a weeks-old desktop session in a profile; its compression lineage was over the resume
        # limit, so the startup resume's cold resume was refused (4130) and its parked subagents waited for the
        # app (modules/core/patches/hermes-resume-long-sessions.patch).
        unit2 = "hermes-dashboard-${user2}.service"
        wait_dashboard(unit2, "${user2}", "${backend2}")
        ws = "${workspace2}"
        prof = "${hermesHome2}/profiles/work"
        machine.succeed(f"runuser -u ${user2} -- mkdir -p {prof}")
        machine.succeed(f"runuser -u ${user2} -- cp ${hermesHome2}/config.yaml ${hermesHome2}/.env {prof}/")
        dbp = f"sqlite3 -readonly 'file:{prof}/state.db?mode=ro' "
        child = (f"CHILDP-TEST test -e {ws}/CHILDP.mark || {{ touch {ws}/CHILDP.mark; sleep 300; }}; "
                 f"echo p >> {ws}/CHILDP.count")
        sid = client("start", "DELEGP-TEST", child, "work", user="${user2}", backend="${backend2}")
        wait_step("CHILDP-TEST", "tool-call")
        machine.wait_until_succeeds(f"test -e {ws}/CHILDP.mark")
        machine.wait_until_succeeds(
            dbp + f"\"select 1 from messages where session_id='{sid}' and content='DONE-DELEGP-TEST'\" | grep -q 1",
            timeout=120)
        machine.succeed(f"systemctl stop {unit2}")
        # Weeks of compactions: an ancestor segment the session continues, together over the limit (40).
        anc = f"anc-{sid}"
        machine.succeed(
            # The parked subagent's unit may still hold a write lock for a moment: wait for it.
            f"runuser -u ${user2} -- sqlite3 -cmd '.timeout 30000' {prof}/state.db \""
            f"insert into sessions(id, source, started_at, ended_at, end_reason) values "
            f"('{anc}', 'desktop', strftime('%s','now')-7200, strftime('%s','now')-3600, 'compression'); "
            f"with recursive n(i) as (select 1 union all select i+1 from n where i<60) "
            f"insert into messages(session_id, role, content, timestamp) select '{anc}', "
            f"case i%2 when 1 then 'user' else 'assistant' end, 'filler '||i, strftime('%s','now')-7000+i from n; "
            f"update sessions set parent_session_id='{anc}' where id='{sid}';\"")
        machine.succeed(f"systemctl start {unit2}")
        wait_dashboard(unit2, "${user2}", "${backend2}")
        # What the startup resume used to send is refused (the guard runs before any live-session reuse).
        assert json.loads(client("coldresume", sid, "work", user="${user2}", backend="${backend2}")) == {"error": 4130}
        machine.wait_until_succeeds(
            f"grep -q 'startup resume: reopened session {sid} (profile work)' ${hermesHome2}/logs/agent.log", timeout=60)
        wait_step("CHILDP-TEST", "after-tool", timeout=240)
        machine.wait_until_succeeds(
            dbp + f"\"select count(*) from messages where session_id='{sid}' and content='GOT-RESULT'\" | grep -qx 1",
            timeout=180)
        assert record("CHILDP-TEST") == ["tool-call", "resume-tool-call", "after-tool"], record("CHILDP-TEST")
        assert machine.succeed(f"cat {ws}/CHILDP.count").split() == ["p"]
        ledger = machine.succeed(dbp + "\"select state from async_delegations\"").split()
        assert "unknown" not in ledger and "resumed" in ledger, ledger
        machine.fail(f"grep 'startup resume of session {sid} failed' ${hermesHome2}/logs/agent.log")

    with subtest("background jobs survive a restart and report back; a PTY one is reported killed"):
        # modules/core/patches/hermes-background-jobs-survive-restart.patch
        wait_dashboard()
        ws = "${workspace}"
        db = "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
        sid = client("start", "BG-TEST", f"sleep 90; echo bg >> {ws}/bg.count")
        wait_step("BG-TEST", "after-tool")
        # No completion notice asked for: nothing keeps the reopened session open, and closing it must not kill it.
        client("send", sid, "BGQUIET-TEST", f"sleep 150; echo quiet >> {ws}/quiet.count")
        wait_step("BGQUIET-TEST", "after-tool")
        client("send", sid, "BGPTY-TEST", "sleep 600")
        wait_step("BGPTY-TEST", "after-tool")
        bg = machine.wait_until_succeeds("pgrep -u ${user} -xf 'sleep 90'").split()[0]
        quiet = machine.wait_until_succeeds("pgrep -u ${user} -xf 'sleep 150'").split()[0]
        cgroup = machine.succeed(f"cat /proc/{bg}/cgroup")
        assert "/user@${toString uid}.service/" in cgroup and "hermes-bg-" in cgroup, cgroup
        machine.wait_until_succeeds("pgrep -u ${user} -xf 'sleep 600'")
        machine.succeed(f"systemctl restart {unit}")
        # The plain jobs outlive the dashboard, the PTY one does not.
        machine.succeed(f"kill -0 {bg} {quiet}")
        machine.fail("pgrep -u ${user} -xf 'sleep 600'")
        wait_dashboard()
        machine.wait_until_succeeds(
            "grep -q 'restart-safe background jobs: 2 re-adopted, 1 killed' ${hermesHome}/logs/agent.log")
        # Nobody reopens the session: the agent hears of the killed one, and of all three in one note, on its own.
        wait_step("BG-NOTICE", "killed-by-restart", timeout=120)
        notes = record("BG-NOTE")
        assert "running-2" in notes and "killed-1" in notes, notes
        wait_step("BG-NOTICE", "exited", timeout=180)
        assert machine.succeed(f"cat {ws}/bg.count").split() == ["bg"]
        # Closing the session (agent.close: what the reaper does to the reopened, unattached session once nothing
        # more is on its way to it) must not kill the re-adopted quiet job.
        print(client("close", sid))
        machine.sleep(2)
        machine.succeed(f"kill -0 {quiet}")
        machine.wait_until_succeeds(f"test -e {ws}/quiet.count", timeout=180)
        assert machine.succeed(f"cat {ws}/quiet.count").split() == ["quiet"]
        assert record("BG-NOTICE").count("exited") == 1, record("BG-NOTICE")
        assert record("BG-NOTICE").count("killed-by-restart") == 1, record("BG-NOTICE")
        assert record("BG-TEST") == ["tool-call", "after-tool"], record("BG-TEST")
        notices = machine.succeed(
            db + f"\"select content from messages where session_id='{sid}' and content like '%Background process%'\"")
        print(notices)
        assert "terminated by the Hermes restart" in notices and "completed normally" in notices, notices
        # The scopes are collected once their jobs ended.
        machine.wait_until_succeeds(
            "test -z \"$(systemctl --user -M ${user}@ list-units --plain --no-legend 'hermes-bg-*')\"", timeout=30)

    with subtest("a gateway-only restart does not touch a running dashboard turn"):
        wait_dashboard()
        sid = client("start", "GWRESTART-TEST", "sleep 15; echo ran >> ${workspace}/gw.count")
        wait_step("GWRESTART-TEST", "tool-call")
        machine.succeed("systemctl restart hermes-agent-${user}.service")
        wait_step("GWRESTART-TEST", "after-tool", timeout=90)
        assert machine.succeed("cat ${workspace}/gw.count").split() == ["ran"]
        assert record("GWRESTART-TEST") == ["tool-call", "after-tool"], record("GWRESTART-TEST")
        assert "auto_continue" not in rows(sid)

    with subtest("a reboot (every unit stopped, the machine started again) continues the turn without a client"):
        wait_dashboard()
        sid = client("start", "REBOOT-TEST", "sleep 300; echo ran >> ${workspace}/reboot.count")
        wait_step("REBOOT-TEST", "tool-call")
        machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 300'")
        machine.shutdown()
        # The nspawn driver caches the container's leader pid (a cached_property): forget the old boot's
        # pid and its readiness, so commands run in the new boot.
        machine.__dict__.pop("get_systemd_process", None)
        machine._notify_ready = False
        machine._notify_leader_pid = None
        machine.start()
        machine.wait_for_unit("fake-llm.service")
        wait_dashboard()
        wait_step("REBOOT-TEST", "resume", timeout=180)
        machine.wait_until_succeeds(f"grep -q 'startup resume: reopened session {sid}' ${hermesHome}/logs/agent.log")
        machine.wait_until_succeeds(
            "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select 1 from messages where session_id='{sid}' and content='RESUMED-REBOOT-TEST'\" | grep -q 1",
            timeout=60)
        assert record("REBOOT-TEST") == ["tool-call", "resume"], record("REBOOT-TEST")

    with subtest("the resume audit: nothing above was missed, a turn nobody continues is recorded"):
        # modules/core/patches/hermes-resume-long-sessions.patch: logs/resume-misses.jsonl feeds the monitor
        # (hyperconfig recurring-tasks: hermes_resume_missed, alert). Every restart above resumed its work.
        misses = "${hermesHome}/logs/resume-misses.jsonl"
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        machine.wait_until_succeeds("grep -q 'resume audit: 0 interrupted' ${hermesHome}/logs/agent.log", timeout=90)
        machine.fail(f"test -s {misses} || test -s ${hermesHome2}/logs/resume-misses.jsonl")
        # A turn interrupted too often to continue (attempt cap), its writer gone: no pass resumes it.
        machine.succeed(f"systemctl stop {unit}")
        machine.succeed(
            "runuser -u ${user} -- ${pkgs.python3}/bin/python3 -c \"import json,time; json.dump("
            "{'20990101_000000_c0ffee': {'attempts': 9, 'prompt': 'MISS-TEST x', 'started_at': time.time(), "
            "'auto_continue': True, 'writer_pid': 999999}}, open('${hermesHome}/desktop/interrupted_turns.json', 'w'))\"")
        machine.succeed(f"systemctl start {unit}")
        wait_dashboard()
        machine.wait_until_succeeds(f"grep -q '20990101_000000_c0ffee' {misses}", timeout=120)
        line = json.loads(machine.succeed(f"cat {misses}").splitlines()[-1])
        assert line["kind"] == "turn" and "MISS-TEST" not in json.dumps(line), line
        machine.succeed("grep -q 'resume missed: turn of session 20990101_000000_c0ffee' ${hermesHome}/logs/agent.log")
        assert record("MISS-TEST") == [], record("MISS-TEST")
        # The leftover marker is seen again at every start: reported once, not at every deploy.
        audits = int(machine.succeed("grep -c 'resume audit:' ${hermesHome}/logs/agent.log").strip())
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        machine.wait_until_succeeds(
            f"test $(grep -c 'resume audit:' ${hermesHome}/logs/agent.log) -gt {audits}", timeout=120)
        assert machine.succeed(f"grep -c 20990101_000000_c0ffee {misses}").strip() == "1"

    print(machine.succeed(
        "grep -i 'drain\\|startup resume\\|auto-continue\\|turn finished\\|Interrupt requested\\|re-dispatch\\|async delegation' ${hermesHome}/logs/agent.log || true"
    ))
  '';
}
