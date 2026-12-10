"""Unit tests of omp_resume (run at build, ./package.nix). Fixtures follow the
entries omp 18.20 writes (checked against real transcripts and the VM test)."""
import json
import os
import tempfile
import unittest

import omp_resume as o

ABORT = {"role": "assistant", "content": [], "stopReason": "aborted", "errorMessage": "Request was aborted"}


def msg(role, **kw):
    return {"type": "message", "message": {"role": role, **kw}}


def text(role, t, **kw):
    return msg(role, content=[{"type": "text", "text": t}], **kw)


ERROR = {"role": "assistant", "content": [], "stopReason": "error", "errorMessage": "429 rate limited"}
INTERRUPTED = {"role": "assistant", "content": [], "stopReason": "aborted", "errorMessage": o.INTERRUPTED_TURN_ERROR}


def call(name, id_="c1", **args):
    return msg("assistant", content=[{"type": "toolCall", "id": id_, "name": name, "arguments": args}],
               stopReason="toolUse")


def result(name, t, id_="c1", is_error=False, **details):
    return msg("toolResult", toolCallId=id_, toolName=name, content=[{"type": "text", "text": t}],
               details=details or None, isError=is_error)


def exit_(kind="signal", pending=None, at="2026-12-10T09:00:00.000Z"):
    """pending: tool names, or (name, args, id) triples."""
    d = {"reason": "sigterm", "kind": kind, "recordedAt": at}
    if pending:
        d["pendingToolCalls"] = [{"toolName": n} if isinstance(n, str) else {"toolName": n[0], "args": n[1], "toolCallId": n[2]}
                                 for n in pending]
    return {"type": "custom", "customType": "session_exit", "data": d}


def delivery(job, status="completed"):
    return {"type": "custom_message", "customType": "async-result",
            "content": f"<system-notice>\nBackground job {job} has {status}.\n",
            "details": {"jobs": [{"jobId": job, "status": status}]}}


def bg(job, type_="eval", id_="c2"):
    return result(type_, f"Backgrounded as job {job}", id_=id_, **{"async": {"state": "running", "jobId": job, "type": type_}})


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.path = os.path.join(self.dir, ".omp/profiles/afk/agent/sessions/-w/s.jsonl")
        os.makedirs(os.path.dirname(self.path))

    def write(self, entries, path=None):
        with open(path or self.path, "w") as f:
            f.write(json.dumps({"type": "session", "id": "x"}, separators=(",", ":")) + "\n")
            for e in entries:
                # compact, as omp writes it (read_entries prefilters on that)
                f.write(json.dumps(e, separators=(",", ":")) + "\n")

    def assess(self, entries):
        self.write(entries)
        return o.assess(self.path)

    # ---- idle

    def test_finished_turn_then_signal_is_idle(self):
        s = self.assess([text("user", "hi"), text("assistant", "done", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "idle")

    def test_finished_turn_then_killed_is_idle(self):
        s = self.assess([text("user", "hi"), text("assistant", "done", stopReason="stop")])
        self.assertEqual(s["mode"], "idle")

    def test_quit_on_purpose_is_idle(self):
        s = self.assess([text("user", "LONG"), call("bash"), exit_(kind="normal")])
        self.assertEqual(s["mode"], "idle")

    def test_empty_session_is_idle(self):
        self.assertEqual(self.assess([])["mode"], "idle")

    def test_delivered_and_waited_jobs_are_idle(self):
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), call("eval", "c3"), bg("bg_2", id_="c3"),
                         delivery("bg_1"),
                         call("wait", "c4"), result("wait", "## Completed (1)\n\n### bg_2 [eval] — completed", id_="c4"),
                         text("assistant", "ok", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_jobs_of_an_earlier_process_are_not_lost_now(self):
        # bg_1 died with process 1 long ago; process 2 finished its turn and was stopped
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), text("assistant", "ok", stopReason="stop"),
                         exit_(), text("user", "next"), text("assistant", "ok", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    # ---- busy

    def test_tool_running_at_signal_stop(self):
        s = self.assess([text("user", "LONG"), call("eval"), exit_(pending=["eval"]),
                         result("eval", "Command aborted"), msg(**ABORT)])
        self.assertEqual(s["mode"], "busy")
        self.assertIn("eval", s["reasons"][0])

    def test_model_streaming_at_signal_stop(self):
        s = self.assess([text("user", "think hard"), exit_(), msg(**ABORT)])
        self.assertEqual(s["mode"], "busy")

    def test_killed_mid_tool(self):
        s = self.assess([text("user", "LONG"), call("eval")])
        self.assertEqual(s["mode"], "busy")
        self.assertIn("killed", s["reasons"][0])

    def test_killed_after_earlier_signal_stop(self):
        s = self.assess([text("user", "a"), text("assistant", "ok", stopReason="stop"), exit_(),
                         text("user", "LONG"), call("eval")])
        self.assertEqual(s["mode"], "busy")

    def test_background_job_running_at_stop(self):
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), text("assistant", "waiting", stopReason="stop"),
                         exit_()])
        self.assertEqual(s["mode"], "busy")
        self.assertEqual([j[0] for j in s["jobs"]], ["bg_1"])

    def test_subagent_running_at_stop_and_its_transcript(self):
        entries = [text("user", "go"), call("task"), bg("LongSub", "task"),
                   text("assistant", "waiting", stopReason="stop"), exit_(at="2026-12-10T09:00:00.000Z")]
        self.write(entries)
        sub = self.path[:-len(".jsonl")]
        os.makedirs(sub)
        self.write([text("user", "task"), call("eval"), exit_(pending=["eval"]), result("eval", "aborted"),
                    msg(**ABORT)], os.path.join(sub, "LongSub.jsonl"))
        self.write([text("user", "task"), text("assistant", "done", stopReason="stop"), exit_(kind="normal")],
                   os.path.join(sub, "Finished.jsonl"))
        s = o.assess(self.path)
        self.assertEqual(s["mode"], "busy")
        self.assertEqual([x[0] for x in s["subagents"]], ["LongSub"])
        n = o.notice(s, self.path, o.plan(s))
        self.assertIn("LongSub", n)
        self.assertTrue(n.startswith(o.NOTICE_TAG))

    # ---- Dave stopped it himself before the restart (B1): a finished turn, nothing to go on with

    def test_esc_during_tool_then_sigterm_is_idle(self):
        s = self.assess([text("user", "rm stuff"), call("bash", command="rm -rf build"),
                         result("bash", "Command aborted", is_error=True), msg(**ABORT), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_esc_during_streaming_then_sigterm_is_idle(self):
        s = self.assess([text("user", "think"), msg(**ABORT), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_provider_error_waiting_then_sigterm_is_idle(self):
        s = self.assess([text("user", "go"), msg(**ERROR), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_esc_during_tool_then_sigkill_is_idle(self):
        s = self.assess([text("user", "rm stuff"), call("bash", command="rm -rf build"),
                         result("bash", "Command aborted", is_error=True), msg(**ABORT)])
        self.assertEqual(s["mode"], "idle", s)

    def test_esc_with_old_subagent_transcripts_is_idle(self):
        # an earlier subagent left mid-task, but Dave's Esc ended the root's turn: nothing is revived
        self.write([text("user", "go"), call("task", tasks=[{"task": "x"}]), result("task", "aborted", is_error=True),
                    msg(**ABORT), exit_()])
        sub = self.path[:-len(".jsonl")]
        os.makedirs(sub)
        self.write([text("user", "x"), call("bash", command="make deploy")], os.path.join(sub, "Sub.jsonl"))
        self.assertEqual(o.assess(self.path)["mode"], "idle")

    def test_a_turn_an_earlier_restart_cut_off_stays_busy(self):
        # the recovery record (a restart's) is not Dave's Esc
        s = self.assess([text("user", "go"), call("eval", code="x"), result("eval", "unknown", is_error=True),
                         msg(**INTERRUPTED), exit_()])
        self.assertEqual(s["mode"], "busy", s)

    # ---- never re-run what changes things on its own (B2)

    def test_root_bash_in_flight_at_sigterm_resumes_without_replay(self):
        s = self.assess([text("user", "push"), call("bash", command="git push origin main"),
                         exit_(pending=[("bash", {"command": "git push origin main"}, "c1")]),
                         result("bash", "Command aborted", is_error=True), msg(**ABORT)])
        self.assertEqual(s["mode"], "busy")
        self.assertEqual(o.plan(s), "resume")
        n = o.notice(s, self.path, "resume")
        self.assertIn("git push origin main", n)
        self.assertIn("WITHOUT continuing", n)

    def test_root_killed_mid_bash_resumes_without_replay(self):
        # SIGKILL/OOM: no exit record; `--restore` would run the call again
        s = self.assess([text("user", "deploy"), call("bash", command="./deploy.sh")])
        self.assertEqual(s["mode"], "busy")
        self.assertEqual([c["name"] for c in s["replay"]], ["bash"])
        self.assertEqual(o.plan(s), "resume")
        self.assertIn("./deploy.sh", o.notice(s, self.path, "resume"))

    def test_root_killed_mid_eval_after_an_earlier_restore_resumes(self):
        s = self.assess([text("user", "a"), text("assistant", "ok", stopReason="stop"), exit_(),
                         text("user", "LONG"), call("eval", code="open('x','w')")])
        self.assertEqual(s["mode"], "busy")
        self.assertEqual(o.plan(s), "resume")

    def test_root_killed_mid_read_restores(self):
        s = self.assess([text("user", "look"), call("read", path="/etc/hosts"), call("grep", "c2", pattern="x")])
        self.assertEqual(s["mode"], "busy")
        self.assertEqual(o.plan(s), "restore")
        self.assertIn("may have continued", o.notice(s, self.path, "restore"))

    def test_lsp_rename_is_not_read_only(self):
        self.assertTrue(o.read_only({"name": "lsp", "args": {"action": "hover"}}))
        self.assertFalse(o.read_only({"name": "lsp", "args": {"action": "rename"}}))
        self.assertFalse(o.read_only({"name": "edit", "args": {}}))
        self.assertFalse(o.read_only({"name": "todo", "args": {}}))
        self.assertFalse(o.read_only({"name": "read", "args": {"path": "mcp://x/run"}}))
        self.assertTrue(o.read_only({"name": "read", "args": {"path": "/etc/hosts"}}))

    def test_schemes_anywhere_in_args_are_not_read_only(self):
        # grep/glob/ast_grep take `paths` (a list): a scheme in any string, at any depth, counts
        self.assertFalse(o.read_only({"name": "grep", "args": {"pattern": "x", "paths": ["/w", "mcp://srv/run"]}}))
        self.assertFalse(o.read_only({"name": "glob", "args": {"paths": "https://example.com/x"}}))
        self.assertFalse(o.read_only({"name": "ast_grep", "args": {"pat": "x", "opts": {"roots": [["skill://a"]]}}}))
        self.assertFalse(o.read_only({"name": "find", "args": {"path": "/w", "query": "artifact://1"}}))
        self.assertTrue(o.read_only({"name": "grep", "args": {"pattern": "a|b", "paths": ["/w/a", "/w/b"]}}))
        self.assertTrue(o.read_only({"name": "ast_grep", "args": {"pat": "f($A)", "paths": ["src"]}}))

    def test_pdf_member_reads_are_not_read_only(self):
        # `doc.pdf:p2-img0.png` renders the page in a headless browser (omp tools/read-pdf.ts)
        self.assertFalse(o.read_only({"name": "read", "args": {"path": "/w/doc.pdf:p2-img0.png"}}))
        self.assertFalse(o.read_only({"name": "read", "args": {"path": "/w/Doc.PDF:page-1.png"}}))
        self.assertTrue(o.read_only({"name": "read", "args": {"path": "/w/doc.pdf"}}))
        self.assertTrue(o.read_only({"name": "read", "args": {"path": "/w/doc.pdf", "sel": "2"}}))

    def subagent_case(self, sub_entries):
        self.write([text("user", "go"), call("task", tasks=[{"task": "sub"}]), bg("LongSub", "task"),
                    text("assistant", "waiting", stopReason="stop"), exit_(at="2026-12-10T09:00:00.000Z")])
        sub = self.path[:-len(".jsonl")]
        os.makedirs(sub)
        self.write(sub_entries, os.path.join(sub, "LongSub.jsonl"))
        return o.assess(self.path)

    def test_subagent_mid_bash_is_not_revived(self):
        s = self.subagent_case([text("user", "task"), call("bash", command="rm -rf /data/old"),
                                exit_(pending=[("bash", {"command": "rm -rf /data/old"}, "c1")]),
                                result("bash", "aborted", is_error=True), msg(**INTERRUPTED)])
        self.assertEqual(s["mode"], "busy")
        self.assertEqual(o.plan(s), "resume")
        n = o.notice(s, self.path, "resume")
        self.assertIn("not revived: re-run it if still needed", n)
        self.assertIn("rm -rf /data/old", n)

    def test_subagent_killed_mid_eval_is_not_revived(self):
        s = self.subagent_case([text("user", "task"), call("eval", code="await Bun.sleep(600000)")])
        self.assertEqual(o.plan(s), "resume")

    # ---- subagents `--restore` would revive whatever their age (2nd review: BLOCKER 1, MAJOR 2)

    def old_sub(self, name, entries, age=86400, sub=None):
        sub = sub or self.path[:-len(".jsonl")]
        os.makedirs(sub, exist_ok=True)
        p = os.path.join(sub, name + ".jsonl")
        self.write(entries, p)
        t = o.iso_ts("2026-12-10T09:00:00.000Z") - age
        os.utime(p, (t, t))
        return p

    def root_streaming_at_second_restart(self):
        """The VM test's `busy` session after restart #1 (resumed, LongSub not revived, its bash left
        mid-call) and then restart #2 while the root streams its answer to the notice."""
        self.write([text("user", "SUBTASK go"), call("task", tasks=[{"task": "sub"}]), bg("LongSub", "task"),
                    text("assistant", "waiting", stopReason="stop"), exit_(at="2026-12-10T08:00:00.000Z"),
                    text("user", "[restart] This session was interrupted ..."),
                    exit_(at="2026-12-10T09:00:00.000Z"), msg(**ABORT)])

    def test_old_subagent_mid_bash_blocks_restore_at_second_restart(self):
        self.root_streaming_at_second_restart()
        self.old_sub("LongSub", [text("user", "task"), call("bash", command="touch ~/longtool.started"),
                                 exit_(pending=[("bash", {"command": "touch ~/longtool.started"}, "c1")],
                                       at="2026-12-10T08:00:00.000Z"),
                                 result("bash", "aborted", is_error=True), msg(**INTERRUPTED)])
        s = o.assess(self.path)
        self.assertEqual(s["mode"], "busy", s)
        self.assertEqual([(x[0], x[2], x[4]) for x in s["subagents"]], [("LongSub", True, False)])
        self.assertEqual(o.plan(s), "resume")
        n = o.notice(s, self.path, "resume")
        self.assertIn("earlier stop", n)
        self.assertIn("longtool.started", n)

    def test_old_subagent_killed_mid_eval_blocks_restore(self):
        # no exit record at all (SIGKILL long ago), nested two levels down
        self.root_streaming_at_second_restart()
        self.old_sub("Inner", [text("user", "t"), call("eval", code="open('x','w')")],
                     sub=os.path.join(self.path[:-len(".jsonl")], "Outer", "Mid"))
        s = o.assess(self.path)
        self.assertEqual([x[0] for x in s["subagents"]], ["Inner"])
        self.assertEqual(o.plan(s), "resume")

    def test_old_subagent_mid_read_still_restores(self):
        self.root_streaming_at_second_restart()
        self.old_sub("ReadSub", [text("user", "t"), call("read", path="/w/a")])
        s = o.assess(self.path)
        self.assertEqual(o.plan(s), "restore")

    def test_reopened_subagent_after_normal_exit_counts(self):
        # ended normally, then reopened (new messages after the exit) and cut off mid-bash: omp revives it
        self.root_streaming_at_second_restart()
        self.old_sub("Reopened", [text("user", "t"), text("assistant", "done", stopReason="stop"),
                                  exit_(kind="normal", at="2026-12-10T07:00:00.000Z"),
                                  text("user", "more"), call("bash", command="git push")], age=0)
        s = o.assess(self.path)
        self.assertEqual([(x[0], x[2]) for x in s["subagents"]], [("Reopened", True)])
        self.assertEqual(o.plan(s), "resume")

    def test_tombstoned_backup_advisor_and_finished_subagents_do_not_count(self):
        self.root_streaming_at_second_restart()
        bash = [text("user", "t"), call("bash", command="rm -rf x")]
        self.old_sub("Killed", bash)
        open(self.path[:-len(".jsonl")] + "/Killed.jsonl.tombstone", "w").close()
        self.old_sub("Old.bak", bash)
        self.old_sub("__advisor", bash)
        self.old_sub("__advisor.reviewer", bash)
        self.old_sub("Done", [text("user", "t"), call("bash", command="x"), result("bash", "ok"),
                              text("assistant", "done", stopReason="stop")])
        self.old_sub("Quit", bash + [exit_(kind="normal")])
        s = o.assess(self.path)
        self.assertEqual(s["subagents"], [], s)
        self.assertEqual(o.plan(s), "restore")

    def test_restorable_mirrors_omp(self):
        p = os.path.join(self.dir, "r.jsonl")

        def r(es):
            self.write(es, p)
            return o.restorable(o.read_entries(p))
        ents = lambda es: es
        self.assertTrue(r(ents([text("user", "go")])))
        self.assertFalse(r(ents([text("user", "go"), text("assistant", "ok", stopReason="stop")])))
        self.assertTrue(r(ents([text("user", "go"), msg(**INTERRUPTED)])))
        self.assertFalse(r(ents([text("user", "go"), msg(**INTERRUPTED), exit_(kind="normal")])))
        # omp: a normal exit after the tail ends it, pending calls or not (hasRestorableTurn returns first)
        self.assertFalse(r(ents([text("user", "go"), call("bash"), exit_(kind="normal", pending=["bash"])])))
        self.assertTrue(r(ents([text("user", "go"), call("bash"), exit_(kind="signal", pending=["bash"])])))
        self.assertFalse(r(ents([text("user", "go"), call("bash"), exit_(kind="normal")])))
        self.assertFalse(r(ents([call("bash"), result("bash", "x", is_error=True), msg(**ABORT), exit_()])))
        self.assertFalse(r(ents([text("user", "go"), msg(**ABORT), result("bash", "x")])))
        # an exit record omp cannot read (no recordedAt) is no exit: the tail decides
        bad = {"type": "custom", "customType": "session_exit", "data": {"reason": "x", "kind": "normal"}}
        self.assertTrue(r(ents([text("user", "go"), bad])))

    def test_subagent_mid_read_is_revived(self):
        s = self.subagent_case([text("user", "task"), call("read", path="/w/a"),
                                exit_(pending=[("read", {"path": "/w/a"}, "c1")]),
                                result("read", "aborted", is_error=True), msg(**INTERRUPTED)])
        self.assertEqual(o.plan(s), "restore")
        self.assertIn("the restore revives it", o.notice(s, self.path, "restore"))

    # ---- what runs (resume, m7)

    def run_resume(self, entries, stdin=""):
        import io
        self.write(entries)
        calls = []
        old = (o.os.execvp, o.sys.stdin, os.environ.get("XDG_STATE_HOME"))
        o.os.execvp = lambda f, argv: calls.append(argv)
        o.sys.stdin = io.StringIO(stdin)
        os.environ["XDG_STATE_HOME"] = self.dir
        try:
            rc = o.resume(self.path)
        finally:
            o.os.execvp, o.sys.stdin = old[0], old[1]
            if old[2] is None:
                del os.environ["XDG_STATE_HOME"]
            else:
                os.environ["XDG_STATE_HOME"] = old[2]
        return rc, calls

    def test_idle_waits_for_enter_then_resumes(self):
        rc, calls = self.run_resume([text("user", "hi"), text("assistant", "done", stopReason="stop"), exit_()], "\n")
        self.assertEqual(calls, [["afk", f"--resume={self.path}"]])

    def test_idle_dismissed_starts_nothing(self):
        rc, calls = self.run_resume([text("user", "hi"), text("assistant", "done", stopReason="stop"), exit_()], "")
        self.assertEqual((rc, calls), (0, []))
        os.environ["XDG_STATE_HOME"] = self.dir
        try:
            self.assertIn(self.path, o.dismissed_since(0))
        finally:
            del os.environ["XDG_STATE_HOME"]

    def test_busy_with_a_write_resumes_with_the_notice(self):
        rc, calls = self.run_resume([text("user", "deploy"), call("bash", command="./deploy.sh")])
        self.assertEqual(calls[0][0], "afk")
        self.assertIn(f"--resume={self.path}", calls[0])
        self.assertNotIn("--restore", calls[0])

    def test_busy_read_only_restores(self):
        rc, calls = self.run_resume([text("user", "look"), call("read", path="/etc/hosts")])
        self.assertEqual(calls[0][-2:], ["--restore", self.path])

    def test_session_id_resumes_as_before(self):
        calls = []
        old = o.os.execvp
        o.os.execvp = lambda f, argv: calls.append(argv)
        try:
            o.main(["omp-resume", "01a25fad"])
        finally:
            o.os.execvp = old
        self.assertEqual(calls, [["omp", "--resume=01a25fad"]])

    # ---- harness

    def test_harness(self):
        self.assertEqual(o.harness("/h/.omp/profiles/afk/agent/sessions/-w/s.jsonl"), ["afk"])
        self.assertEqual(o.harness("/h/.omp/profiles/x/agent/sessions/-w/s.jsonl"), ["omp", "--profile=x"])
        self.assertEqual(o.harness("/h/.omp/agent/sessions/-w/s.jsonl"), ["omp"])

    # ---- miss check

    def test_saved_sessions(self):
        cfg = os.path.join(self.dir, "session.json")
        with open(cfg, "w") as f:
            json.dump({"workspaces": [{"tabs": [{"panes": {
                "1": {"cwd": "/w", "agent_session": {"agent": "omp", "kind": "path", "value": "/a.jsonl"}},
                "2": {"cwd": "/w"}}}]}]}, f)
        self.assertEqual(o.saved_sessions(cfg), {"/a.jsonl": "/w"})
        self.assertIsNone(o.saved_sessions(os.path.join(self.dir, "none.json")))

    def check_case(self, server, unit=None, live=(), up=3600.0):
        cfg = os.path.join(self.dir, "session.json")
        os.makedirs(os.path.join(self.dir, "w"), exist_ok=True)
        gone = os.path.join(self.dir, "gone.jsonl")
        here = os.path.join(self.dir, "here.jsonl")
        nodir = os.path.join(self.dir, "nodir.jsonl")
        for p in (here, nodir):
            open(p, "w").close()
        pane = lambda v, cwd: {"cwd": cwd, "agent_session": {"agent": "omp", "kind": "path", "value": v}}
        with open(cfg, "w") as f:
            json.dump({"workspaces": [{"tabs": [{"panes": {
                "1": pane(here, os.path.join(self.dir, "w")), "2": pane(gone, os.path.join(self.dir, "w")),
                "3": pane(nodir, os.path.join(self.dir, "removed"))}}]}]}, f)
        old = (o.herdr_server, o.proc_age, o.open_sessions, os.environ.get("XDG_STATE_HOME"))
        o.herdr_server = lambda: server
        o.proc_age = lambda pid, uptime: up
        o.open_sessions = lambda: set(live)
        os.environ["XDG_STATE_HOME"] = self.dir
        try:
            return o.check(cfg, grace=600, unit_state=lambda: unit), here
        finally:
            o.herdr_server, o.proc_age, o.open_sessions = old[:3]
            if old[3] is None:
                del os.environ["XDG_STATE_HOME"]
            else:
                os.environ["XDG_STATE_HOME"] = old[3]

    def test_check_gone_sessions_are_unrecoverable_not_missed(self):
        r, here = self.check_case((1, 3600.0))
        self.assertEqual((r["sessions"], r["unrecoverable"], r["missed"], r["which"]), (3, 2, 1, [here]))

    def test_check_live_or_dismissed_is_not_missed(self):
        r, here = self.check_case((1, 3600.0), live=[os.path.join(self.dir, "here.jsonl")])
        self.assertEqual(r["missed"], 0)
        os.environ["XDG_STATE_HOME"] = self.dir
        try:
            o.log({"session": here, "mode": "dismissed"})
        finally:
            del os.environ["XDG_STATE_HOME"]
        r, _ = self.check_case((1, 3600.0))
        self.assertEqual(r["missed"], 0)

    def test_check_no_server(self):
        ok = {"ActiveState": "inactive", "Result": "success", "ExecMainStartTimestampMonotonic": "123"}
        failed = {"ActiveState": "failed", "Result": "exit-code", "ExecMainStartTimestampMonotonic": "123"}
        never = {"ActiveState": "inactive", "Result": "success", "ExecMainStartTimestampMonotonic": "0"}
        self.assertEqual(self.check_case(None, unit=ok)[0]["missed"], 0)  # Dave stopped it
        self.assertEqual(self.check_case(None, unit=failed)[0]["missed"], 1)
        self.assertEqual(self.check_case(None, unit=never)[0]["missed"], 1)
        self.assertEqual(self.check_case(None, unit=None)[0]["missed"], 1)
        self.assertEqual(self.check_case(None, unit=failed, up=60.0)[0]["missed"], 0)  # still booting


if __name__ == "__main__":
    unittest.main()
