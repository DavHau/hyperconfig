# A dashboard restart does not lose the chat turn it interrupts
# (modules/core/patches/hermes-dashboard-resume-after-restart.patch), on
# one host with one agent and a scripted model (./fake-llm.py): a turn is
# started over the dashboard's chat socket (./client.py) and the client
# leaves, as a closed browser tab does.
#  - drain: a restart while the turn runs a short command lets the command
#    finish. The turn completes in the old process, or, when the model's
#    answer takes longer than the drain waits for one, in the next;
#  - resume: a stop while the turn runs a long command keeps the turn's
#    restart marker; the next start continues the turn by itself, with no
#    client, through hermes' auto-continue note, and the answer is
#    recorded. The command itself is handed over, not killed: it runs on,
#    once, and its result reaches the chat
#    (hermes-restart-durability-v2.patch);
#  - reboot: the same when the whole machine goes down, except that the
#    command dies with it and is reported so (the units stop before the
#    agent's user manager, modules/core/agents.nix);
#  - a user Stop retires the marker, and a restart then continues nothing.
#  - subagents (modules/core/patches/hermes-subagents-resume-after-restart.patch):
#    upstream's delegation.auto_resume, run by the legacy dashboard's own
#    scheduler (tui_gateway/subagent_auto_resume.py): a background subagent
#    a restart stops is CONTINUED in its own conversation (same subagent id,
#    same child session, no second child), in its own interrupted turn (no
#    "your run was stopped" message, delegation.resume_in_place): it waits
#    for its handed-over command, and the parent gets its result,
#    for one consolidated unit (alice) and for per-task units (bob,
#    delegation.independent_completions as on som); a steer the parent sends
#    while the child waits to resume reaches it when it continues, and
#    the parent dispatching the same goal again while the continued child
#    runs starts no second child
#    (modules/core/patches/hermes-subagents-resume-every-turn.patch).
#  - a dashboard chat's background job outlives a dashboard restart, is
#    re-adopted and reports back to its chat without a client
#    (hermes-restart-durability-v1.patch, dashboard host).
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
      (import ../dashboard-token.nix [ user user2 ])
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
    import datetime
    import json

    unit = "hermes-dashboard-${user}.service"
    markers = "${hermesHome}/desktop/interrupted_turns.json"

    def client(*args, user="${user}", backend="${backend}"):
        quoted = " ".join(f"'{a}'" for a in args)
        return machine.succeed(
            f"runuser -u {user} -- env HERMES_DASHBOARD_SESSION_TOKEN=file:/run/hh-dash-token/{user} ${python}/bin/python3 ${./client.py} {backend} {quoted}"
        ).strip().splitlines()[-1]

    def record(scenario):
        out = machine.succeed("cat ${llmRecord} 2>/dev/null || true")
        return [r["step"] for r in map(json.loads, out.splitlines()) if r["scenario"] == scenario]

    def wait_step(scenario, step, timeout=120):
        machine.wait_until_succeeds(
            f"grep -q '\"scenario\": \"{scenario}\", \"step\": \"{step}\"' ${llmRecord}", timeout=timeout
        )

    def steps(scenario, step):
        return record(scenario).count(step)

    # A command that runs until the test releases it, then leaves one line: how often it ran, and to its end.
    def held(path, done):
        return f"touch {path}.mark; while [ ! -e {path}.release ]; do sleep 0.5; done; echo {done} >> {path}.count"

    def held_pid(path, user="${user}"):
        return machine.wait_until_succeeds(f"test -e {path}.mark && pgrep -o -u {user} -f '{path}.release'", timeout=60).strip()

    def handed_over(home="${hermesHome}"):
        return int(machine.succeed(f"grep -c 'foreground command handed over at shutdown' {home}/logs/agent.log || true").strip() or 0)

    def notices(dbq, sid, like=""):
        return int(machine.succeed(
            dbq + f"\"select count(*) from messages where session_id='{sid}' and role='user' "
            f"and content like '%[IMPORTANT: Background process%{like}%'\"").strip())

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

    def wait_answer(sid, scenario):
        # The turn's one answer: DONE- from the process that ran it, RESUMED- from the next one.
        machine.wait_until_succeeds(
            "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select content from messages where session_id='{sid}' and role='assistant'\" | grep -q -- '-{scenario}$'",
            timeout=120)
        machine.wait_until_succeeds(f"! grep -q {sid} {markers} 2>/dev/null", timeout=60)
        answers = [a for a in ("DONE-" + scenario, "RESUMED-" + scenario) if a in rows(sid)]
        assert len(answers) == 1, rows(sid)
        return answers[0]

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
        wait_dashboard()
        # The drain waits 1 s for the model's answer. On a loaded host that is too short, and the next start
        # continues the turn: either way it ends once, with an answer, and the command ran once.
        wait_answer(sid, "DRAIN-TEST")
        assert machine.succeed("cat ${workspace}/drain.count").split() == ["ran"]

    with subtest("a turn whose model call outlasts the drain is continued by the next start"):
        # SLOWDRAIN-TEST: the scripted model answers the command's result only after 15 s.
        sid = client("start", "SLOWDRAIN-TEST", "sleep 10; echo ran >> ${workspace}/slowdrain.count")
        wait_step("SLOWDRAIN-TEST", "tool-call")
        machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 10'")
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        assert wait_answer(sid, "SLOWDRAIN-TEST") == "RESUMED-SLOWDRAIN-TEST"
        assert machine.succeed("cat ${workspace}/slowdrain.count").split() == ["ran"]
        # Continued once by the next process, the command not run again. Whether the old process still asked for the
        # answer depends on how late its request went out.
        steps_seen = [s for s in record("SLOWDRAIN-TEST") if s != "after-tool"]
        assert steps_seen == ["tool-call", "resume"], record("SLOWDRAIN-TEST")

    db = "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
    db2 = "sqlite3 -readonly 'file:${hermesHome2}/state.db?mode=ro' "

    with subtest("a stop mid-turn keeps the turn's restart marker and hands its command over"):
        path = "${workspace}/resume"
        sid = client("start", "RESUME-TEST", held(path, "ran"))
        wait_step("RESUME-TEST", "tool-call")
        pid, handed = held_pid(path), handed_over()
        # Its checkpoint is locked while the exit path hands the command over: the exit must wait for that.
        machine.succeed(
            "systemd-run --unit=hold-checkpoint --uid=${user} --setenv=PATH=$PATH ${pkgs.runtimeShell} ${./hold-checkpoint.sh} "
            "${hermesHome}/processes-dashboard.json ${hermesHome}/logs/agent.log ${workspace}/checkpoint.held")
        machine.wait_until_succeeds("grep -q held ${workspace}/checkpoint.held", timeout=60)
        machine.succeed(f"systemctl stop {unit}")
        # The lock was held across the hand-over: not one was done when it was released.
        released = machine.succeed("cat ${workspace}/checkpoint.held").strip()
        assert released == f"released {handed}", released
        assert sid in marker_keys(), machine.succeed(f"cat {markers}")
        # The command outlives the dashboard, in its scope under the agent's user manager.
        machine.succeed(f"kill -0 {pid}")
        assert handed_over() == handed + 1, (handed, handed_over())
        assert "/user@${toString uid}.service/" in machine.succeed(f"cat /proc/{pid}/cgroup")
        machine.fail(f"test -e {path}.count")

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

    with subtest("the handed-over command ends after the restart, ran once, and the chat gets its result once"):
        machine.succeed(f"kill -0 {pid}")
        machine.fail(f"test -e {path}.count")
        assert notices(db, sid) == 0, rows(sid)
        machine.succeed(f"touch {path}.release")
        wait_step("BG-NOTICE", "exited")
        retry(lambda _last: notices(db, sid, "completed normally") == 1)
        assert notices(db, sid) == 1, rows(sid)
        assert machine.succeed(f"cat {path}.count").split() == ["ran"]
        assert record("RESUME-TEST") == ["tool-call", "resume"], record("RESUME-TEST")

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

    def child_row(dbq, scenario):
        # resumable_subagents (upstream delegation.auto_resume): one row per subagent, its run record in record_json.
        out = machine.succeed(
            dbq + "\"select json_object('subagent_id', subagent_id, 'state', state, "
            "'session', json_extract(record_json, '$.session_id'), 'origin', json_extract(record_json, '$.run_origin'), "
            "'promised', json_extract(record_json, '$.auto_promised'), "
            "'scheduler', json_extract(record_json, '$.scheduler')) "
            f"from resumable_subagents where json_extract(record_json, '$.goal') like '{scenario} %'\"")
        found = [json.loads(line) for line in out.splitlines() if line.strip()]
        assert len(found) == 1, (scenario, found)
        return found[0]

    def delivered(dbq, sid):
        return machine.succeed(
            dbq + f"\"select content from messages where session_id='{sid}' and role='user' "
            "and content like '[ASYNC DELEGATION%'\"")

    def settled(dbq, sid, timeout=120):
        # The newest subagent result the parent got has been answered (GOT-RESULT after it): its turn is over.
        machine.wait_until_succeeds(
            dbq + f"\"select (select max(id) from messages where session_id='{sid}' and content='GOT-RESULT') > "
            f"(select max(id) from messages where session_id='{sid}' and role='user' "
            "and content like '[ASYNC DELEGATION%')\" | grep -qx 1",
            timeout=timeout)

    with subtest("a restart stops the subagent resumably; it is continued in its own conversation, steered, and reports"):
        wait_dashboard()
        ws = "${workspace}"
        child_a = f"CHILDA-TEST echo a >> {ws}/childa.count"
        # Runs through the restart; the continued child waits for it.
        child_b = "CHILDB-TEST " + held(f"{ws}/childb", "b")
        sid = client("start", "DELEG-TEST", f"{child_a} ||| {child_b}")
        wait_step("CHILDA-TEST", "after-tool")
        wait_step("CHILDB-TEST", "tool-call")
        wait_step("DELEG-TEST", "after-tool")
        pid = held_pid(f"{ws}/childb")
        # The parent's turn has ended (its dispatch returned): only the subagent unit is running.
        machine.wait_until_succeeds(
            db + f"\"select 1 from messages where session_id='{sid}' and content='DONE-DELEG-TEST'\" | grep -q 1",
            timeout=60)
        before = child_row(db, "CHILDB-TEST")
        assert before["state"] == "running" and before["scheduler"] == "dashboard", before
        machine.succeed(f"systemctl restart {unit}")
        machine.succeed(f"kill -0 {pid}")
        # Hold the new process's scheduler (delegation.pause holds its starts; its first tick is 5 s after the
        # start), so the parent can steer the child while it waits.
        print(client("pause", "1"))
        wait_dashboard()
        machine.wait_until_succeeds(
            db + "\"select 1 from resumable_subagents where state='resumable' and json_extract(record_json, '$.goal') "
            "like 'CHILDB-TEST %' and json_extract(record_json, '$.auto_promised') and "
            "json_extract(record_json, '$.scheduler')='dashboard'\" | grep -q 1", timeout=90)
        waiting = child_row(db, "CHILDB-TEST")
        print(waiting)
        assert waiting["subagent_id"] == before["subagent_id"] and waiting["promised"] == 1, waiting
        assert record("CHILDB-TEST") == ["tool-call"], record("CHILDB-TEST")
        # The stopped unit's notice (child A's result, child B waiting to resume) reaches the parent through the
        # startup resume; let that turn end.
        machine.wait_until_succeeds(
            db + f"\"select 1 from messages where session_id='{sid}' and role='user' "
            "and content like '[ASYNC DELEGATION%DONE-CHILDA-TEST%'\" | grep -q 1", timeout=120)
        settled(db, sid)
        # A steer to the waiting child is kept for its resume
        # (modules/core/patches/hermes-subagents-resume-every-turn.patch; upstream: "No live subagent").
        client("send", sid, "STEER-TEST", "2 STEERMARK-1 use the staging db")
        wait_step("STEER-TEST", "after-tool")
        steers = machine.succeed(
            db + f"\"select content from messages where session_id='{sid}' and role='tool' and content like '%steer%'\"")
        print(steers)
        assert "stored_for_resume" in steers and "No live subagent" not in steers, steers
        print(client("pause", "0"))
        wait_step("CHILDB-TEST", "wait-handed-over", timeout=120)
        machine.succeed(f"kill -0 {pid} && touch {ws}/childb.release")
        wait_step("CHILDB-TEST", "after-tool", timeout=120)
        machine.wait_until_succeeds(
            "grep -q 'dashboard auto-resume: continued subagent(s) .*" + before["subagent_id"] + "' ${hermesHome}/logs/agent.log")
        # Continued, not re-dispatched: the same subagent and child session, whose history holds the handed-over
        # command (fake-llm.py records "wait-handed-over" only from that history). The command is not run again.
        assert record("CHILDB-TEST") == ["tool-call", "wait-handed-over", "after-tool"], record("CHILDB-TEST")
        assert "resume-1" in record("STEER-SEEN"), record("STEER-SEEN")
        machine.wait_until_succeeds(
            db + "\"select state from resumable_subagents where subagent_id='" + before["subagent_id"] + "'\" "
            "| grep -qx completed", timeout=60)
        after = child_row(db, "CHILDB-TEST")
        assert after["session"] == before["session"] and after["origin"] == "auto", (before, after)
        # delegation.resume_in_place: its own turn goes on, no "your run was stopped" turn; the steer reached it once.
        turns = machine.succeed(
            db + f"\"select content from messages where session_id='{after['session']}' and role='user' and active=1\"")
        assert "Your run was stopped by" not in turns and turns.count("STEERMARK-1") == 1, turns
        assert child_row(db, "CHILDA-TEST")["state"] == "completed"
        assert record("CHILDA-TEST") == ["tool-call", "after-tool"], record("CHILDA-TEST")
        assert machine.succeed(f"cat {ws}/childa.count").split() == ["a"]
        assert machine.succeed(f"cat {ws}/childb.count").split() == ["b"]
        # The parent gets each child's result once, and answers it, without a client.
        machine.wait_until_succeeds(
            db + f"\"select count(*) from messages where session_id='{sid}' and role='user' "
            "and content like '[ASYNC DELEGATION%DONE-CHILDB-TEST%'\" | grep -qx 1", timeout=120)
        settled(db, sid)
        got = delivered(db, sid)
        print(got)
        assert got.count("DONE-CHILDA-TEST") == 1 and got.count("DONE-CHILDB-TEST") == 1, got
        assert "outcome unknown" not in got, got
        # The continued run is titled by its task, not by the restart.
        assert "TASK 1/1: CHILDB-TEST " in got and "[continuing the run" not in got, got

    with subtest("per-task units (independent_completions, as on som): each stopped child is continued, one result per task"):
        unit2 = "hermes-dashboard-${user2}.service"
        wait_dashboard(unit2, "${user2}", "${backend2}")
        print(machine.succeed("cat ${hermesHome2}/config.yaml"))
        ws = "${workspace2}"
        # One task finishes before the restart; the commands of the other two run through it.
        hang = lambda name: f"{name}-TEST " + held(f"{ws}/{name}", name)
        sid = client("start", "DELEGI-TEST",
                     f"CHILDC-TEST echo c >> {ws}/childc.count ||| {hang('CHILDD')} ||| {hang('CHILDE')}",
                     user="${user2}", backend="${backend2}")
        wait_step("CHILDC-TEST", "after-tool")
        wait_step("CHILDD-TEST", "tool-call")
        wait_step("CHILDE-TEST", "tool-call")
        pids = [held_pid(f"{ws}/{name}", "${user2}") for name in ("CHILDD", "CHILDE")]
        # The parent's turn has ended, and task 1's own unit has delivered its result to it.
        wait_step("DELEGI-TEST", "after-tool")
        machine.wait_until_succeeds(
            db2 + f"\"select count(*) from messages where session_id='{sid}' and content='GOT-RESULT'\" | grep -qx 1",
            timeout=120)
        ids = {name: child_row(db2, name)["subagent_id"] for name in ("CHILDD-TEST", "CHILDE-TEST")}
        sessions = {name: child_row(db2, name)["session"] for name in ids}
        machine.succeed(f"systemctl restart {unit2}")
        for pid in pids:
            machine.succeed(f"kill -0 {pid}")
        wait_dashboard(unit2, "${user2}", "${backend2}")
        # One continue per endpoint per tick (both share the fake model's): a few seconds apart.
        for name in ("CHILDD", "CHILDE"):
            wait_step(f"{name}-TEST", "wait-handed-over", timeout=240)
            machine.succeed(f"touch {ws}/{name}.release")
        wait_step("CHILDD-TEST", "after-tool", timeout=240)
        wait_step("CHILDE-TEST", "after-tool", timeout=240)
        machine.wait_until_succeeds(
            db2 + f"\"select count(*) from messages where session_id='{sid}' and role='user' "
            "and content like '[ASYNC DELEGATION%' and (content like '%DONE-CHILDD-TEST%' or content like '%DONE-CHILDE-TEST%')\" "
            "| grep -qx 2", timeout=180)
        settled(db2, sid)
        assert record("CHILDC-TEST") == ["tool-call", "after-tool"], record("CHILDC-TEST")
        for name in ("CHILDD-TEST", "CHILDE-TEST"):
            assert record(name) == ["tool-call", "wait-handed-over", "after-tool"], (name, record(name))
            row = child_row(db2, name)
            assert (row["subagent_id"], row["session"], row["origin"], row["state"]) == (
                ids[name], sessions[name], "auto", "completed"), (name, row)
        for name in ("childc", "CHILDD", "CHILDE"):
            assert len(machine.succeed(f"cat {ws}/{name}.count").split()) == 1, name
        got = delivered(db2, sid)
        print(got)
        for part in ("DONE-CHILDC-TEST", "DONE-CHILDD-TEST", "DONE-CHILDE-TEST"):
            assert got.count(part) == 1, (part, got)
        assert "outcome unknown" not in got and "TASK FAILED" not in got, got

    with subtest("a long profile session (lineage over max_resume_messages) gets its subagent continued without a client"):
        # som 2026-12-06: a weeks-old desktop session in a profile; its compression lineage was over the resume
        # limit, so the server-side reopen was refused (4130) and its subagents waited for the app
        # (modules/core/patches/hermes-resume-long-sessions.patch). Under v1 the dashboard's auto-resume scheduler
        # reopens the parent chat through the same deferred startup-resume path to continue the child on it.
        unit2 = "hermes-dashboard-${user2}.service"
        wait_dashboard(unit2, "${user2}", "${backend2}")
        ws = "${workspace2}"
        prof = "${hermesHome2}/profiles/work"
        machine.succeed(f"runuser -u ${user2} -- mkdir -p {prof}")
        machine.succeed(f"runuser -u ${user2} -- cp ${hermesHome2}/config.yaml ${hermesHome2}/.env {prof}/")
        dbp = f"sqlite3 -readonly 'file:{prof}/state.db?mode=ro' "
        child = "CHILDP-TEST " + held(f"{ws}/CHILDP", "p")
        sid = client("start", "DELEGP-TEST", child, "work", user="${user2}", backend="${backend2}")
        wait_step("CHILDP-TEST", "tool-call")
        pid = held_pid(f"{ws}/CHILDP", "${user2}")
        machine.wait_until_succeeds(
            dbp + f"\"select 1 from messages where session_id='{sid}' and content='DONE-DELEGP-TEST'\" | grep -q 1",
            timeout=120)
        before = child_row(dbp, "CHILDP-TEST")
        machine.succeed(f"systemctl stop {unit2}")
        machine.succeed(f"kill -0 {pid}")
        # Weeks of compactions: an ancestor segment the session continues, together over the limit (40).
        anc = f"anc-{sid}"
        machine.succeed(
            f"runuser -u ${user2} -- sqlite3 -cmd '.timeout 30000' {prof}/state.db \""
            f"insert into sessions(id, source, started_at, ended_at, end_reason) values "
            f"('{anc}', 'desktop', strftime('%s','now')-7200, strftime('%s','now')-3600, 'compression'); "
            f"with recursive n(i) as (select 1 union all select i+1 from n where i<60) "
            f"insert into messages(session_id, role, content, timestamp) select '{anc}', "
            f"case i%2 when 1 then 'user' else 'assistant' end, 'filler '||i, strftime('%s','now')-7000+i from n; "
            f"update sessions set parent_session_id='{anc}' where id='{sid}';\"")
        machine.succeed(f"systemctl start {unit2}")
        wait_dashboard(unit2, "${user2}", "${backend2}")
        # A plain cold resume is still refused (the guard runs before any live-session reuse).
        assert json.loads(client("coldresume", sid, "work", user="${user2}", backend="${backend2}")) == {"error": 4130}
        machine.wait_until_succeeds(
            f"grep -q 'startup resume: reopened session {sid} (profile work)' ${hermesHome2}/logs/agent.log", timeout=90)
        wait_step("CHILDP-TEST", "wait-handed-over", timeout=240)
        machine.succeed(f"touch {ws}/CHILDP.release")
        wait_step("CHILDP-TEST", "after-tool", timeout=240)
        machine.wait_until_succeeds(
            dbp + f"\"select count(*) from messages where session_id='{sid}' and content='GOT-RESULT'\" | grep -qx 1",
            timeout=180)
        assert record("CHILDP-TEST") == ["tool-call", "wait-handed-over", "after-tool"], record("CHILDP-TEST")
        assert machine.succeed(f"cat {ws}/CHILDP.count").split() == ["p"]
        after = child_row(dbp, "CHILDP-TEST")
        assert (after["subagent_id"], after["session"], after["origin"]) == (
            before["subagent_id"], before["session"], "auto"), (before, after)
        machine.fail(f"grep 'startup resume of session {sid} failed' ${hermesHome2}/logs/agent.log")

    with subtest("a dashboard chat's background job survives a dashboard restart and reports back"):
        # modules/core/patches/hermes-restart-durability-v1.patch (dashboard host): the dashboard runs this
        # chat's job (dashboard.sessions: legacy), in a scope of its own, checkpointed in processes-dashboard.json.
        wait_dashboard()
        ws = "${workspace}"
        reported, adopted = steps("BG-NOTICE", "exited"), int(machine.succeed(
            "grep -c 'restart-safe background jobs: 1 re-adopted' ${hermesHome}/logs/agent.log || true").strip())
        sid = client("start", "BG-TEST", f"sleep 60; echo bg >> {ws}/bg.count")
        wait_step("BG-TEST", "after-tool")
        bg = machine.wait_until_succeeds("pgrep -u ${user} -xf 'sleep 60'").split()[0]
        cgroup = machine.succeed(f"cat /proc/{bg}/cgroup")
        print(cgroup)
        assert "/user@${toString uid}.service/" in cgroup and "hermes-worker-" in cgroup, cgroup
        machine.succeed("grep -q 'sleep 60' ${hermesHome}/processes-dashboard.json")
        machine.succeed(f"systemctl restart {unit}")
        # The job outlives the dashboard; nobody reopens the chat: the next dashboard re-adopts the job, reopens the
        # session itself and the agent gets the completion notice.
        machine.succeed(f"kill -0 {bg}")
        wait_dashboard()
        machine.wait_until_succeeds(
            f"test $(grep -c 'restart-safe background jobs: 1 re-adopted' ${hermesHome}/logs/agent.log) -gt {adopted}", timeout=60)
        retry(lambda _last: steps("BG-NOTICE", "exited") > reported, timeout=datetime.timedelta(seconds=150))
        assert machine.succeed(f"cat {ws}/bg.count").split() == ["bg"]
        assert record("BG-TEST") == ["tool-call", "after-tool"], record("BG-TEST")
        # The completion notice reached the reopened chat as a turn of its own (one, not one per process start).
        assert notices(db, sid) == 1, rows(sid)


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
        path = "${workspace}/reboot"
        sid = client("start", "REBOOT-TEST", held(path, "ran"))
        wait_step("REBOOT-TEST", "tool-call")
        held_pid(path)
        handed = handed_over()
        # Stopped before the user manager that runs its commands: else the manager kills the command first and
        # the turn takes that for the command's result, answers it and ends, with nothing left to continue.
        for u in (unit, "hermes-agent-${user}.service"):
            assert "user@${toString uid}.service" in machine.succeed(f"systemctl show -P After {u}").split(), u
        machine.shutdown()
        # The nspawn driver caches the container's leader pid (a cached_property): forget the old boot's
        # pid and its readiness, so commands run in the new boot.
        machine.__dict__.pop("get_systemd_process", None)
        machine._notify_ready = False
        machine._notify_leader_pid = None
        machine.start()
        machine.wait_for_unit("fake-llm.service")
        wait_dashboard()
        # Well under the 300 s a turn lease lasts: the dead turn's own lease must not hold its continuation up.
        wait_step("REBOOT-TEST", "resume", timeout=180)
        machine.wait_until_succeeds(f"grep -q 'startup resume: reopened session {sid}' ${hermesHome}/logs/agent.log")
        machine.wait_until_succeeds(
            "sqlite3 -readonly 'file:${hermesHome}/state.db?mode=ro' "
            f"\"select 1 from messages where session_id='{sid}' and content='RESUMED-REBOOT-TEST'\" | grep -q 1",
            timeout=60)
        assert handed_over() == handed + 1, (handed, handed_over())
        # The reboot did kill the command; the chat hears that once (143 when the signal reached the command
        # before the shell around it), never that it completed, and it is not run again.
        retry(lambda _last: notices(db, sid) >= 1, timeout=datetime.timedelta(seconds=120))
        killed = notices(db, sid, "marked lost") + notices(db, sid, "exit code 143, SIGTERM")
        assert (notices(db, sid), killed) == (1, 1), rows(sid)
        machine.fail(f"test -e {path}.count")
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

    with subtest("dispatching the goal of a child running again after its resume starts no second child"):
        # modules/core/patches/hermes-subagents-resume-every-turn.patch: upstream refuses only a goal still
        # WAITING to resume; the patch also refuses one whose continued run is live (force: true dispatches anyway).
        # Last: a failure here leaves every subtest above validated.
        wait_dashboard()
        ws = "${workspace}"
        child_q = "CHILDQ-TEST " + held(f"{ws}/childq", "q")
        sid = client("start", "DELEGQ-TEST", child_q)
        wait_step("CHILDQ-TEST", "tool-call")
        pid = held_pid(f"{ws}/childq")
        machine.wait_until_succeeds(
            db + f"\"select 1 from messages where session_id='{sid}' and content='DONE-DELEGQ-TEST'\" | grep -q 1",
            timeout=60)
        before = child_row(db, "CHILDQ-TEST")
        machine.succeed(f"systemctl restart {unit}")
        wait_dashboard()
        wait_step("CHILDQ-TEST", "wait-handed-over", timeout=120)
        machine.succeed(f"kill -0 {pid}")
        client("send", sid, "DELEGQR-TEST", child_q)
        wait_step("DELEGQR-TEST", "after-tool", timeout=60)
        refused = machine.succeed(
            db + f"\"select content from messages where session_id='{sid}' and role='tool' and content like '%Not dispatched%'\"")
        print(refused)
        assert before["subagent_id"] in refused and "running again" in refused, refused
        machine.succeed(f"touch {ws}/childq.release")
        wait_step("CHILDQ-TEST", "after-tool", timeout=120)
        # One child: its first run and its continued run, no third.
        assert record("CHILDQ-TEST") == ["tool-call", "wait-handed-over", "after-tool"], record("CHILDQ-TEST")
        assert machine.succeed(f"cat {ws}/childq.count").split() == ["q"]
        assert child_row(db, "CHILDQ-TEST")["subagent_id"] == before["subagent_id"]

    print(machine.succeed(
        "grep -i 'drain\\|startup resume\\|auto-continue\\|turn finished\\|Interrupt requested\\|auto-resume\\|automatic resume\\|async delegation' ${hermesHome}/logs/agent.log || true"
    ))
  '';
}
