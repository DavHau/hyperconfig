# Restart durability of the real gateway unit (hermes-agent-<user>.service)
# on hermes 1.0 (modules/core/patches/hermes-restart-durability-v1.patch,
# with this module's defaults: agent.restart_auto_continue,
# delegation.auto_resume, terminal.background_restart_safe). One agent
# chats over a fake ntfy server (./fake-ntfy.py, the upstream ntfy
# platform plugin) with a scripted model (./fake-llm.py):
#  (a) a background subagent running when the unit is restarted continues
#      in its own conversation (same child session), its cut-off model call
#      made again with no "your run was stopped" turn, and its result
#      reaches the chat;
#  (b) a chat turn running at the restart continues by itself, once;
#  (c) a running background job survives the restart and its output is
#      delivered when it ends;
#  (d) after a SIGKILL mid-turn the turn continues and a follow-up message
#      is answered (upstream: the session waits for /discard);
#  (e) a one-shot `hermes chat -Q --query-file` whose turn runs tools keeps
#      its turn through the restart's drain (the drain's socket cut is not
#      taken for the client's death) and exits 0 with the turn's reply;
#  (f) a one-shot whose turn outlives the drain waits for the gateway,
#      continues the turn once and exits 0
#      (patches/hermes-oneshot-restart-durable.patch);
#  (g) two background subagents, each inside a long foreground command,
#      through a gateway restart: the commands are handed over, not killed,
#      each child continues its own turn (no "your run was stopped" turn),
#      gets its command's output, finishes its next step, and each result
#      reaches the parent once; the command's side effect happened once;
#  (h) the same through a restart of the whole container (the commands
#      die with it): each child resumes from its transcript after the boot,
#      learns its command was killed, checks the side effect instead of
#      repeating it, and finishes (patches/hermes-restart-durability-v2.patch).
#      The gateway stops before the agent's user manager (agents.nix), so
#      no command is killed, or refused by a dead user bus, under a child
#      that does not know of the shutdown;
#  (i) a finished subagent its parent continued by hand, inside a long
#      command, while another process holds state.db's write lock through
#      the whole gateway restart: it resumes by itself, its command ran once
#      and its result reaches the parent once
#      (patches/hermes-store-contention.patch with
#      patches/hermes-continued-subagent-auto-resume.patch).
#  (k) a reply with two commands, restarted during the first: the first is
#      handed over, the second, which never started, is named in the
#      child's note, not refused, and runs once
#      (patches/hermes-interrupted-call-names.patch).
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
            "shutdown-error" # put in place by subtest (j)
          ];
          agent.restart_drain_timeout = 10;
        };
      };
    };

    systemd.tmpfiles.rules = [
      # the v2 subtests' side effects (one line per run of a child's long command)
      "d /var/lib/hermes-v2-effects 0755 ${user} users - -"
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
    import datetime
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

    def titled(goal):
        # completion messages of a continued child (a unit of its own) that carry its original goal as the title
        return int(machine.succeed(
            db + f"\"select count(*) from messages where role = 'user' and content like '%TASK 1/1: {goal}%'\"").strip() or 0)

    def untitled():
        # the title resumed runs once had, in any conversation or live transcript
        rows = int(machine.succeed(db + "\"select count(*) from messages where content like '%[continuing the run%'\"").strip() or 0)
        return rows + int(machine.succeed(
            "{ grep -rlF '[continuing the run' ${hermesHome}/cache/delegation/live || true; } | wc -l").strip())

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

    with subtest("execute_code's python runs outside the unit's cgroup, without the user bus"):
        # patches/hermes-code-kernel-scope.patch
        inject("KERNEL-CELL please")
        wait_reply("KERNEL-IN hermes-fg-[0-9]*-[0-9a-f]*.scope bus False")
        machine.succeed("pgrep -u ${user} -xf 'sleep 777'")

    with subtest("what execute_code started in a session of its own ends with the gateway"):
        # before the next start, whose sweep would stop it too
        machine.succeed(f"systemctl stop {unit}")
        machine.wait_until_fails("pgrep -u ${user} -xf 'sleep 777'", timeout=30)
        machine.succeed(f"systemctl start {unit}")
        machine.wait_for_unit(unit)
        subscribed()

    # Set up the three kinds of work, then restart once.
    inject("BG-JOB please")
    machine.wait_until_succeeds("pgrep -u ${user} -f 'sleep 150'", timeout=90)
    wait_reply("ok after tool")
    bg = bg_pid()
    print("bg job cgroup:", machine.succeed(f"cat /proc/{bg}/cgroup"))

    inject("DELEGATE-SLOW please")
    machine.wait_until_succeeds(f"grep -q CHILD-SLOW {llm_log}", timeout=120)
    machine.wait_until_succeeds(f"test $(grep -c . {out_log}) -ge 4", timeout=90)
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
        machine.wait_until_succeeds(f"grep -q 'child done' {llm_log}", timeout=300)
        # its interrupted model call was simply made again: no "your run was stopped" turn
        # (delegation.resume_in_place, patches/hermes-restart-durability-v2.patch)
        assert llm_count("Your run was stopped") == stopped0, llm_count("Your run was stopped")
        after = machine.succeed(db + "\"select id from sessions where source='subagent'\"").split()
        assert after == child_sessions, (child_sessions, after)
        # The parent's turn on the completion notice (the scripted model
        # echoes it).
        wait_reply("ASYNC DELEGATION BATCH COMPLETE", timeout=180)
        machine.wait_until_succeeds(
            db + "\"select group_concat(state) from resumable_subagents\" | grep -qx completed", timeout=120)
        # titled by its task in the message and in the live transcript of the continued run
        assert titled("CHILD-SLOW: wait for release") == 1
        logs = machine.succeed("grep -rh '^goal: ' ${hermesHome}/cache/delegation/live").splitlines()
        assert len(logs) == 2 and all("CHILD-SLOW: wait for release" in line for line in logs), logs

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

    def oneshot(name, query):
        """Start `hermes chat -Q --query-file` as the agent's user (a unit, as headless runs are)."""
        machine.succeed(f"echo '{query}' > /tmp/{name}.q && chmod 644 /tmp/{name}.q")
        machine.succeed(
            f"systemd-run --unit={name} --uid=${user} -p WorkingDirectory=/tmp "
            f"/run/current-system/sw/bin/sh -c '/run/current-system/sw/bin/hermes chat -Q --yolo "
            f"--query-file /tmp/{name}.q > /tmp/{name}.out 2>&1 < /dev/null; "
            f"echo exit=$? >> /tmp/{name}.out'")

    def oneshot_done(name, timeout=300):
        machine.wait_until_succeeds(f"grep -q '^exit=' /tmp/{name}.out", timeout=timeout)
        out = machine.succeed(f"cat /tmp/{name}.out")
        print(out)
        return out

    def turns_started():
        return int(machine.succeed("grep -c TURN-SLOW ${llmDir}/started.log || true").strip() or 0)

    with subtest("(e) one-shot running tools: its turn survives the drain, exit 0"):
        machine.succeed("rm -f ${llmDir}/release-turn ${llmDir}/ticks")
        gone0 = int(machine.succeed("grep -c 'client_gone.*action=interrupt' ${hermesHome}/logs/agent.log || true").strip() or 0)
        oneshot("os-e", "TOOL-LOOP please")
        machine.wait_until_succeeds("test \"$(grep -c tick ${llmDir}/ticks 2>/dev/null)\" -ge 2", timeout=120)
        sigterms = machine.succeed("grep -c 'Received SIGTERM' ${hermesHome}/logs/agent.log || true").strip()
        machine.succeed(f"systemctl restart --no-block {unit}")
        machine.wait_until_succeeds(
            f"test $(grep -c 'Received SIGTERM' ${hermesHome}/logs/agent.log) -gt {sigterms}", timeout=30)
        machine.succeed("touch ${llmDir}/release-turn")
        out = oneshot_done("os-e")
        # Normally the turn ends inside the 10 s drain ("turn done"); on a slow runner it may outlive
        # it and be continued ("RESUMED-TURN"). Either way: exit 0 and no client_gone interrupt.
        assert "exit=0" in out and ("turn done" in out or "RESUMED-TURN" in out), out
        gone = int(machine.succeed("grep -c 'client_gone.*action=interrupt' ${hermesHome}/logs/agent.log || true").strip() or 0)
        assert gone == gone0, "the drain's socket cut stopped the one-shot's turn"
        # The stopped gateway exits 1 (upstream: a signal stop asks the supervisor to revive it), so
        # the unit passes through "failed" within this --no-block restart: poll, as (d) does.
        machine.wait_until_succeeds(f"systemctl is-active {unit}", timeout=120)
        subscribed()

    with subtest("(f) one-shot whose turn outlives the drain: continued once after the restart, exit 0"):
        machine.succeed("rm -f ${llmDir}/release-turn")
        n0 = turns_started()
        resumed0 = llm_count("RESUMED-TURN")
        oneshot("os-f", "TURN-SLOW one-shot")
        machine.wait_until_succeeds(f"test $(grep -c TURN-SLOW ${llmDir}/started.log) -gt {n0}", timeout=120)
        machine.succeed(f"systemctl restart {unit}")  # returns once the old gateway is gone
        machine.succeed("touch ${llmDir}/release-turn")
        out = oneshot_done("os-f")
        assert "exit=0" in out and "RESUMED-TURN" in out, out
        assert "Continuing the interrupted turn after the gateway restart (1/3)" in out, out
        assert llm_count("RESUMED-TURN") == resumed0 + 1, (resumed0, llm_count("RESUMED-TURN"))

    # hermes-restart-durability-v2: two background subagents, each in a long foreground command, through a
    # gateway restart (g) and then a restart of the whole container (h).
    effects = "/var/lib/hermes-v2-effects"

    def fg_started(n):
        return int(machine.succeed(f"grep -c '^FG-{n}$' ${llmDir}/started.log || true").strip() or 0)

    def child_rows(needle):
        return int(machine.succeed(
            db + f"\"select count(*) from messages m join sessions s on s.id = m.session_id "
                 f"where s.source = 'subagent' and m.content like '%{needle}%'\"").strip() or 0)

    def parent_results(n):
        # the parent's rows carrying child n's final result (its completion notice)
        return int(machine.succeed(
            db + f"\"select count(*) from messages m join sessions s on s.id = m.session_id "
                 f"where s.source != 'subagent' and m.role = 'user' and m.content like '%WORKER-{n} FINISHED%'\"").strip() or 0)

    def handed_count():
        return int(machine.succeed(
            "grep -c 'foreground command handed over at shutdown' ${hermesHome}/logs/agent.log || true").strip() or 0)

    def side_effects(n):
        return machine.succeed(f"cat {effects}/side-{n} 2>/dev/null || true").split()

    def run_two_workers(label, restart):
        machine.succeed(f"rm -f ${llmDir}/release-fg {effects}/side-1 {effects}/side-2")
        started_at = float(machine.succeed("date +%s").strip())
        handed0 = handed_count()
        stopped0, notices0 = llm_count("Your run was stopped"), {n: parent_results(n) for n in (1, 2)}
        started0 = {n: fg_started(n) for n in (1, 2)}
        inject(f"DELEGATE-TWO {label}")
        for n in (1, 2):
            machine.wait_until_succeeds(f"test $(grep -c '^FG-{n}$' ${llmDir}/started.log) -gt {started0[n]}", timeout=180)
            machine.wait_until_succeeds(f"grep -qx side-{n} {effects}/side-{n}", timeout=120)
        pids = {n: machine.succeed(f"pgrep -u ${user} -f 'side-{n} >> {effects}' | head -1").strip() for n in (1, 2)}
        restart()
        return stopped0, notices0, pids, started_at, handed0

    def assert_workers_done(stopped0, notices0, started_at):
        try:
            _assert_workers_done(stopped0, notices0, started_at)
        except Exception:
            # the driver streams only the first boot's journal: show the second's state on failure
            print(machine.succeed("tail -n 150 ${hermesHome}/logs/agent.log | cut -c1-400 || true"))
            print(machine.succeed(db + "\"select subagent_id, state, stop_cause, substr(record_json, 1, 300) from resumable_subagents\" || true"))
            print(machine.succeed("ls -la ${hermesHome}/logs/process-output/ || true"))
            print(machine.succeed("grep WORKER- ${llmDir}/requests.log | cut -c1-900 || true"))
            print(machine.succeed(
                db + "\"select m.session_id, m.id, m.role, m.active, m.finish_reason, "
                     "substr(replace(m.content, char(10), char(32)), 1, 140), substr(m.tool_calls, 1, 80) "
                     "from messages m join sessions s on s.id = m.session_id where s.source = 'subagent' order by m.id\" || true"))
            raise

    def _assert_workers_done(stopped0, notices0, started_at):
        for n in (1, 2):
            retry(lambda _last, n=n: parent_results(n) > notices0[n], timeout=datetime.timedelta(seconds=600))
        # a late duplicate would come with the next notice: wait for both workers' rows, then compare
        for n in (1, 2):
            # each child's result reaches the parent exactly once
            assert parent_results(n) == notices0[n] + 1, (n, notices0[n], parent_results(n))
            # its side effect happened once: never repeated, even where the restart killed the command
            assert side_effects(n) == [f"side-{n}"], (n, side_effects(n))
        assert llm_count("Your run was stopped") == stopped0, "a synthetic 'you were stopped' turn was sent"
        for n in (1, 2):
            # the continued turn is the stored one: the child's brief is its only user row (not written again),
            # and the continue's placeholder goal never reached the transcript
            briefs = int(machine.succeed(
                db + f"\"select count(*) from messages m join sessions s on s.id = m.session_id where s.source = 'subagent' "
                     f"and m.role = 'user' and m.active = 1 and m.content like 'WORKER-{n}: run the long command%' "
                     f"and m.session_id in (select m2.session_id from messages m2 where m2.tool_calls like '%side-{n} >> %'"
                     f" and m2.timestamp > {started_at})\"").strip() or 0)
            assert briefs == 1, (n, briefs)
            # its result is titled by its task, not by the fact that a restart interrupted it
            assert titled(f"WORKER-{n}: run the long command") == notices0[n] + 1, n
        assert untitled() == 0, "a resumed subagent lost its title"

    with subtest("(g) gateway restart: both children's long commands keep running and their results come back"):
        def gateway_restart():
            machine.succeed(f"systemctl restart {unit}")
            machine.wait_for_unit(unit)
            subscribed()
        stopped0, notices0, pids, started_at, handed0 = run_two_workers("gw", gateway_restart)
        for n, pid in pids.items():
            machine.succeed(f"kill -0 {pid}")  # the command was not killed by the restart
        # it ran in the foreground (not a background job from the start) and was handed over at the stop
        assert handed_count() == handed0 + 2, (handed0, handed_count())
        machine.succeed("touch ${llmDir}/release-fg")
        assert_workers_done(stopped0, notices0, started_at)
        # the long commands' own output was delivered: the children saw FG-<n>-DONE from the handed-over process
        for n in (1, 2):
            assert child_rows(f"FG-{n}-DONE") >= 1, n
            assert child_rows(f"FG-{n}-DONE rerun") == 0, "re-ran a command that survived"

    with subtest("(h) container restart: children resume from state, the lost command is not repeated blindly"):
        def container_restart():
            machine.shutdown()
            # the nspawn driver caches the first boot's leader pid (get_systemd_process, a cached_property)
            # and its readiness: forget both, or every command after the restart nsenters a dead pid
            machine.__dict__.pop("get_systemd_process", None)
            with machine._notify_lock:
                machine._notify_ready = False
                machine._notify_leader_pid = None
            machine.start()
            machine.wait_for_unit("fake-llm.service")
            machine.wait_for_unit("fake-ntfy.service")
            machine.wait_for_unit(unit)
            subscribed()
        # the commands die with the container; Hermes reports them killed and never re-runs them by itself.
        # The scripted model then checks the side effect before doing the rest (`grep -qx || echo`): this
        # proves Hermes repeated nothing silently, not what a real model would decide.
        assert "user@${toString uid}.service" in machine.succeed(f"systemctl show -P After {unit}").split()
        stopped0, notices0, _, started_at, handed0 = run_two_workers("ct", container_restart)
        # The gateway was told first and handed both commands over; the user manager killed them after it.
        assert handed_count() == handed0 + 2, (handed0, handed_count())
        for lost in ("terminated by signal 15", "Failed to connect to user scope bus"):
            assert child_rows(lost) == 0, f"a child took the shutdown for its command's own result: {lost}"
        machine.succeed("touch ${llmDir}/release-fg")
        assert_workers_done(stopped0, notices0, started_at)

    with subtest("(i) continued by hand, state.db locked through the restart: resumes by itself, nothing lost or repeated"):
        machine.succeed(f"rm -f ${llmDir}/release-fg {effects}/side-3")
        sid = machine.succeed(
            db + "\"select subagent_id from resumable_subagents where state='completed' "
                 "order by created_at desc limit 1\"").strip()
        assert sid, "no finished child to continue"
        before, handed0 = parent_results(3), handed_count()
        inject(f"CONTINUE-BY-HAND {sid}")
        machine.wait_until_succeeds(f"grep -qx side-3 {effects}/side-3", timeout=180)
        # another process takes the write lock and keeps it until the new gateway is starting
        machine.succeed(
            "systemd-run --unit=busy-store --uid=${user} /run/current-system/sw/bin/sh -c "
            "'(echo \"BEGIN IMMEDIATE;\"; echo \"select 1;\"; while [ ! -e /tmp/free-store ]; do sleep 0.2; done; "
            "echo \"ROLLBACK;\") | /run/current-system/sw/bin/sqlite3 -cmd \".timeout 60000\" ${hermesHome}/state.db'")
        machine.wait_until_fails(
            "sqlite3 -cmd '.timeout 100' ${hermesHome}/state.db 'BEGIN IMMEDIATE; ROLLBACK;'", timeout=60)
        machine.succeed(f"systemctl stop {unit}")
        machine.succeed(f"systemctl start --no-block {unit}")
        machine.succeed("sleep 5; touch /tmp/free-store")
        machine.wait_until_succeeds(f"systemctl is-active {unit}", timeout=180)
        subscribed()
        machine.succeed("touch ${llmDir}/release-fg")
        try:
            retry(lambda _last: parent_results(3) > before, timeout=datetime.timedelta(seconds=600))
            assert parent_results(3) == before + 1, (before, parent_results(3))
            assert side_effects(3) == ["side-3"], side_effects(3)
            calls = int(machine.succeed(
                db + "\"select count(*) from messages m join sessions s on s.id = m.session_id "
                     "where s.source = 'subagent' and m.active = 1 and m.tool_calls like '%side-3 >> %'\"").strip())
            assert calls == 1, f"the command's request is stored {calls} times"
            briefs = int(machine.succeed(
                db + "\"select count(*) from messages m join sessions s on s.id = m.session_id "
                     "where s.source = 'subagent' and m.active = 1 and m.role = 'user' "
                     "and m.content like '%WORKER-3: run the long command%'\"").strip())
            assert briefs == 1, briefs
            assert child_rows("FG-3-DONE") >= 1, "the command's output never reached the child"
            assert child_rows("FG-3-DONE rerun") == 0, "re-ran a command that survived"
        except Exception:
            print("handed over:", handed_count() - handed0)
            print(machine.succeed("tail -n 200 ${hermesHome}/logs/agent.log | cut -c1-400 || true"))
            print(machine.succeed(db + "\"select subagent_id, state, stop_cause, substr(record_json, 1, 1500) from resumable_subagents\" || true"))
            print(machine.succeed("grep WORKER-3 ${llmDir}/requests.log | cut -c1-900 || true"))
            raise

    with subtest("(j) a child that ends as an error through the shutdown is resumed; one that failed by itself is not"):
        machine.succeed(f"rm -f ${llmDir}/release-fg {effects}/side-4")
        machine.succeed(
            "runuser -u ${user} -- mkdir -p ${hermesHome}/plugins/shutdown-error",
            "ln -s ${./shutdown-error.py} ${hermesHome}/plugins/shutdown-error/__init__.py",
            "ln -s ${pkgs.writeText "plugin.yaml" "name: shutdown-error\nversion: 1.0.0\ndescription: test\n"} "
            "${hermesHome}/plugins/shutdown-error/plugin.yaml",
            f"systemctl restart {unit}")
        machine.wait_for_unit(unit)
        subscribed()

        def told(text):
            # the parent's messages that carry *text*
            return int(machine.succeed(
                db + f"\"select count(*) from messages m join sessions s on s.id = m.session_id "
                     f"where s.source != 'subagent' and m.role = 'user' and m.content like '%{text}%'\"").strip() or 0)

        try:
            inject("DELEGATE-ERR-4")
            machine.wait_until_succeeds(f"grep -qx side-4 {effects}/side-4", timeout=180)
            inject("DELEGATE-ERR-5")
            # its own failure reaches the parent at once
            retry(lambda _last: told("after shutdown (WORKER-5)") > 0, timeout=datetime.timedelta(seconds=180))
            machine.succeed(f"systemctl restart {unit}")
            machine.wait_for_unit(unit)
            subscribed()
            machine.succeed(f"grep -qx raised {effects}/raised-4")  # the run did end as an error
            machine.succeed("touch ${llmDir}/release-fg")
            retry(lambda _last: parent_results(4) > 0, timeout=datetime.timedelta(seconds=600))
            machine.succeed("sleep 1")
            # one result, no error report beside it, nothing done twice
            assert parent_results(4) == 1, parent_results(4)
            assert told("after shutdown (WORKER-4)") == 0, "the parent got an error report, too"
            assert side_effects(4) == ["side-4"], side_effects(4)
            # the same text, but its own failure: told once, run once
            assert told("after shutdown (WORKER-5)") == 1, told("after shutdown (WORKER-5)")
            assert machine.succeed(f"cat {effects}/runs-5").split() == ["run"]
        except Exception:
            print(machine.succeed("tail -n 200 ${hermesHome}/logs/agent.log | cut -c1-400 || true"))
            print(machine.succeed(db + "\"select subagent_id, state, stop_cause, substr(record_json, 1, 1500) from resumable_subagents\" || true"))
            raise

    with subtest("(k) a command still queued at the restart is named to the child and may be made again"):
        machine.succeed(f"rm -f ${llmDir}/release-fg {effects}/side-6 {effects}/second-6")
        handed0, fenced0 = handed_count(), child_rows("are fenced")
        inject("DELEGATE-QUEUE")
        machine.wait_until_succeeds(f"grep -qx side-6 {effects}/side-6", timeout=180)
        machine.succeed(f"systemctl restart {unit}")
        machine.wait_for_unit(unit)
        subscribed()
        machine.fail(f"test -e {effects}/second-6")  # it was queued, and Hermes does not run it by itself
        machine.succeed("touch ${llmDir}/release-fg")
        try:
            retry(lambda _last: parent_results(6) > 0, timeout=datetime.timedelta(seconds=600))
            assert handed_count() == handed0 + 1, (handed0, handed_count())
            assert child_rows("terminal was not started") >= 1, "the second command was not queued"
            assert side_effects(6) == ["side-6"], side_effects(6)
            second = machine.succeed(f"cat {effects}/second-6 2>/dev/null || true").split()
            assert second == ["second-6"], f"the queued command ran {len(second)} times"
            assert child_rows("are fenced") == fenced0, "a call that never started was fenced"
        except Exception:
            print(machine.succeed("tail -n 200 ${hermesHome}/logs/agent.log | cut -c1-400 || true"))
            print(machine.succeed("grep WORKER-6 ${llmDir}/requests.log | cut -c1-900 || true"))
            raise
  '';
}
