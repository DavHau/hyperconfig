"""Unit tests of omp_resume (run at build, ./package.nix). Fixtures follow the
entries omp 18.20 writes (checked against real transcripts and the VM test)."""
import json
import os
import shutil
import tempfile
import unittest

import omp_resume as o

# Dave's Esc (omp's USER_INTERRUPT_LABEL)
ABORT = {"role": "assistant", "content": [], "stopReason": "aborted", "errorMessage": "Interrupted by user"}
# omp's dispose on a signal aborting a model call (no reason)
REASONLESS = {"role": "assistant", "content": [], "stopReason": "aborted", "errorMessage": "Request was aborted"}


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

    def test_finished_with_old_undelivered_jobs_is_idle(self):
        # the dongle shape: a turn started subagents and ended; later turns (Dave's prompts) finished with a
        # final reply; a restart notice (a new process) took the session back up, it finished everything and
        # stopped. The old jobs never delivered, but nothing was waiting for them.
        s = self.assess([text("user", "go"), call("task"), bg("IdentifyLog", "task"),
                         text("assistant", "spawned", stopReason="stop"),
                         text("user", "next?"), call("eval", "c3"), bg("bg_9", id_="c3"),
                         call("task", "c4"), bg("InfraCheck", "task", id_="c4"),
                         text("assistant", "CI failed, InfraCheck is on it", stopReason="stop"),
                         text("user", o.NOTICE_TAG + " This session was interrupted ..."),
                         call("eval", "c5"), bg("bg_1", id_="c5"), text("assistant", "checked", stopReason="stop"),
                         delivery("bg_1"), call("todo", "c6"), result("todo", "33/33 done", id_="c6"),
                         text("assistant", "Everything on the list is done", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_job_of_an_earlier_turn_still_pending_is_busy(self):
        # a turn started a deploy job and ended; Dave asked how it goes and got an answer: the job's delivery
        # would still wake the session (omp wakes it for any job its process owns), so it was working
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), text("assistant", "deploying, will report", stopReason="stop"),
                         text("user", "how is it going?"), text("assistant", "still running", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "busy", s)
        self.assertEqual([j[0] for j in s["jobs"]], ["bg_1"])

    def test_restored_turn_jobs_survive_the_restore_notice(self):
        # --restore: the restore record, the restored turn starts bg_1, then the notice (same process) and
        # a turn waiting for it: busy at the next stop
        s = self.assess([text("user", "look"), call("read", path="/x"), exit_(pending=["read"]),
                         msg(**INTERRUPTED), result("read", "x"), call("eval", "c3"), bg("bg_1", id_="c3"),
                         text("assistant", "started bg_1, waiting", stopReason="stop"),
                         text("user", o.NOTICE_TAG + " ... has just been resumed with `--restore`: ..."),
                         text("assistant", "bg_1 is running, waiting for it", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "busy", s)

    def test_two_restores_in_a_row(self):
        head = [text("user", "look"), call("read", path="/x"), exit_(pending=["read"]), msg(**INTERRUPTED),
                result("read", "x"), call("eval", "c3"), bg("bg_1", id_="c3"), text("assistant", "w", stopReason="stop"),
                text("user", o.NOTICE_TAG + " ... `--restore` ..."), call("read", "c4", path="/y")]
        # the second restore's turn starts bg_1 again and waits: busy
        s = self.assess(head + [exit_(pending=["read"]), msg(**INTERRUPTED), result("read", "y", id_="c4"),
                                call("eval", "c5"), bg("bg_1", id_="c5"), text("assistant", "waiting", stopReason="stop"),
                                exit_()])
        self.assertEqual(s["mode"], "busy", s)
        # bg_1 of the first restore process died at the second restore, which finished: idle
        s = self.assess(head + [exit_(pending=["read"]), msg(**INTERRUPTED), result("read", "y", id_="c4"),
                                text("assistant", "all done", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_resume_notice_after_a_restore_record_of_an_earlier_process_resets(self):
        # restore record, its turn starts bg_1, killed; the next restart resumes (no record) and its notice
        # comes from a new process: bg_1 died
        s = self.assess([text("user", "look"), call("read", path="/x"), exit_(pending=["read"]),
                         msg(**INTERRUPTED), result("read", "x"), call("eval", "c3"), bg("bg_1", id_="c3"),
                         text("assistant", "waiting", stopReason="stop"),
                         text("user", o.NOTICE_TAG + " ... resumed WITHOUT re-running anything ..."),
                         text("assistant", "bg_1 is lost; redone, all finished", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_waiting_on_a_job_of_the_last_turn_is_busy(self):
        # the last turn started a job and ended waiting for its delivery (omp would wake it): working
        s = self.assess([text("user", "old"), call("task"), bg("Old", "task"), text("assistant", "ok", stopReason="stop"),
                         text("user", "deploy it"), call("eval", "c3"), bg("bg_7", id_="c3"),
                         text("assistant", "deploy running in bg_7, I'll report when it finishes", stopReason="stop"),
                         exit_()])
        self.assertEqual(s["mode"], "busy", s)
        self.assertEqual(sorted(j[0] for j in s["jobs"]), ["Old", "bg_7"])
        self.assertIn("waiting", s["reasons"][0])

    def test_waiting_on_a_job_a_delivery_turn_started_is_busy(self):
        # a delivery woke the session, its turn started another job and ended waiting: still the last turn
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), text("assistant", "waiting", stopReason="stop"),
                         delivery("bg_1"), call("eval", "c3"), bg("bg_2", id_="c3"),
                         text("assistant", "next step running", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "busy", s)
        self.assertEqual([j[0] for j in s["jobs"]], ["bg_2"])

    def test_steer_during_the_turn_keeps_its_jobs(self):
        # Dave typed while the model was working (a steer, not a new turn): the turn's job still counts
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), text("user", "also check x"),
                         text("assistant", "waiting for bg_1", stopReason="stop"), exit_()])
        self.assertEqual(s["mode"], "busy", s)

    def test_esc_after_starting_a_job_is_idle(self):
        s = self.assess([text("user", "go"), call("eval"), bg("bg_1"), msg(**ABORT), exit_()])
        self.assertEqual(s["mode"], "idle", s)

    def test_jobs_before_a_restart_notice_died_with_that_process(self):
        # a restart (killed, no exit record) then the notice's turn: the earlier jobs are gone
        s = self.assess([text("user", "go"), call("eval"), bg("bg_5"), text("assistant", "waiting", stopReason="stop"),
                         text("user", o.NOTICE_TAG + " interrupted"), text("assistant", "bg_5 is lost, re-ran it: done",
                                                                          stopReason="stop"), exit_()])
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

    def test_signal_in_the_first_model_call_is_busy(self):
        # no exit record (no assistant message yet), only the dispose's abort tail (the VM test's roothang)
        s = self.assess([text("user", "ROOTHANG go"), msg(**REASONLESS)])
        self.assertEqual(s["mode"], "busy", s)
        # Esc there is Dave's: idle
        self.assertEqual(self.assess([text("user", "go"), msg(**ABORT)])["mode"], "idle")
        # a later turn has an exit record: the abort tail after it is handled as before
        s = self.assess([text("user", "a"), text("assistant", "ok", stopReason="stop"), text("user", "think"),
                         exit_(), msg(**REASONLESS)])
        self.assertEqual(s["mode"], "busy", s)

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
        self.assertIn("WITHOUT re-running anything", n)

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

    def run_resume(self, entries, stdin="", patched_afk=True):
        import io
        self.write(entries)
        calls = []
        old = (o.os.execvp, o.sys.stdin, os.environ.get("XDG_STATE_HOME"), o.afk_no_blind_replay)
        o.os.execvp = lambda f, argv: calls.append(argv)
        o.sys.stdin = io.StringIO(stdin)
        o.afk_no_blind_replay = lambda: patched_afk
        os.environ["XDG_STATE_HOME"] = self.dir
        try:
            rc = o.resume(self.path)
        finally:
            o.os.execvp, o.sys.stdin, o.afk_no_blind_replay = old[0], old[1], old[3]
            if old[2] is None:
                del os.environ["XDG_STATE_HOME"]
            else:
                os.environ["XDG_STATE_HOME"] = old[2]
        return rc, calls

    def test_idle_resumes_at_once_without_a_notice(self):
        # no Enter, nothing read from the terminal, no hook: loaded and idle, no turn
        os.environ.pop("OMP_RESUME_NOTICE", None)
        rc, calls = self.run_resume([text("user", "hi"), text("assistant", "done", stopReason="stop"), exit_()])
        self.assertEqual(calls, [["afk", f"--resume={self.path}"]])
        self.assertNotIn("OMP_RESUME_NOTICE", os.environ)

    def test_esc_stopped_resumes_idle_without_a_notice(self):
        os.environ.pop("OMP_RESUME_NOTICE", None)
        rc, calls = self.run_resume([text("user", "rm"), call("bash", command="rm -rf b"),
                                     result("bash", "Command aborted", is_error=True), msg(**ABORT), exit_()])
        self.assertEqual(calls, [["afk", f"--resume={self.path}"]])
        self.assertNotIn("OMP_RESUME_NOTICE", os.environ)

    def busy_run(self, entries, patched_afk=True):
        hook = os.path.join(self.dir, "hook.ts")
        open(hook, "w").close()
        old = o.NOTICE_HOOK
        o.NOTICE_HOOK = hook
        try:
            rc, calls = self.run_resume(entries, patched_afk=patched_afk)
            return calls, os.environ.pop("OMP_RESUME_NOTICE", None), hook
        finally:
            o.NOTICE_HOOK = old

    def test_busy_with_a_write_restores_under_afk(self):
        # afk's patched omp replays no call that changes things: --restore, the subagents come back
        calls, n, hook = self.busy_run([text("user", "deploy"), call("bash", command="./deploy.sh")])
        self.assertEqual(calls, [["afk", f"--hook={hook}", "--restore", self.path]])
        self.assertIn("./deploy.sh", n)
        self.assertIn("was NOT run again", n)
        self.assertIn("continue the work", n)

    def test_busy_with_a_write_under_an_afk_without_the_patch_resumes(self):
        # an afk on PATH that is not afk.nix's build (no marker): the read-only rule, nothing replays
        calls, n, hook = self.busy_run([text("user", "deploy"), call("bash", command="./deploy.sh")],
                                       patched_afk=False)
        self.assertEqual(calls, [["afk", f"--hook={hook}", f"--resume={self.path}"]])
        self.assertIn("WITHOUT re-running anything", n)

    def test_afk_marker_is_read_from_the_afk_on_path(self):
        bindir = os.path.join(self.dir, "bin")
        os.makedirs(bindir)
        afk = os.path.join(bindir, "afk")
        old_path = os.environ.get("PATH", "")
        os.environ["PATH"] = bindir
        try:
            self.assertFalse(o.afk_no_blind_replay())  # no afk at all
            with open(afk, "wb") as f:
                f.write(b"#!/bin/sh\nexec omp \"$@\"\n")
            os.chmod(afk, 0o755)
            self.assertFalse(o.afk_no_blind_replay())
            with open(afk, "wb") as f:
                f.write(b"#!/bin/sh\n# " + o.AFK_MARKER + b"\nexec omp \"$@\"\n")
            self.assertTrue(o.afk_no_blind_replay())
        finally:
            os.environ["PATH"] = old_path

    def test_busy_with_a_write_resumes_with_the_notice_under_bare_omp(self):
        p = os.path.join(self.dir, ".omp/agent/sessions/-w/s.jsonl")
        os.makedirs(os.path.dirname(p))
        self.path = p
        calls, n, hook = self.busy_run([text("user", "deploy"), call("bash", command="./deploy.sh")])
        self.assertEqual(calls, [["omp", f"--hook={hook}", f"--resume={self.path}"]])
        self.assertIn("WITHOUT re-running anything", n)

    def test_afk_subagent_mid_bash_is_revived_with_its_job(self):
        s = self.subagent_case([text("user", "task"), call("bash", command="rm -rf /data/old"),
                                exit_(pending=[("bash", {"command": "rm -rf /data/old"}, "c1")]),
                                result("bash", "aborted", is_error=True), msg(**INTERRUPTED)])
        self.assertEqual(o.plan(s, ["afk"], safe=True), "restore")
        self.assertEqual(o.plan(s, ["afk"]), "resume")  # an afk without the patch
        n = o.notice(s, self.path, "restore", safe_restore=True)
        self.assertIn("revived: it continues its own transcript", n)
        self.assertIn("job `LongSub`", n)
        self.assertIn("revived: its subagent continues, wait for it", n)
        self.assertNotIn("not revived", n)

    def test_afk_subagent_waiting_for_its_backgrounded_eval_is_revived(self):
        # its eval auto-backgrounded (bg_1), its turn ended waiting; the restart killed the job: afk's omp
        # revives it (told the job is lost), so its result still reaches the parent
        s = self.subagent_case([text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                                text("assistant", "waiting", stopReason="stop"), exit_()])
        self.assertEqual([(x[0], x[2]) for x in s["subagents"]], [("LongSub", True)])
        n = o.notice(s, self.path, o.plan(s, ["afk"], safe=True), safe_restore=True)
        self.assertIn("revived: its subagent continues, wait for it", n)

    def test_subagent_whose_job_a_wait_settled_is_not_revived(self):
        # the wait's snapshot rows carry `id`, not `jobId`: settled, the run finished
        waited = result("wait", "done", id_="c3", op="wait", jobs=[{"id": "bg_1", "status": "completed"}])
        s = self.subagent_case([text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                                call("wait", id_="c3"), waited, text("assistant", "done", stopReason="stop"),
                                exit_()])
        self.assertEqual([x[0] for x in s["subagents"] if x[2]], [])

    def test_subagent_that_failed_after_its_job_is_not_revived(self):
        s = self.subagent_case([text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                                text("assistant", "boom", stopReason="error"), exit_()])
        self.assertEqual([x[0] for x in s["subagents"] if x[2]], [])

    def test_subagent_whose_yield_is_parked_behind_its_job_is_revived(self):
        s = self.subagent_case([text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                                call("yield", id_="c3"), result("yield", "ok", id_="c3"),
                                text("assistant", "standing by", stopReason="stop"), exit_()])
        self.assertEqual([x[0] for x in s["subagents"] if x[2]], ["LongSub"])

    def test_proc_kill_settles_the_job(self):
        killed = result("write", "cancelled", id_="c4",
                        proc={"op": "cancel", "jobs": [], "cancelled": [{"id": "bg_1", "status": "cancelled"}]})
        s = self.subagent_case([text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                                call("write", id_="c4"), killed, text("assistant", "ok", stopReason="stop"), exit_()])
        self.assertEqual([x[0] for x in s["subagents"] if x[2]], [])

    def test_every_subagent_of_a_task_call_counts(self):
        spawned = result("task", "Spawned", id_="c5", **{
            "async": {"state": "running", "jobId": "B1", "type": "task"},
            "progress": [{"id": "B1", "status": "running", "task": "one"},
                         {"id": "B2", "status": "running", "task": "two"}]})
        p = os.path.join(self.dir, "r.jsonl")
        self.write([text("user", "fan out"), call("task", id_="c5"), spawned, delivery("B1"),
                    text("assistant", "waiting", stopReason="stop"), exit_()], p)
        self.assertEqual([j[0] for j in o.lost_jobs(o.read_entries(p))], ["B2"])

    def test_task_jobs_carry_their_agent_id(self):
        # Worker's job id collided (Worker-1); Worker-2 is another agent of the same kind
        one = result("task", "Spawned", id_="c5", **{
            "async": {"state": "running", "jobId": "Worker-1", "type": "task"},
            "progress": [{"id": "Worker", "status": "running", "task": "one"}]})
        two = result("task", "Spawned", id_="c6", **{
            "async": {"state": "running", "jobId": "Worker-2", "type": "task"},
            "progress": [{"id": "Worker-2", "status": "running", "task": "two"}]})
        p = os.path.join(self.dir, "r.jsonl")
        self.write([text("user", "fan out"), call("task", id_="c5"), one, call("task", id_="c6"), two,
                    text("assistant", "waiting", stopReason="stop"), exit_()], p)
        jobs = o.lost_jobs(o.read_entries(p))
        self.assertEqual([(j[0], j[3]) for j in jobs], [("Worker-1", "Worker"), ("Worker-2", "Worker-2")])
        state = {"mode": "busy", "reasons": [], "jobs": jobs, "pending": [], "replay": [],
                 "subagents": [("Worker", p, True, [], True), ("Worker-2", p, False, [], True)]}
        n = o.notice(state, p, "restore", safe_restore=True)
        self.assertIn("`Worker-1`: one (revived", n)
        self.assertIn("`Worker-2`: two (lost", n)

    def test_normal_exit_loses_nothing(self):
        p = os.path.join(self.dir, "r.jsonl")
        self.write([text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                    text("assistant", "waiting", stopReason="stop"), exit_(kind="normal")], p)
        self.assertEqual(o.lost_jobs(o.read_entries(p)), [])

    def test_two_stops_in_a_row_keep_the_lost_job(self):
        entries = [text("user", "task"), call("eval", code="sleep"), bg("bg_1"),
                   text("assistant", "waiting", stopReason="stop"), exit_(), exit_()]
        p = os.path.join(self.dir, "r.jsonl")
        self.write(entries, p)
        self.assertEqual([j[0] for j in o.lost_jobs(o.read_entries(p))], ["bg_1"])

    def test_isolated_subagent_is_not_revived(self):
        init = {"type": "session_init", "task": "t", "tools": [], "isolated": True}
        s = self.subagent_case([init, text("user", "task"), call("bash", command="make")])
        self.assertEqual([(x[0], x[2]) for x in s["subagents"]], [("LongSub", False)])
        n = o.notice(s, self.path, "restore", safe_restore=True)
        self.assertIn("not revived: re-run it if still needed", n)
        self.assertIn("lost: not running any more", n)

    def test_busy_read_only_restores_with_the_notice(self):
        calls, n, hook = self.busy_run([text("user", "look"), call("read", path="/etc/hosts")])
        self.assertEqual(calls, [["afk", f"--hook={hook}", "--restore", self.path]])
        self.assertTrue(n.startswith(o.NOTICE_TAG))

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

    def test_check_live_is_not_missed(self):
        r, here = self.check_case((1, 3600.0), live=[os.path.join(self.dir, "here.jsonl")])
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
