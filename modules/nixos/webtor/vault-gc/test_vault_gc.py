"""The rules of vault_gc.py without Webtor: a fake record and a fake API."""
import contextlib
import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import vault_gc as g

A, B, C = "a" * 40, "b" * 40, "c" * 40
UNITS = ["podman-webtor.service", "dubd.service"]
FILE = '/A Film "cut" bytes=9.mkv'      # thp()'s file, as Webtor lists it


def thp(h, end=True, host="webtor.example", bytes_=50 * 10**6, seconds=600.0, edge="torrent-web-seeder",
        source="external", role="free", url="/x"):
    """torrent-http-proxy's two lines as the container writes them."""
    base = f'Host="{host}" InfoHash={h} Path="/A Film \\"cut\\" bytes=9.mkv" URL="{url}"'
    if not end:
        return f'[torrent-http-proxy] time="t" level=info msg="location resolved" {base} duration=0 location=127.0.0.1'
    return (f'[torrent-http-proxy] time="t" level=info msg="request served successfully" {base} bytes={bytes_} '
            f'domain=webtor.example downstream_blocked=0.1 duration={seconds} edge={edge} infohash={h} '
            f'path="/x" rate= referer= role={role} session_id=s source={source} status=206 ttfb=0.1')


class World:
    """Time, the journal and Webtor's vault."""

    def __init__(self, *films, days=30):
        self.now, self.days = 1.8e9, days
        self.vault = {h: 10**10 for h in films}
        self.rows, self.hole, self.canary_ok, self.canary_logged, self.down = [], False, True, True, False
        self.released, self.pledged, self.refuse, self.lose_answer = [], [], False, False
        self.sizes = {g.file_key(FILE): 10**10}
        self.st = g.new_state(self.now)
        self.tick()

    # Webtor
    def films(self):
        if self.down:
            raise self.down if isinstance(self.down, g.Problem) else g.Problem("down")
        return dict(self.vault)

    def release(self, h):
        self.released.append(h)
        del self.vault[h]
        if self.lose_answer:
            raise g.Problem("no answer")

    def pledge(self, h, timeout=15):
        if self.refuse:
            raise g.Problem("422")
        self.pledged.append(h)
        self.vault[h] = 10**10

    def videos(self, h):
        if self.sizes is None:
            raise g.Problem("no list")
        return self.sizes

    def canary(self, h, nonce):
        if not self.canary_ok:
            raise g.Problem("canary refused")
        if self.canary_logged:
            url = f"/{h}/x?download=true&token=T&{g.MARK}={nonce}"
            self.say(thp(h, end=False, url=url))
            self.say(thp(h, bytes_=65536, seconds=0.1, url=url))
            # the export's own probe
            self.say(thp(h, end=False, host="127.0.0.1"))
            self.say(thp(h, host="127.0.0.1", bytes_=20, seconds=0.0))

    # the journal
    def say(self, message, at=None):
        self.rows.append((self.now if at is None else at, message))

    def read(self, unit, cursor):
        if unit != UNITS[0]:
            return [], "c", False
        rows, self.rows, hole, self.hole = self.rows, [], self.hole, False
        return [(t, e) for t, e in ((t, g.parse(m)) for t, m in rows) if e], "c", hole

    # time
    def tick(self):
        g.tick(self.st, UNITS, self, self.now, self.read)

    def track(self):
        """As the program's `track`: with the last look."""
        self.tick()
        if g.last_look(self.st):
            with contextlib.suppress(g.Problem):
                g.prove(self.st, UNITS, self, self.read, wait=1, patience=0)

    def pass_days(self, n, gc=True):
        """Runs of `track` around every full hour, a run a day; the run's problems. Somebody
        always plays something that is not in the vault."""
        problems = []
        for _ in range(round(n)):
            for _ in range(24):
                self.now += 3000
                self.tick()
                self.now += 600
                self.track()
            self.say(thp("f" * 40, bytes_=10**9))
            if gc:
                problems.append(self.gc())
        return [p for p in problems if p]

    def gc(self):
        self.tick()
        try:
            with mock.patch("vault_gc.time.time", lambda: self.now):
                g.collect(self.st, UNITS, self, self.days, lambda s: None, self.read, wait=1, patience=0)
        except g.Problem as e:
            return str(e)
        return ""

    def play(self, h, **kw):
        self.say(thp(h, end=False))
        self.say(thp(h, **kw))
        self.tick()


@mock.patch("vault_gc.time.sleep", lambda s: None)
class Due(unittest.TestCase):
    def test_watched_yesterday_day_29_day_31(self):
        w = World(A, B, C)
        w.pass_days(28)
        w.play(A)                      # yesterday, seen on day 29
        self.assertEqual(w.pass_days(1), [])
        self.assertEqual(w.released, [])      # B and C at 29 days
        w.play(C)
        self.assertEqual(w.pass_days(2), [])
        self.assertEqual(w.released, [B])     # B at 31 days
        w.pass_days(27)                       # A at 30 days, C at 29
        self.assertEqual(sorted(w.released), [A, B])
        w.pass_days(3)
        self.assertEqual(sorted(w.released), [A, B, C])

    def test_never_watched_counts_from_the_day_it_was_stored(self):
        w = World(A)
        w.pass_days(20)
        w.vault[B] = 10**10
        w.pass_days(11)
        self.assertEqual(w.released, [A])
        w.pass_days(18)
        self.assertEqual(w.released, [A])
        w.pass_days(2)
        self.assertEqual(w.released, [A, B])

    def test_unknown_history_is_never_due_earlier(self):
        w = World(A)       # stored long before tracking began
        self.assertEqual(g.idle(w.st, A), 0)
        w.pass_days(29)
        self.assertEqual(w.released, [])

    def test_clock_jump_makes_nothing_due(self):
        w = World(A, B)
        w.pass_days(3)
        w.now += 400 * g.DAY
        self.assertEqual(w.gc(), "")
        w.now -= 800 * g.DAY
        self.assertEqual(w.gc(), "")
        w.now += 400 * g.DAY
        self.assertEqual(w.gc(), "")
        self.assertEqual(w.released, [])
        self.assertLess(g.idle(w.st, A), 4 * g.DAY)

    def test_an_outage_does_not_age_films(self):
        w = World(A)
        w.pass_days(20)
        w.now += 20 * g.DAY
        self.assertEqual(w.pass_days(5), [])
        self.assertEqual(w.released, [])

    def test_playing_now(self):
        w = World(A, B)
        w.pass_days(29)
        w.say(thp(A, end=False))        # still running: no end line
        w.now += 7200
        w.tick()
        w.st["clock"] += g.DAY - 7200
        w.st["opens"][A][0]["clock"] = w.st["clock"]
        w.gc()
        self.assertEqual(w.released, [B])

    def test_opened_a_moment_ago_and_a_dub_fetch(self):
        others = [f"{n:040x}" for n in range(5)]    # so that 3 due are no large share
        w = World(A, B, C, *others)
        w.pass_days(28)
        for h in others:
            w.play(h)
        w.pass_days(1)
        for _ in range(12):
            w.now += 7200
            w.tick()
        w.say(thp(A, end=False))
        w.say(thp(A, bytes_=1000, seconds=1))
        w.say(thp(B, end=False, host="127.0.0.1"))
        w.gc()
        self.assertEqual(w.released, [C])

    def test_a_killed_request_counts_as_played(self):
        w = World(A)
        w.pass_days(28)
        w.say(thp(A, end=False))
        w.pass_days(4)
        self.assertEqual(w.released, [])

    def test_opened_again_before_the_reaper(self):
        w = World(A, B)
        w.play(B)
        w.pass_days(30)
        w.vault[B] = 10**10
        self.assertIn(A, w.released)
        w.now += 600
        w.play(A)
        self.assertEqual(w.pledged, [A])
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_opened_again_a_day_later_but_before_the_reaper(self):
        w = World(A)
        w.pass_days(30)
        w.now += 86400 + 600
        for _ in range(12):
            w.st["clock"] += 7200
        w.st["last_tick"] = w.now
        w.play(A)
        self.assertEqual(w.pledged, [A])

    def test_after_the_reaper_only_a_playback_stores_it_again(self):
        for hours, play, kept in ((26.5, False, False), (26.5, True, True), (40, True, False)):
            w = World(A)
            w.pass_days(30)
            released = w.st["leaving"][A]["clock"]
            while w.st["clock"] - released < hours * 3600:
                w.now += 600
                w.track()
            if play:
                w.play(A)
            else:
                w.say(thp(A, bytes_=1000, seconds=0.1))
                w.tick()
            self.assertEqual(w.pledged, [A] if kept else [], hours)

    def test_a_failed_read_loses_no_playback(self):
        w = World(A)
        w.pass_days(29)
        for _ in range(12):
            w.now += 7200
            w.tick()
        w.say(thp("f" * 40, bytes_=10**9))
        w.tick()
        w.say(thp(A, end=False))
        w.say(thp(A, bytes_=10**9))
        fails = [True]

        def read(unit, cursor):
            """As journalctl: what is after the cursor, however often asked."""
            if unit == UNITS[1]:
                if fails:
                    fails.pop()
                    raise g.Problem("journalctl failed")
                return [], "c", False
            at = int(cursor) if cursor.isdigit() else 0
            return ([(t, e) for t, e in ((t, g.parse(m)) for t, m in w.rows[at:]) if e], str(len(w.rows)), False)
        g.collect(w.st, UNITS, w, 30, lambda s: None, read, wait=1, patience=5)
        self.assertEqual(fails, [])
        self.assertEqual(w.released, [])
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_a_look_after_the_removal_keeps_the_old_clock(self):
        w = World(A)
        w.pass_days(30)
        w.say(thp(A, end=False))
        w.say(thp(A, bytes_=1000, seconds=0.1, edge="srt2vtt"))
        w.tick()
        self.assertEqual(w.pledged, [A])
        self.assertGreater(g.idle(w.st, A), 29 * g.DAY)
        w.pass_days(1)
        self.assertEqual(w.released, [A, A])
        self.assertEqual(w.st["removed_items"], 1)

    def test_refused_pledge_does_not_stop_the_tracking(self):
        w = World(A, B)
        w.play(B)
        w.pass_days(29)
        w.play(B)
        w.pass_days(1)
        w.refuse = True
        w.play(A)
        self.assertIn("webtor_vault_gc_ok 0", g.metrics(w.st | {"gc": {"last": 1, "ok": True, "problem": ""}}, 30))
        before = w.st["clock"]
        w.pass_days(2, gc=False)
        self.assertGreater(w.st["clock"], before + g.DAY)
        self.assertEqual(w.st["leaving"], {})

    def test_lost_answer_is_still_counted(self):
        w = World(A)
        w.pass_days(29)
        w.lose_answer = True
        self.assertEqual(w.pass_days(1), ["no answer"])
        w.tick()
        w.tick()
        self.assertEqual((w.st["removed_items"], w.st["removed_bytes"]), (1, 10**10))

    def test_waiting_dub_job(self):
        w = World(A, B)
        w.pass_days(29)
        for _ in range(12):
            w.now += 7200
            w.say(f"INFO dubd: needs infohash={A}")
            w.tick()
        w.say(thp("f" * 40, bytes_=10**9))
        w.gc()
        self.assertEqual(w.released, [B])

    def test_last_film_of_the_vault_goes_too(self):
        w = World(A)     # the canary's own requests must not keep it
        self.assertEqual(w.pass_days(31), [])
        self.assertEqual(w.released, [A])

    def test_season_pack_is_one_film(self):
        w = World(A)
        w.pass_days(25)
        w.play(A)        # any episode: the same torrent
        w.pass_days(25)
        self.assertEqual(w.released, [])


@mock.patch("vault_gc.time.sleep", lambda s: None)
class Playback(unittest.TestCase):
    def since(self, *lines):
        w = World(A)
        w.pass_days(5, gc=False)
        for at, m in lines:
            w.say(m, w.now + at)
        w.now += 600
        w.tick()
        return g.idle(w.st, A) < g.DAY

    def test_real_playback(self):
        self.assertTrue(self.since((0, thp(A))))
        # a remux buffered fast, then paused
        self.assertTrue(self.since((0, thp(A, bytes_=3 * 10**8, seconds=20.0))))
        # a line that is no UTF-8
        self.assertTrue(self.since((0, list(thp(A).encode() + b"\xff"))))
        # a small episode, buffered in one go
        self.assertTrue(self.since((0, thp(A, bytes_=15 * 10**7, seconds=40.0))))
        # HLS in the browser: many small segments
        self.assertTrue(self.since(*[(6 * n, thp(A, bytes_=2 * 10**6, seconds=0.5, edge="content-transcoder"))
                                     for n in range(40)]))
        # the dubbed version
        self.assertTrue(self.since(*[(60 * n, f"INFO dubd: played infohash={A} bytes=9000000") for n in range(4)]))

    def test_not_playback(self):
        for line in (
            thp(A, bytes_=5 * 10**6, seconds=300.0),                # a trickle
            thp(A, bytes_=30 * 10**6, seconds=8.0),                 # a format check, a seek test
            thp(A, host="127.0.0.1:3340"),                          # an agent, dubd's fetch
            thp(A, host="10.235.0.1:3340"),
            thp(A, source="internal", host="127.0.0.1:8095"),       # the transcoder's own read
            thp(A, role="vault"),                                   # the vault storing
            thp(A, edge="srt2vtt"),
            thp(A, edge="content-prober-http"),
            thp(B),                                                 # another torrent
            f"INFO dubd: job 3: played infohash={A} bytes=1",
            f"[web-ui] GET /{A}/ bytes=999999999 duration=999",
        ):
            self.assertFalse(self.since((0, line)), line)
        # two short looks an hour apart are not one sitting
        self.assertFalse(self.since((0, thp(A, bytes_=15 * 10**6, seconds=5.0)),
                                    (3600, thp(A, bytes_=15 * 10**6, seconds=5.0))))

    def small(self, *lines, sizes=None, size=30 * 10**6):
        w = World(A, B)
        w.pass_days(5, gc=False)
        w.sizes = {g.file_key(FILE): size} if sizes is None else sizes
        for m in lines:
            w.say(m)
        w.now += 600
        w.tick()
        self.assertGreater(g.idle(w.st, B), 4 * g.DAY)
        return g.idle(w.st, A) < g.DAY

    def test_small_episode_buffered_at_once(self):
        whole = thp(A, bytes_=30 * 10**6, seconds=8.0)
        self.assertTrue(self.small(whole))
        # a very small one, watched for its 20 minutes
        self.assertTrue(self.small(thp(A, bytes_=15 * 10**6, seconds=1200.0), size=16 * 10**6))
        # half of it in several requests
        self.assertTrue(self.small(*[thp(A, bytes_=5 * 10**6, seconds=1.0)] * 3))
        # not: a probe of it, its subtitles, or the same bytes of a big file
        self.assertFalse(self.small(thp(A, bytes_=5 * 10**6, seconds=1.0)))
        self.assertFalse(self.small(thp(A, bytes_=30 * 10**6, seconds=1.0, edge="srt2vtt")))
        self.assertFalse(self.small(whole, size=10**9))
        # a file Webtor does not list: as its smallest video
        self.assertTrue(self.small(whole, sizes={"x": 40 * 10**6, "y": 10**9}))
        self.assertFalse(self.small(whole, sizes={"x": 10**9}))

    def test_small_episode_seen_by_the_daily_run_first(self):
        w = World(A, B)
        w.pass_days(5, gc=False)
        w.sizes = {g.file_key(FILE): 30 * 10**6}
        w.say(thp(A, bytes_=30 * 10**6, seconds=8.0))
        g.read_record(w.st, UNITS, w.read)      # as collect() does
        w.now += 600
        w.tick()
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_small_episode_before_another_sitting(self):
        # read in one go after an outage of the tracker
        w = World(A, B)
        w.pass_days(5, gc=False)
        w.sizes = {g.file_key(FILE): 30 * 10**6}
        w.say(thp(A, bytes_=30 * 10**6, seconds=8.0))
        w.now += 3600
        w.say(thp(A, bytes_=1000, seconds=1.0))
        w.now += 600
        w.tick()
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_unknown_sizes_count_as_played(self):
        w = World(A)
        w.pass_days(5, gc=False)
        w.sizes = None
        w.say(thp(A, bytes_=10**6, seconds=1.0))
        w.now += 600
        w.tick()
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_small_dub(self):
        line = f"INFO dubd: played infohash={A} bytes=9000000 job=7 of="
        self.assertTrue(self.small(line + "12000000"))
        self.assertFalse(self.small(line + "900000000"))
        self.assertFalse(self.small(line + "0"))
        # two dubs are not added up
        self.assertFalse(self.small(line + "20000000", line.replace("job=7", "job=8") + "20000000"))

    def test_no_file_name_is_kept(self):
        w = World(A)
        w.play(A, bytes_=10**6)
        self.assertNotIn("Film", json.dumps(w.st))

    def test_opened_in_nuvio(self):
        self.assertTrue(self.small(f"opened infohash={A}"))
        for other in (f"opened infohash={A} x", f"x opened infohash={A}", "opened infohash=", "recording what is opened"):
            self.assertFalse(self.small(other), other)

    def test_opened_outside_the_vault_is_no_playback(self):
        w = World(A)
        w.pass_days(5, gc=False)
        w.tick()        # reads pass_days' own last playback
        before = w.st["last_play"]
        w.say(f"opened infohash={B}")
        w.now += 600
        w.tick()
        self.assertEqual(w.st["last_play"], before)
        w.say(f"opened infohash={A}")
        w.now += 600
        w.tick()
        self.assertGreater(w.st["last_play"], before)

    def test_opened_in_nuvio_after_the_release(self):
        w = World(A)
        w.pass_days(30)
        self.assertEqual(w.released, [A])
        w.now += 7200
        w.tick()
        w.say(f"opened infohash={A}")
        w.tick()
        self.assertEqual(w.pledged, [A])
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_opened_in_nuvio_but_which(self):
        w = World(A, B)
        w.pass_days(29)
        w.say("opened infohash=unknown")
        self.assertIn("did not say which", " ".join(w.pass_days(2)))
        self.assertEqual(w.released, [])
        self.assertLess(g.idle(w.st, B), 3 * g.DAY)

    def test_changed_line_shape_is_a_problem(self):
        with self.assertRaises(ValueError):      # journal() makes it a Problem
            g.parse(thp(A).replace("bytes=50000000", "bytes=48MB"))


@mock.patch("vault_gc.time.sleep", lambda s: None)
class Distrust(unittest.TestCase):
    def released(self):
        """A film given back a few hours ago; then somebody plays it."""
        w = World(A)
        w.pass_days(30)
        self.assertEqual((w.released, w.st["removed_items"]), ([A], 1))
        for _ in range(7):
            w.now += 7200
            w.tick()
        return w

    def kept(self, w):
        self.assertEqual(w.pledged[:1], [A])
        w.now += 600
        w.tick()
        self.assertLess(g.idle(w.st, A), g.DAY)
        self.assertEqual((w.st["leaving"], w.st["removed_items"], w.st["removed_bytes"]), ({}, 0, 0))

    def test_hole_after_a_release(self):
        w = self.released()
        w.hole = True
        w.tick()
        self.kept(w)

    def test_failed_read_after_a_release(self):
        w = self.released()
        before = json.dumps(w.st)
        new = json.loads(before)

        def read(unit, cursor):
            raise g.Problem("a line has another shape")
        with self.assertRaises(g.Problem):
            g.tick(new, UNITS, w, w.now, read)
        self.assertEqual(json.dumps(w.st), before)     # main() drops the copy
        self.kept(w)

    def test_blind_after_a_release(self):
        for how in ("canary_logged", "canary_ok"):
            w = self.released()
            w.vault[B] = 10**10
            w.tick()
            setattr(w, how, False)
            self.assertNotEqual(w.gc(), "")
            self.kept(w)

    def test_blind_after_the_last_film_was_released(self):
        for how in ("canary_logged", "canary_ok"):
            w = self.released()
            self.assertEqual(w.st["films"], {})
            setattr(w, how, False)
            self.assertNotEqual(w.gc(), "")
            self.kept(w)

    def test_refused_pledge_in_doubt_is_tried_again(self):
        w = self.released()
        w.canary_logged, w.refuse = False, True
        self.assertNotEqual(w.gc(), "")
        self.assertEqual(w.pledged, [])
        w.refuse = False
        w.tick()
        self.kept(w)

    def test_vault_list_fails_after_a_release(self):
        w = self.released()
        w.down = True
        with self.assertRaises(g.Problem):
            w.tick()
        w.down = False
        self.kept(w)

    def test_crash_in_the_test_request_after_a_release(self):
        w = self.released()
        w.canary = mock.Mock(side_effect=KeyError("id"))
        with self.assertRaises(KeyError):
            w.gc()
        self.kept(w)

    def test_doubt_after_the_reaper_stores_nothing_again(self):
        w = self.released()
        while w.st["clock"] - w.st["leaving"][A]["clock"] < 27 * 3600:
            w.now += 600
            w.track()
        w.hole = True
        w.tick()
        g.take_back(w.st, w)
        self.assertEqual((w.pledged, w.st["removed_items"]), ([], 1))

    def test_last_look_before_the_reaper(self):
        w = self.released()
        self.assertFalse(g.last_look(w.st))
        while w.st["clock"] - w.st["leaving"][A]["clock"] < 23 * 3600:
            w.now += 600
            w.tick()
        self.assertTrue(g.last_look(w.st))
        g.prove(w.st, UNITS, w, w.read, wait=1, patience=0)
        self.assertFalse(g.last_look(w.st))      # once
        self.assertEqual(w.pledged, [])
        w.st["leaving"][A]["looked"] = False
        w.canary_logged = False
        with self.assertRaises(g.Problem):
            g.prove(w.st, UNITS, w, w.read, wait=1, patience=0)
        self.kept(w)

    def test_the_vault_list_leaves_time_before_the_reaper(self):
        """The run at :59:20 has 40 s."""
        w = g.Webtor({"api": "http://127.0.0.1:1", "front": "http://127.0.0.1:1", "publicHost": "webtor.example"}, "k")
        with mock.patch("vault_gc.http.client.HTTPConnection") as c:
            c.return_value.request.side_effect = TimeoutError
            for ask in (w.films, lambda: w.pledge(A), lambda: w.videos(A), lambda: w.canary(A, "n")):
                self.assertRaises(g.NotYet, ask)
        self.assertEqual([x.kwargs["timeout"] for x in c.call_args_list], [15] * 4)

    def test_pledges_to_a_slow_webtor(self):
        """It drops a request whose client hangs up. For each film how long
        it needs and when it is back."""
        w = g.Webtor({"api": "http://127.0.0.1:1", "front": "http://127.0.0.1:1", "publicHost": "webtor.example"}, "k")
        for hangs, needs, back in ((0, [1], [1]), (12, [1], [13]), (16, [1], [17]), (0, [16], [31]), (0, [59], [74]), (0, [61], [None]),
                                   (0, [99, 1], [None, 16]), (0, [30, 5], [50, 20]), (0, [99, 99, 30, 1], [None, None, 196, 46])):
            for how in ("wanted", "in doubt"):
                with self.subTest(hangs=hangs, needs=needs, how=how):
                    clock, done, films = [0.0], {}, [f"{n:040x}" for n in range(len(needs))]

                    def call(method, path, ok, body=None, timeout=60):
                        h = body["resource_id"]
                        need = max(hangs - clock[0], 0) + needs[films.index(h)]
                        clock[0] += min(need, timeout)
                        if need > timeout:
                            raise g.NotYet("TimeoutError")
                        done[h] = clock[0]
                        return 201, None
                    st = g.new_state(0.0)
                    st["leaving"] = {h: {"at": 0.0, "clock": 0.0, "size": 1, "since": 0.0, "notices": [], "counted": True,
                                         "refused": False, "looked": True, "reaps": 0} for h in films}
                    with mock.patch.object(w, "call", call), mock.patch("vault_gc.log"):
                        if how == "wanted":
                            g.keep_wanted(st, w, {})
                        else:
                            g.take_back(st, w)
                    self.assertEqual([done.get(h) for h in films], back)
                    self.assertEqual([h in st["leaving"] and st["leaving"][h]["refused"] for h in films], [b is None for b in back])
        with mock.patch.object(w, "call", side_effect=g.Problem("422")) as c:
            self.assertEqual([h for h, e in g.pledge_all(w, [A, B]) if e], [A, B])
        self.assertEqual(c.call_count, 2)       # refused, not unanswered

    def test_outage_after_a_release(self):
        w = self.released()                    # 14 h ago
        w.now += 9.2 * 3600                    # the clock gains 2 h of these
        w.tick()
        self.assertTrue(g.last_look(w.st))
        w.now += 1800                          # no look in time: it stays
        w.tick()
        self.assertEqual(w.pledged, [A])

    def test_lost_lines_in_an_outage_after_a_release(self):
        w = self.released()
        w.now += 12 * 3600                     # off past the reaper's 24 h
        w.hole = True
        w.tick()
        self.kept(w)

    def test_release_entry_of_another_shape(self):
        w = self.released()
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "state.json")
            for k in ("at", "looked", "notices"):
                bad = json.loads(json.dumps(w.st))
                del bad["leaving"][A][k]
                for name, x in ((p, bad), (p + ".leaving", {A: 10**10})):
                    with open(name, "w") as f:
                        f.write(json.dumps(x))
                st = g.load(p, w.now)
                self.assertIsNotNone(st["restarted"], k)
                self.assertEqual(list(st["leaving"]), [A])
            with open(p, "w") as f:
                f.write(json.dumps(w.st))
            self.assertEqual(g.load(p, w.now), w.st)

    def test_blind_ends_with_an_empty_vault(self):
        w = World()
        w.st["blind"] = True
        g.prove(w.st, UNITS, w, w.read, wait=1, patience=0)
        self.assertFalse(w.st["blind"])

    def test_blind_record_shows_in_the_metrics(self):
        w = self.released()
        w.canary_logged = False
        with self.assertRaises(g.Problem):
            g.prove(w.st, UNITS, w, w.read, wait=1, patience=0)
        self.assertIn("webtor_vault_gc_ok 0", g.metrics(w.st, 30))

    def test_state_lost_after_a_release(self):
        w = self.released()
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "state.json")
            for name in (p + ".begun", p + ".leaving"):
                with open(name, "w") as f:
                    f.write(json.dumps({A: 10**10}))
            w.st = g.load(p, w.now)
        w.tick()
        self.kept(w)

    def test_a_long_request_opened_late(self):
        w = self.released()
        while w.st["clock"] - w.st["leaving"][A]["clock"] < 26.5 * 3600:
            w.now += 600
            w.track()
        w.say(thp(A, end=False))
        w.tick()
        self.assertEqual(w.pledged, [A])

    def test_a_unit_that_is_new_to_the_record(self):
        w = World(A)
        w.pass_days(20)
        del w.st["cursors"][UNITS[1]]
        w.tick()
        self.assertEqual(g.idle(w.st, A), 0)
        self.assertEqual(w.gc(), "")       # expected: no alert

    def test_hole_in_the_journal(self):
        w = World(A, B)
        w.pass_days(29)
        w.hole = True
        self.assertIn("gap", " ".join(w.pass_days(1)))
        self.assertEqual(w.pass_days(28), [])
        self.assertEqual(w.released, [])

    def test_blind_record(self):
        w = World(A, B)
        w.pass_days(25)
        w.canary_logged = False
        self.assertEqual(len(w.pass_days(10)), 10)
        self.assertEqual(w.released, [])
        # it sees again: what was played meanwhile is unknown
        w.canary_logged = True
        self.assertEqual(len(w.pass_days(1)), 1)
        self.assertEqual(w.pass_days(28), [])
        self.assertEqual(w.released, [])

    def test_canary_refused_for_a_day_or_a_week(self):
        w = World(A)
        w.pass_days(20)
        w.canary_ok = False
        self.assertEqual(len(w.pass_days(1)), 1)
        w.canary_ok = True
        self.assertEqual(w.pass_days(1), [])
        self.assertGreater(g.idle(w.st, A), 21 * g.DAY)
        w.canary_ok = False
        w.pass_days(5)
        w.canary_ok = True
        self.assertEqual(len(w.pass_days(1)), 1)
        self.assertLess(g.idle(w.st, A), g.DAY)

    def test_no_playback_of_anything(self):
        w = World(A)
        for _ in range(31):
            for _ in range(12):
                w.now += 7200
                w.tick()
            p = w.gc()
        self.assertIn("no playback", p)
        self.assertEqual(w.released, [])

    def test_many_due_at_once_without_notice(self):
        films = [f"{n:040x}" for n in range(16)]
        w = World(*films)
        w.pass_days(10)
        for f in w.st["films"].values():
            f["since"] -= 25 * g.DAY         # a fault in the record
        self.assertIn("due at once", w.gc())
        self.assertEqual(w.released, [])

    def test_a_few_due_without_notice(self):
        w = World(*[f"{n:040x}" for n in range(16)])
        w.pass_days(10)
        for f in list(w.st["films"].values())[:5]:
            f["since"] -= 25 * g.DAY
        self.assertEqual(w.gc(), "")
        self.assertEqual(w.released, [])

    def test_a_whole_vault_due_goes_in_steps(self):
        films = [f"{n:040x}" for n in range(16)]
        w = World(*films)
        held = w.pass_days(32)                 # an alert for three days first
        self.assertEqual(len(held), 3)
        self.assertIn("due at once", held[0])
        self.assertEqual(w.released, [])
        self.assertEqual(w.pass_days(1), [])
        self.assertEqual(len(w.released), 4)
        w.pass_days(1)
        self.assertEqual(len(w.released), 7)

    def test_webtor_down(self):
        w = World(A)
        w.pass_days(29)
        before = json.dumps(w.st)
        w.down = True
        with self.assertRaises(g.Problem):
            w.tick()
        self.assertEqual(json.dumps(w.st), before)

    def track(self, error, up, grace=900):
        """track_step() with a step that fails, `up` seconds after the boot."""
        def step():
            if error:
                raise error
        with mock.patch("vault_gc.uptime", lambda: up):
            return g.track_step(step, grace, patience=0)

    def test_not_up_yet_is_no_failure_only_after_a_boot(self):
        late = g.NotYet("Webtor answered 502 to GET vault")
        with mock.patch("vault_gc.time.sleep") as sleep:
            self.assertFalse(self.track(late, up=240))
        sleep.assert_not_called()       # no waiting during the boot
        with self.assertRaises(g.Problem):
            self.track(late, up=901)
        # any other problem is one at once
        for e in (g.Problem("another shape"), g.Blind("x")):
            with self.assertRaises(g.Problem):
                self.track(e, up=240)
        self.assertTrue(self.track(None, up=240))
        self.assertTrue(self.track(None, up=901))

    def test_track_waits_for_a_restart_of_webtor(self):
        step = mock.Mock(side_effect=[g.NotYet("502"), g.NotYet("502"), None])
        with mock.patch("vault_gc.uptime", lambda: 9e5), mock.patch("vault_gc.time.sleep"):
            self.assertTrue(g.track_step(step, 900, patience=60))
        self.assertEqual(step.call_count, 3)

    def test_failing_list_takes_a_released_film_back_at_once(self):
        """The reaper may be seconds away: no wait before the pledge."""
        for up in (240, 9e5):
            for error in (g.Problem("500"), g.NotYet("502")):
                w = World(A, B)
                w.pass_days(29)
                w.play(B)
                w.pass_days(2)
                self.assertEqual(w.released, [A])
                w.films = mock.Mock(side_effect=error)
                clock, pledged = [0.0], []

                def pledge(h, timeout=15, back=0.0 if up == 240 else 5.0):
                    """Webtor takes it `back` seconds after the first try."""
                    if clock[0] < back:
                        raise g.NotYet("502")
                    pledged.append((h, clock[0]))
                w.pledge = pledge
                with (mock.patch("vault_gc.uptime", lambda up=up: up), contextlib.suppress(g.Problem),
                      mock.patch("vault_gc.time.sleep", lambda n: clock.append(clock.pop() + n)),
                      mock.patch("vault_gc.time.monotonic", lambda: clock[0])):
                    g.track_step(w.tick, 900)
                if up == 240 or isinstance(error, g.NotYet):
                    self.assertEqual(pledged[0], (A, 0.0 if up == 240 else 5.0), (up, error))

    def test_what_counts_as_not_up_yet(self):
        w = g.Webtor({"api": "http://127.0.0.1:1", "front": "http://127.0.0.1:1", "publicHost": "webtor.example"}, "k")
        with self.assertRaises(g.NotYet):       # nobody listens
            w.films()
        for status, kind in ((502, g.NotYet), (503, g.NotYet), (401, g.Problem), (500, g.Problem)):
            with mock.patch("vault_gc.http.client.HTTPConnection") as c:
                c.return_value.getresponse.return_value.status = status
                with self.assertRaises(g.Problem) as e:
                    w.films()
                self.assertIs(type(e.exception), kind, status)

    def test_record_file(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "state.json")
            self.assertIsNone(g.load(p, 5.0)["restarted"])       # the first start
            open(p + ".begun", "w").close()
            self.assertIn("missing", g.load(p, 5.0)["restarted"]["why"])
            good = World(A).st
            for bad in ("", "{}", "[]", "null", json.dumps(good)[:-9], json.dumps(good | {"films": {A: {"since": "x"}}}),
                        json.dumps(good | {"cursors": None})):
                with open(p, "w") as f:
                    f.write(bad)
                self.assertIsNotNone(g.load(p, 5.0)["restarted"], bad)
                self.assertTrue(os.path.exists(p + ".bad"))
            with open(p, "w") as f:
                f.write(json.dumps(good))
            self.assertEqual(g.load(p, 5.0), good)

    def test_journal_cursor(self):
        """journal() against a stand-in for journalctl."""
        for name, stub in (("marker", lambda uid, files, paths: "@s=S;i=9 f"), ("journal_files", lambda: ({}, ["/j/a.journal"])),
                           ("opens", lambda paths: True)):
            p = mock.patch(f"vault_gc.{name}", stub)
            p.start()
            self.addCleanup(p.stop)

        def out(*cursors, message="x", code=0):
            text = "\n".join(json.dumps({"__CURSOR": c, "__REALTIME_TIMESTAMP": "1000000", "MESSAGE": message}) for c in cursors)
            real = subprocess.Popen
            return mock.patch("vault_gc.subprocess.Popen", lambda cmd, **kw: real(
                [sys.executable, "-c", "import sys; print(sys.argv[1]); sys.exit(int(sys.argv[2]))", text, str(code)]
                if text else ["false" if code else "true"], **kw))
        play = f"INFO dubd: played infohash={A} bytes=5"
        with out("s=S;i=1", "s=S;i=2", message=play):
            ev, last, hole = g.journal(UNITS[1], "s=S;i=1")
            self.assertEqual(([(t, e["hash"]) for t, e in ev], last, hole), ([(1.0, A)], "s=S;i=2 f", False))
            ev, last, hole = g.journal(UNITS[1], "s=S;i=0")
            self.assertEqual((len(ev), last, hole), (2, "s=S;i=2 f", True))
        with out("s=S;i=9"):
            self.assertEqual(g.journal(UNITS[0], ""), ([], "s=S;i=9 f", False))
        with out("s=T;i=8"):        # an older numbering's line: not from there on
            self.assertEqual(g.journal(UNITS[0], "")[1], "@s=S;i=9 f")
        for bad in (out(code=1), out("s=S;i=1", code=1), out("s=S;i=1", "s=S;i=2", message=thp(A).replace("bytes=50000000", "bytes=48MB"))):
            with bad, self.assertRaises(g.Problem):
                g.journal(UNITS[0], "s=S;i=1")

    def test_one_unit_lost_lines(self):
        w = World(A)
        w.pass_days(20)
        g.read_record(w.st, UNITS, lambda unit, cursor: ([], "c", unit == UNITS[0]))
        self.assertEqual(g.idle(w.st, A), 0)


class Journald:
    """Journal files as journald writes, archives and deletes them."""

    def __init__(self):
        self.seq, self.files, self.now, self.fail, self.salt = 0, [], 1.8e9, False, None
        self.log("system", "init.service", "boot")

    def log(self, owner, unit, message="x"):
        self.seq += 1
        f = next((f for f in self.files if f["owner"] == owner and not f["archived"]), None)
        if f is None:
            i = f"f{self.seq}" if self.salt is None else hashlib.md5(f"{self.salt} {self.seq}".encode()).hexdigest()
            f = {"id": i, "owner": owner, "archived": False, "rows": []}
            self.files.append(f)
        f["rows"].append((self.seq, unit, self.now, message))

    def rotate(self):
        for f in self.files:
            f["archived"] = True

    def vacuum(self, n):
        """Deletes n archived files, the lowest first number first; keep()'s
        link to one stays."""
        for f in sorted((f for f in self.files if f["archived"] and not f.get("only_kept")), key=lambda f: f["rows"][0][0])[:n]:
            if f.get("linked"):
                f["only_kept"] = True
            else:
                self.files.remove(f)

    def keep(self, uids, cursors):
        """As vault_gc.keep()."""
        for f in self.files:
            f["linked"] = f.get("linked") or f["owner"] in {f"user-{u}" for u in uids.values()} or f["owner"] == "system" and not f["archived"]
        self.files = [f for f in self.files if not (f.get("only_kept") and all(
            g.passed(f["id"], f.get("seqnums", "S"), f["rows"][-1][0], c) for c in cursors.values()))]

    def file(self, owner):
        return next(f for f in self.files if f["owner"] == owner)

    # what vault_gc.py asks
    def name(self, f):
        return f["owner"] + ("@x" if f["archived"] else "") + ".journal" + "~" * f.get("given_up", 0)

    def path(self, f):
        return f"{g.KEPT}/{f['id']}.journal" if f.get("only_kept") else "/j/" + self.name(f)

    def journal_files(self):
        """The header of a damaged file may still look sound."""
        return ({f["id"]: (self.path(f), f.get("seqnums", "S"), len(f["rows"]), f["rows"][0][0] if f["rows"] else 0)
                 for f in self.files if not f.get("given_up") and not f.get("unreadable")},
                [self.path(f) for f in self.files])

    def given_up(self, path):
        return any(f.get("given_up") for f in self.files if self.path(f) == path)

    def file_mark(self, path):
        for f in self.files:
            if path == self.path(f):
                return f["id"]
        raise FileNotFoundError(path)

    def opens(self, paths):
        """One file that is gone or damaged fails them all."""
        return set(paths) <= {self.path(f) for f in self.files if not f.get("damaged") and not f.get("unreadable")}

    def journalctl(self, paths, *args):
        if self.fail or not self.opens(paths):
            raise g.Problem("journalctl failed")
        rows = sorted(r for f in self.files if self.path(f) in paths for r in f["rows"])
        for a in args:
            k, _, v = a.partition("=")
            if k == "_SYSTEMD_UNIT":
                rows = [r for r in rows if r[1] == v]
            elif k == "--cursor":
                rows = [r for r in rows if r[0] >= int(v.split("i=")[1], 16)]
            elif a == "--lines=1":
                rows = rows[-1:]
        for n, _, t, m in rows:
            yield {"__CURSOR": f"s=S;i={n:x}", "__REALTIME_TIMESTAMP": str(int(t * 1e6)), "MESSAGE": m}


class Quiet(unittest.TestCase):
    """A unit whose lines journald has all deleted, or that never had one."""
    UIDS = {UNITS[0]: 1227, UNITS[1]: 1232}
    PLAY = f"INFO dubd: played infohash={A} bytes=90000000"
    real_files = staticmethod(g.journal_files)
    real_given_up = staticmethod(g.given_up)

    def setUp(self):
        self.j = j = Journald()
        for name in ("journal_files", "journalctl", "opens", "file_mark", "given_up"):
            p = mock.patch(f"vault_gc.{name}", getattr(j, name))
            p.start()
            self.addCleanup(p.stop)
        p = mock.patch("vault_gc.time.sleep")
        p.start()
        self.addCleanup(p.stop)
        self.webtor_line()

    def webtor_line(self):
        self.j.log("user-1227", UNITS[0])

    def dub(self, message="x"):
        self.j.log("user-1232", UNITS[1], message)

    def world(self):
        class Real(World):
            def read(self, unit, cursor):
                return g.journal(unit, cursor, Quiet.UIDS)
        return Real(A)

    def run_for(self, w, hours):
        for _ in range(hours):
            w.now += 3600
            self.j.now = w.now
            self.webtor_line()
            self.j.log("system", "init.service")
            w.tick()

    def cursor(self, w):
        return w.st["cursors"][UNITS[1]]

    def emptied(self):
        """A world whose dubd was read once; then a reboot took its lines."""
        self.dub()
        w = self.world()
        self.run_for(w, 48)
        self.j.rotate()
        self.webtor_line()
        self.j.files = [f for f in self.j.files if f["owner"] != "user-1232"]
        return w

    def test_empty_at_the_first_start(self):
        w = self.world()
        self.assertTrue(self.cursor(w).startswith("@s=S;i="))
        self.run_for(w, 48)
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 48 * 3600))
        self.dub(self.PLAY)
        w.tick()
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 0))

    def test_emptied_after_a_cursor_is_one_gap(self):
        w = self.emptied()
        self.assertEqual(w.st["restarts"], 0)
        w.tick()
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 0))
        self.run_for(w, 100)
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 100 * 3600))

    def test_the_first_line_after_the_silence_counts_once(self):
        w = self.emptied()
        self.run_for(w, 48)
        self.dub(self.PLAY)
        self.run_for(w, 1)
        self.assertEqual(g.idle(w.st, A), 0)
        self.assertFalse(self.cursor(w).startswith("@"))
        self.run_for(w, 5)
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 5 * 3600))

    def test_a_quiet_unit_survives_rotation_and_a_reboot(self):
        w = self.world()
        for _ in range(10):
            self.run_for(w, 5)
            self.j.rotate()
            self.run_for(w, 1)
            self.j.vacuum(len(self.j.files) - 6)
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 60 * 3600))

    def test_a_read_line_may_go_once_its_file_was_archived(self):
        self.dub(self.PLAY)
        w = self.world()
        self.run_for(w, 5)
        self.j.log("user-1005", "chat.service")
        self.j.rotate()
        self.run_for(w, 1)
        self.j.vacuum(3)
        self.assertNotIn("user-1232", [f["owner"] for f in self.j.files])
        self.run_for(w, 5)
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 11 * 3600))

    def test_a_play_deleted_unread_is_a_gap(self):
        for shared in (False, True):    # its file begun by another unit
            for deleted in range(12):
                j = self.j
                j.files, j.seq = [], 0
                j.log("system", "init.service")
                self.webtor_line()
                j.rotate()
                if shared:
                    j.log("user-1232", "other.service")
                j.log("system", "init.service")
                self.webtor_line()
                j.log("user-1005", "chat.service")
                w = self.world()
                self.run_for(w, 24)
                # another user's newer file is archived before the look
                j.files[-1]["archived"] = True
                w.tick()
                self.dub(self.PLAY)
                j.rotate()
                self.webtor_line()
                j.log("system", "init.service")
                j.vacuum(deleted)
                w.tick()
                self.assertEqual(g.idle(w.st, A), 0, (shared, deleted))

    ALL = UIDS | {"nuvio-addon.service": 1234}

    def kept_world(self, keep=True):
        """As in service: keep() before each run."""
        w = self.world()
        w.read = lambda unit, cursor: g.journal(unit, cursor, self.ALL)
        tick = w.tick

        def track():
            if keep:
                self.j.keep(self.ALL, w.st["cursors"])
            tick()
        w.tick = track
        if keep:
            track()
        return w

    def test_all_files_rotated_at_once(self):
        """som, 2026-12-29: the clock set back at a boot. The quiet unit's
        file has the lowest number and goes first, unread lines and all.
        (No run since the first file was archived: no witness of the order,
        nothing proves what else went, a gap,
        unless journald still has the units' own files.)"""
        for quiet in (0, 1, 30):
            for deleted in range(1, 8):
                with self.subTest(quiet=quiet, deleted=deleted):
                    self.setUp()
                    self.dub()
                    w = self.kept_world()
                    self.run_for(w, 24)
                    for _ in range(6):      # newer files, rotated by their size
                        self.j.log("user-1005", "chat.service")
                        for f in self.j.files:
                            f["archived"] |= f["owner"] in ("system", "user-1005")
                        self.j.log("system", "init.service")
                    self.run_for(w, quiet)
                    self.dub(self.PLAY)
                    self.j.rotate()
                    self.j.vacuum(deleted)
                    self.webtor_line()
                    self.j.log("system", "init.service")
                    w.tick()
                    gaps = 1 if not quiet and deleted > 1 else 0
                    self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (gaps, 0))
                    self.run_for(w, 5)
                    self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (gaps, 5 * 3600))
                    self.assertFalse([f for f in self.j.files if f.get("only_kept")])      # read: gone

    def test_a_flood_by_another_service(self):
        """Everything but the files still written to is pushed out."""
        for play in (False, True):
            with self.subTest(play=play):
                self.setUp()
                self.dub()
                w = self.kept_world()
                self.run_for(w, 24)
                for _ in range(5):
                    if play:
                        self.dub(self.PLAY)
                    for _ in range(8):
                        self.j.log("system", "noisy.service")
                        for f in self.j.files:
                            f["archived"] |= f["owner"] == "system"
                    self.j.log("system", "noisy.service")
                    self.j.vacuum(99)
                    self.run_for(w, 1)
                self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 0 if play else 29 * 3600))

    def test_what_keep_did_not_see_is_still_a_gap(self):
        """A file begun and deleted between two runs, with files of the
        recorded users linked and archived last of all."""
        for line in (False, True):          # the cursor: a line or a marker
            for deleted in range(12):
                with self.subTest(line=line, deleted=deleted):
                    self.setUp()
                    self.dub()
                    w = self.kept_world()
                    self.run_for(w, 24)
                    self.j.rotate()
                    self.webtor_line()
                    self.j.log("system", "init.service")
                    if line:
                        self.dub()
                    w.tick()
                    w.tick() if not line else None
                    self.assertEqual(w.st["restarts"], 0)
                    before = [f for f in self.j.files if f["owner"] == "user-1232" and not f["archived"]]
                    self.j.rotate()
                    self.dub(self.PLAY)     # a new file
                    self.assertNotIn(self.j.files[-1], before)
                    self.j.rotate()
                    self.webtor_line()
                    self.j.log("system", "init.service")
                    self.j.vacuum(deleted)
                    w.tick()
                    self.assertEqual(g.idle(w.st, A), 0)

    def test_no_witness_of_the_order(self):
        """Nothing is archived, and the ids are random: links prove nothing.
        Also with the version before's marker, sorted and without a witness."""
        for salt in range(20):
            for before in (False, True):
                with self.subTest(salt=salt, before=before):
                    self.setUp()
                    self.j.salt = salt
                    self.j.files.clear()
                    self.j.log("system", "init.service")
                    self.webtor_line()
                    self.dub()
                    w = self.kept_world()
                    self.run_for(w, 24)
                    c = w.st["cursors"]
                    if before:
                        at, ids = c[UNITS[1]].split(" ")
                        c[UNITS[1]] = f"{at} {','.join(sorted(set(ids.split(','))))}"
                    self.j.rotate()
                    self.dub(self.PLAY)
                    self.j.rotate()
                    self.webtor_line()
                    self.j.log("system", "init.service")
                    self.j.vacuum(4)
                    # by itself: another unit has a gap here, too
                    self.assertTrue(g.journal(UNITS[1], c[UNITS[1]], self.ALL)[2])
                    w.tick()
                    self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 0))

    def test_a_line_only_a_link_has(self):
        """journald has neither the unit's file nor its last line, and the
        cursor names no file (the version before) or only system.journal."""
        for names in ("", " system"):
            for linked in (False, True):
                with self.subTest(names=names, linked=linked):
                    self.setUp()
                    self.dub()
                    f, unit = self.j.file("user-1232"), UNITS[1]
                    cursor = f"s=S;i={f['rows'][-1][0]:x}" + names.replace("system", self.j.file("system")["id"])
                    f["archived"] = True
                    self.assertFalse(g.journal(unit, cursor, self.UIDS)[2])
                    if linked:
                        f["only_kept"] = True
                    else:
                        self.j.files.remove(f)
                    self.assertTrue(g.journal(unit, cursor, self.UIDS)[2])

    def test_the_end_is_journalds_own(self):
        """A link's lines may be of an older numbering, or later by the clock."""
        self.dub()
        f = self.j.file("user-1232")
        f["archived"] = f["only_kept"] = True
        n = max(x["rows"][-1][0] for x in self.j.files if x is not f)
        files, paths = self.j.journal_files()
        self.assertTrue(g.marker(1232, files, paths).startswith(f"@s=S;i={n:x} "))
        with self.assertRaises(g.Problem):
            g.marker(1232, files, [self.j.path(f)])

    def test_a_linked_file_that_crashed_is_a_gap(self):
        """journald gave it up and deleted it before the next run."""
        for salt in range(8):
            for quiet in (False, True):
                with self.subTest(salt=salt, quiet=quiet):
                    self.setUp()
                    self.j.salt = salt
                    self.dub()
                    self.j.log("user-1005", "chat.service")
                    self.j.files[-1]["archived"] = True
                    w = self.kept_world()
                    self.run_for(w, 24)
                    if not quiet:
                        self.dub()
                        w.tick()
                    f = self.j.file("user-1232")
                    f |= {"archived": True, "given_up": 1, "only_kept": True}
                    w.tick()
                    self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 0))
                    self.run_for(w, 5)
                    self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 5 * 3600))

    def test_the_own_file_archived_and_still_there(self):
        """A line's cursor; the witness goes, journald has the own files."""
        self.j.log("user-1005", "chat.service")
        self.j.files[-1]["archived"] = True
        self.dub()
        w = self.kept_world()
        self.run_for(w, 24)
        self.dub()
        w.tick()
        self.j.file("user-1232")["archived"] = True
        self.dub(self.PLAY)
        self.j.files = [f for f in self.j.files if f["owner"] != "user-1005"]
        w.tick()
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 0))

    def test_the_record_of_the_version_before_goes_on(self):
        """Its cursors: a line's alone, or a marker."""
        for quiet in (False, True):
            self.setUp()
            self.dub()
            w = self.kept_world(keep=False)
            self.run_for(w, 24 if quiet else 0)
            c = w.st["cursors"]
            for unit in c:
                if not c[unit].startswith("@"):
                    c[unit] = c[unit].split(" ")[0]
            self.assertEqual(c[UNITS[1]].startswith("@"), quiet)
            w.tick = type(w).tick.__get__(w)
            self.j.keep(self.ALL, c)
            self.run_for(w, 24)
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, (48 if quiet else 24) * 3600))

    def test_keep_links_and_forgets(self):
        def file(path, number, i, state=2):
            with open(path, "wb") as f:
                f.write(b"LPKSHHRH" + bytes(8) + bytes([state]) + bytes(7) + bytes([i]) * 16 + bytes(32) + b"\2" * 16 + bytes(64) + struct.pack("<QQQ", 1, number, 1) + bytes(96))
        with tempfile.TemporaryDirectory() as d:
            j, kept = d + "/m/", d + "/kept"
            os.mkdir(j)
            os.mkdir(kept)
            with open(d + "/id", "w") as f:
                f.write("m\n")
            names = ["user-1227.journal", "user-1232@x-1-1.journal", "user-1232@1-1.journal~", "user-12320.journal", "user-5.journal", "system.journal"]
            for i, name in enumerate(names):
                file(j + name, 0x20, i + 1)
            old = "s=" + "02" * 16
            with (mock.patch("vault_gc.JOURNALS", (d,)), mock.patch("vault_gc.KEPT", kept), mock.patch("vault_gc.MACHINE_ID", d + "/id"),
                  mock.patch("vault_gc.journal_files", self.real_files), mock.patch("vault_gc.given_up", self.real_given_up)):
                def linked():
                    return {n for n in names if os.path.exists(f"{kept}/{inodes[n]}.journal")}
                inodes = {n: os.stat(j + n).st_ino for n in names}
                for _ in range(2):
                    g.keep(self.UIDS, {UNITS[0]: f"{old};i=20"})
                    self.assertEqual(linked(), {*names[:3], "system.journal"})
                self.assertEqual(sorted(g.journal_files()[1]), sorted(j + n for n in names))    # each once
                os.unlink(j + names[1])
                path = f"{kept}/{inodes[names[1]]}.journal"
                self.assertIn(path, g.journal_files()[1])
                self.assertEqual(g.journal_files()[0]["02" * 16][0], path)
                for state in (0, 1):                # never closed: crashed
                    file(path, 0x20, 2, state=state)
                    self.assertNotIn("02" * 16, g.journal_files()[0])
                with mock.patch("vault_gc.file_mark", str), mock.patch("vault_gc.opens", lambda p: True):
                    self.assertIn(path, g.openable([path])[1])
                    file(path, 0x20, 2)
                    self.assertEqual(g.openable([path])[1], set())
                a, b = UNITS[:2]
                for cursors in ({}, {a: f"{old};i=1f"}, {a: f"{old};i=20", b: f"@{old};i=1f x"}, {a: f"@{old};i=30 {'02' * 16}"},
                                {a: f"{old};i=30 y,{'02' * 16} ~z"}, {a: "broken"}):
                    g.keep(self.UIDS, cursors)
                    self.assertIn(names[1], linked(), cursors)
                with mock.patch("vault_gc.KEPT_BYTES", 0):
                    os.link(path, d + "/journald")      # not deleted by journald: no room to gain
                    g.keep(self.UIDS, {})
                    self.assertIn(names[1], linked())
                    os.unlink(d + "/journald")
                    g.keep(self.UIDS, {})
                    self.assertNotIn(names[1], linked())
                file(path, 0x20, 2)
                g.keep(self.UIDS, {a: f"{old};i=20;b=1 x", b: f"@{old};i=21 y ~z", "no longer recorded": f"{old};i=1"})
                self.assertEqual(linked(), {names[0], names[2], "system.journal"})
                file(path, 0x20, 2)                 # an older numbering
                g.keep(self.UIDS, {a: f"s={'03' * 16};i=1"})
                self.assertNotIn(names[1], linked())

                # the oldest go first
                for n in (1, 2, 3):
                    file(f"{kept}/{n}.journal", 0x20, 2)
                    os.utime(f"{kept}/{n}.journal", (n, n))
                with mock.patch("vault_gc.KEPT_BYTES", 2 * os.stat(f"{kept}/1.journal").st_blocks * 512):
                    g.keep(self.UIDS, {})
                self.assertEqual([os.path.exists(f"{kept}/{n}.journal") for n in (1, 2, 3)], [False, True, True])
                # those read already take no room from an older, unread one
                file(f"{kept}/2.journal", 0x40, 7)
                os.utime(f"{kept}/2.journal", (2, 2))
                with mock.patch("vault_gc.KEPT_BYTES", os.stat(f"{kept}/2.journal").st_blocks * 512):
                    g.keep(self.UIDS, {a: f"{old};i=30"})
                self.assertEqual([os.path.exists(f"{kept}/{n}.journal") for n in (2, 3)], [True, False])

    def test_keep_as_a_program(self):
        """With the record's cursors; one it cannot read is said, not fatal."""
        with tempfile.TemporaryDirectory() as d:
            with open(d + "/config", "w") as f:
                json.dump({"stateDir": d, "uids": self.UIDS}, f)
            for text, cursors, said in ((None, {}, 0), ('{"cursors": {"a": "b"}}', {"a": "b"}, 0), ("{", {}, 1), ("[]", {}, 1)):
                if text is not None:
                    with open(d + "/state.json", "w") as f:
                        f.write(text)
                with (mock.patch.dict(os.environ, VAULT_GC_CONFIG=d + "/config"), mock.patch("vault_gc.keep") as keep,
                      mock.patch("vault_gc.log") as log):
                    g.main(["x", "keep"])
                keep.assert_called_once_with(self.UIDS, cursors)
                self.assertEqual(log.call_count, said)

    def test_a_file_of_a_longer_uid_is_not_the_units_own(self):
        files = {"o": ("/j/user-12320.journal", "S", 1, 1), "w": (g.KEPT + "/1.journal", "S", 1, 1)}
        self.assertFalse(g.all_there(1232, ["o", "w", "w"], files, True))
        self.assertTrue(g.all_there(12320, ["o", "w", "w"], files, True))

    def test_keep_while_journald_rotates(self):
        """The file is renamed before the link, with a new one or without."""
        for new in (False, True):
            with self.subTest(new=new), tempfile.TemporaryDirectory() as d:
                j, kept, link, seen = d + "/m/", d + "/kept", os.link, []
                os.mkdir(j)
                os.mkdir(kept)
                for name, text in (("id", "m"), ("m/user-1232.journal", "old")):
                    with open(f"{d}/{name}", "w") as f:
                        f.write(text)

                def rotated(src, dst):
                    if not seen:
                        seen.append(1)
                        os.rename(src, j + "user-1232@1.journal")
                        if new:
                            with open(src, "w") as f:
                                f.write("new")
                    link(src, dst)
                with (mock.patch("vault_gc.JOURNALS", (d,)), mock.patch("vault_gc.KEPT", kept), mock.patch("vault_gc.MACHINE_ID", d + "/id"),
                      mock.patch("vault_gc.os.link", rotated)):
                    g.keep(self.UIDS, {})
                want = {f"{os.stat(j + n).st_ino}.journal" for n in os.listdir(j)}
                self.assertEqual((set(os.listdir(kept)), len(want)), (want, 1 + new))

    def test_a_line_in_the_system_journal_deleted_unread_is_a_gap(self):
        j = self.j
        j.log("user-1005", "chat.service")
        j.files[-1]["archived"] = True      # newer than system.journal
        w = self.world()
        self.run_for(w, 24)
        j.log("system", UNITS[1], self.PLAY)    # no file of the user's own
        j.rotate()
        self.webtor_line()
        j.vacuum(1)
        self.assertIn("user-1005", [f["owner"] for f in j.files])
        w.tick()
        self.assertEqual(g.idle(w.st, A), 0)

    def test_a_clock_step_back_skips_nothing(self):
        w = self.world()
        self.run_for(w, 24)
        self.j.now -= 400 * g.DAY
        self.dub(self.PLAY)
        w.tick()
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 0))

    def test_the_newest_line_of_all_is_read_once(self):
        self.dub()
        self.dub(self.PLAY)
        cursor, counts = "s=S;i=3", []
        for _ in range(5):
            events, cursor, hole = g.journal(UNITS[1], cursor, self.UIDS)
            self.assertFalse(hole)
            counts.append(len(events))
        self.assertEqual(counts, [1, 0, 0, 0, 0])

    def test_a_new_numbering_is_a_gap(self):
        self.assertTrue(g.journal(UNITS[1], f"@s=T;i=1 {self.j.files[0]['id']}", self.UIDS)[2])

    def test_a_damaged_file_is_one_gap(self):
        for quiet in (False, True):       # dubd's cursor: a line or a marker
            self.setUp()
            self.dub()
            w = self.world()
            if quiet:
                self.run_for(w, 24)
            self.assertEqual(self.cursor(w).startswith("@"), quiet)
            self.dub(self.PLAY)
            f = self.j.file("user-1232")
            f["damaged"] = True
            w.tick()
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 0))
            self.run_for(w, 24)           # it stays
            f["archived"] = f["given_up"] = True
            self.run_for(w, 24)           # journald noticed
            self.dub()
            self.run_for(w, 24)
            self.j.files.remove(f)
            self.run_for(w, 24)
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 96 * 3600))
            self.assertNotIn("~", self.cursor(w))
            self.j.file("system")["damaged"] = True     # another one: again
            w.tick()
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (2, 0))

    def test_a_known_damaged_file_hides_no_other(self):
        """journalctl may name only one of those damaged the same way."""
        for first, second in (("system", "user-1232"), ("user-1232", "system")):
            self.setUp()
            self.j.log("user-7", "old.service")
            self.j.rotate()
            self.j.log("system", "init.service")
            self.webtor_line()
            self.dub()
            self.j.files = [f for f in self.j.files if not f["archived"] or f["owner"] == "user-7"]
            w = self.world()
            self.j.file(first)["damaged"] = True
            self.run_for(w, 24)
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 23 * 3600))
            self.j.log(second, UNITS[1], self.PLAY)
            self.j.file(second)["damaged"] = True
            self.assertTrue(g.journal(UNITS[1], self.cursor(w), self.UIDS)[2])
            w.tick()
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (2, 0))
            self.run_for(w, 24)
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (2, 24 * 3600))

    def test_a_file_that_goes_or_is_just_begun_is_no_damage(self):
        for gone in (True, False):
            self.setUp()
            self.dub()
            self.j.log("user-7", "old.service")
            w = self.world()
            f, real, calls = self.j.file("user-7"), self.j.opens, []
            f["damaged"] = not gone       # no header yet

            def opens(paths):
                calls.append(paths)
                if gone and f in self.j.files:
                    self.j.files.remove(f)      # after the listing
                if not gone and len(calls) > len(self.j.files) + 1:
                    f["damaged"] = False
                return real(paths)
            self.dub(self.PLAY)
            with mock.patch("vault_gc.opens", opens):
                events, cursor, hole = g.journal(UNITS[1], self.cursor(w), self.UIDS)
            self.assertEqual((len(events), hole, "~" in cursor), (1, False, False), gone)

    def test_a_file_never_readable_is_one_gap(self):
        """As one archived on the first boot before its group was set."""
        for at_first in (True, False):
            self.setUp()
            self.dub(self.PLAY)
            self.j.file("user-1232").update(archived=True, unreadable=at_first)
            w = self.world()
            self.assertEqual("~" in self.cursor(w), at_first)
            self.run_for(w, 24)
            self.j.file("user-1232")["unreadable"] = True
            self.run_for(w, 24)
            self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (0, 48 * 3600) if at_first else (1, 23 * 3600))
            self.dub(self.PLAY)       # known, it hides no later line
            w.tick()
            self.assertEqual(g.idle(w.st, A), 0)

    def test_a_file_unreadable_for_a_moment_is_read(self):
        self.webtor_line()
        w = self.world()
        self.dub(self.PLAY)
        f = self.j.file("user-1232")
        f["unreadable"] = True
        with mock.patch("vault_gc.time.sleep", lambda s: f.update(unreadable=False)):
            events, cursor, hole = g.journal(UNITS[1], self.cursor(w), self.UIDS)
        self.assertEqual((len(events), hole, "~" in cursor), (1, False, False))

    def test_no_file_that_opens_is_a_problem(self):
        w = self.world()
        for f in self.j.files:
            f["damaged"] = True
        with self.assertRaises(g.Problem):
            w.tick()

    def test_a_file_given_up_but_readable_is_a_gap_too(self):
        w = self.world()
        self.run_for(w, 24)
        self.j.file("user-1227").update(archived=True, given_up=True)
        self.run_for(w, 24)
        self.assertEqual((w.st["restarts"], g.idle(w.st, A)), (1, 23 * 3600))

    def test_a_file_renamed_during_the_read_is_read_again(self):
        self.dub()
        w = self.world()
        self.dub(self.PLAY)
        f, real, missed = self.j.file("user-1232"), self.j.journalctl, []

        def journalctl(paths, *args):
            if args[0] == f"_SYSTEMD_UNIT={UNITS[1]}" and not missed:
                missed.append(True)       # renamed after the listing
                f["archived"] = True
            yield from real(paths, *args)
        with mock.patch("vault_gc.journalctl", journalctl):
            events, _, hole = g.journal(UNITS[1], self.cursor(w), self.UIDS)
        self.assertEqual((len(events), hole, missed), (1, False, [True]))

    def test_a_file_begun_after_the_listing_is_read(self):
        w = self.world()
        real, wrote = self.j.journalctl, []

        def journalctl(paths, *args):
            if not wrote:
                wrote.append(True)
                self.dub(self.PLAY)       # a new file, then a newer line elsewhere
                self.webtor_line()
            yield from real(paths, *args)
        with mock.patch("vault_gc.journalctl", journalctl):
            events, _, hole = g.journal(UNITS[1], self.cursor(w), self.UIDS)
        self.assertEqual((len(events), hole), (1, False))

    def test_files_that_never_settle_are_a_problem(self):
        n = iter(range(1000))
        with mock.patch("vault_gc.journal_files", lambda: ({}, [f"/j/{next(n)}.journal"])), \
                mock.patch("vault_gc.opens", lambda paths: True), \
                mock.patch("vault_gc.marker", lambda *a: "@s=S;i=1 f"), \
                mock.patch("vault_gc.journalctl", lambda *a: iter(())), self.assertRaises(g.Problem):
            g.journal(UNITS[1], "", self.UIDS)

    def test_a_line_written_during_the_read_is_kept(self):
        self.j.log("user-1232", "other.service")
        real, wrote = self.j.journalctl, []

        def journalctl(paths, *args):
            yield from real(paths, *args)
            if args[0] == f"_SYSTEMD_UNIT={UNITS[1]}" and not wrote:
                wrote.append(True)
                self.dub(self.PLAY)
        with mock.patch("vault_gc.journalctl", journalctl):
            _, cursor, _ = g.journal(UNITS[1], "", self.UIDS)
            self.assertEqual(len(g.journal(UNITS[1], cursor, self.UIDS)[0]), 1)

    def test_which_files_a_marker_needs(self):
        def f(name, first, entries=1, seqnums="S"):
            return {f"{name} {first}": ("/j/" + name, seqnums, entries, first)}
        files = (f("system.journal", 1) | f("user-1232.journal", 2) | f("user-1005.journal", 3)
                 | f("user-7@x.journal", 4) | f("user-7@x.journal", 5)
                 | f("user-7@x.journal", 8, entries=0)        # deleted first
                 | f("user-7@x.journal", 9, seqnums="T"))     # an older numbering: its numbers say nothing

        def needed(uid, files):
            return g.marker(uid, files, self.j.journal_files()[1]).split(" ", 1)[1].split(",")
        own = ["system.journal 1", "user-1232.journal 2", *["user-7@x.journal 5"] * 2]     # the witness
        self.assertEqual(needed(1232, files), own)
        self.assertEqual(needed(None, files), ["system.journal 1", "user-1005.journal 3", "user-1232.journal 2", *["user-7@x.journal 5"] * 2])
        with self.assertRaises(g.Problem):
            g.marker(1232, f("system.journal", 1, entries=0) | f("user-7@x.journal", 9, seqnums="T"), self.j.journal_files()[1])

    def test_failures_stay_problems(self):
        w = self.world()
        self.j.fail = True
        with self.assertRaises(g.Problem):
            w.tick()
        self.j.fail = False
        with mock.patch("vault_gc.journal_files", lambda: ({}, [])), self.assertRaises(g.Problem):
            w.tick()

    def test_a_directory_that_may_not_be_read_is_a_problem(self):
        with mock.patch("vault_gc.journal_files", self.real_files), mock.patch("vault_gc.MACHINE_ID", os.devnull), \
                mock.patch("vault_gc.os.listdir", side_effect=PermissionError), self.assertRaisesRegex(g.Problem, "PermissionError"):
            g.journal(UNITS[1], "", self.UIDS)

    def test_the_state_file_takes_both_forms(self):
        self.dub()
        w = self.world()
        w.st["cursors"][UNITS[1]] = "@s=S;i=1 f1"
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "state.json")
            with open(p, "w") as f:
                f.write(json.dumps(w.st))
            self.assertEqual(g.load(p, w.now), w.st)


class Reboot(unittest.TestCase):
    """The whole program over boots: Webtor answers late, and journald has
    deleted some files (SystemMaxFiles decides how many) in the meantime."""
    UNITS = [*UNITS, "nuvio-addon.service"]
    OWNER = {UNITS[0]: 1227, UNITS[1]: 1232, "nuvio-addon.service": 1234}
    PLAYS = {UNITS[0]: thp(A), UNITS[1]: Quiet.PLAY, "nuvio-addon.service": f"opened infohash={A}"}

    def say(self, unit, message="x"):
        self.j.log(f"user-{self.OWNER[unit]}", unit, message)

    def run_program(self, what, d, up):
        with (mock.patch("vault_gc.uptime", lambda: up), mock.patch("vault_gc.time.time", lambda: self.w.now),
              mock.patch.dict(os.environ, {"VAULT_GC_CONFIG": d + "/config", "CREDENTIALS_DIRECTORY": d, "VAULT_GC_BOOT_GRACE": "900"}),
              mock.patch("vault_gc.Webtor", lambda cfg, key: self.w), mock.patch("vault_gc.log")):
            g.main(["x", what])

    def boots(self, played_by, deleted, late, down, quiet):
        """A film is played just before a boot (or after it, `down`), then
        come `late` runs without an answer from Webtor: the program's age of
        the film never exceeds the true one. The unit was `quiet` before (its
        cursor is a marker) or the last run read a line of it."""
        self.j = j = Journald()
        self.w = w = World(A, B)
        w.say = lambda message, at=None: self.say(UNITS[0], message)
        with (tempfile.TemporaryDirectory() as d, contextlib.ExitStack() as stack):
            for name in ("journal_files", "journalctl", "opens", "file_mark", "given_up"):
                stack.enter_context(mock.patch(f"vault_gc.{name}", getattr(j, name)))
            clock = [0.0]
            stack.enter_context(mock.patch("vault_gc.time.sleep", lambda n: clock.append(clock.pop() + n)))
            stack.enter_context(mock.patch("vault_gc.time.monotonic", lambda: clock[0]))
            stack.enter_context(mock.patch("vault_gc.os.fsync"))
            with open(d + "/config", "w") as f:
                json.dump({"days": 4, "units": self.UNITS, "uids": {u: self.OWNER[u] for u in self.UNITS},
                           "stateDir": d, "metrics": d + "/prom"}, f)
            open(d + "/key", "w").close()

            def go_on(seconds, what="track", up=9e5):
                w.now += seconds
                j.now = w.now
                j.log("system", "init.service")
                self.run_program(what, d, up)

            def state():
                with open(d + "/state.json") as f:
                    return json.load(f)
            # the file of the unit that plays is the oldest: it goes first
            j.files = []
            for u in sorted(self.UNITS, key=lambda u: u != played_by):
                self.say(u)
            go_on(0)

            def day():
                """The daily run too, which tests the record."""
                for _ in range(12):
                    self.say(UNITS[0], thp("f" * 40, bytes_=10**9))
                    go_on(7200)
                go_on(0, "gc")
            for _ in range(3):
                day()
            self.assertEqual((state()["restarts"], g.idle(state(), A)), (0, 3 * g.DAY))

            if not quiet:
                self.say(played_by)
                go_on(600)
                self.assertFalse(state()["cursors"][played_by].startswith("@"))

            # the boot: what was written since the last run is unread
            if not down:
                self.say(played_by, self.PLAYS[played_by])
                at = w.now
            j.rotate()
            j.log("system", "init.service", "boot")
            if down:
                self.say(played_by, self.PLAYS[played_by])
                at = w.now
                j.rotate()          # the clock is set back
                j.log("system", "init.service")
            self.say(UNITS[0])
            j.vacuum(deleted)
            w.down = g.NotYet("Webtor answered 502 to GET vault")
            before = state()
            for n in range(late):       # the grace time ends with the third
                with contextlib.suppress(SystemExit) if n == 3 else contextlib.nullcontext():
                    go_on(240, up=240 * (n + 1))
                    self.assertLess(n, 3)
                self.assertEqual(state(), before)
            w.down = False
            for _ in range(3):
                go_on(600)
                self.assertLessEqual(g.idle(state(), A), w.now - at, (played_by, deleted, late, down, quiet))
            for _ in range(2):
                day()
                self.assertLessEqual(g.idle(state(), A), w.now - at, (played_by, deleted, late, down, quiet))
            self.assertNotIn(A, w.released)     # due a day after the boot by its old clock
            return state()

    def test_no_film_is_older_than_its_last_playback(self):
        for played_by in self.UNITS:
            for down in (False, True):
                for late in (0, 3, 4):
                    for deleted in (0, 1, 2, 3, 4, 9):
                        for quiet in (True, False):
                            st = self.boots(played_by, deleted, late, down, quiet)
                            if deleted == 0:    # nothing lost, nothing restarted
                                self.assertEqual(st["restarts"], 0)


class LastLook(unittest.TestCase):
    """The whole program from a film's release to Webtor's reaper, 24 h later
    at a full hour. Until then a film somebody wants must be pledged again,
    by the run that learns of it: the next one may come after the reaper."""
    PLAYS = {"started": [thp(A, end=False)], "played": [thp(A, end=False), thp(A)],
             "opened": [f"opened infohash={A}"], "dub": [Quiet.PLAY], "needed by a dub": [f"needs infohash={A}"],
             "opened, unknown which": ["opened infohash=unknown"]}

    def setUp(self):
        self.d = self.enterContext(tempfile.TemporaryDirectory())
        self.clock, self.canaries, self.during = 0.0, [], None
        with open(self.d + "/config", "w") as f:
            json.dump({"days": 30, "units": UNITS, "uids": {}, "stateDir": self.d, "metrics": self.d + "/prom"}, f)
        open(self.d + "/key", "w").close()
        for name, new in (("journal", lambda unit, cursor, uids: self.w.read(unit, cursor)), ("Webtor", lambda cfg, key: self.w),
                          ("time.sleep", self.sleep), ("time.monotonic", lambda: self.clock), ("time.time", lambda: self.w.now),
                          ("uptime", lambda: 9e5), ("os.fsync", lambda fd: None), ("log", lambda msg: None)):
            self.enterContext(mock.patch(f"vault_gc.{name}", new))
        self.enterContext(mock.patch.dict(os.environ, {"VAULT_GC_CONFIG": self.d + "/config", "CREDENTIALS_DIRECTORY": self.d,
                                                       "VAULT_GC_BOOT_GRACE": "900"}))

    def sleep(self, seconds):
        self.clock += seconds

    month = {}      # what world() simulated, by its films

    def world(self, *due):
        """B is watched every day; `due` were last watched 31 days ago."""
        self.during = None
        if due not in self.month:
            w = World(B, *due)
            for _ in range(31):
                w.pass_days(1, gc=False)
                w.play(B)
                g.announce(w.st, 30)
            w.st["proven"] = w.st["clock"]
            self.month[due] = w.now, json.dumps(w.st)
        self.w = w = World(B, *due)
        w.now, w.st = self.month[due][0], json.loads(self.month[due][1])
        canary = w.canary

        def watched(h, nonce):
            self.canaries.append((w.now, h))
            canary(h, nonce)
            if self.during:
                self.during()
        w.canary = watched
        w.rows = []

        def read(unit, cursor):
            """As journalctl: what is after the cursor, however often asked."""
            if unit != UNITS[0]:
                return [], "c", False
            new = w.rows[int(cursor) if cursor.isdigit() else 0:]
            events = [(t, g.parse(m)) for t, m in new if m != "GAP"]
            return [e for e in events if e[1]], str(len(w.rows)), any(m == "GAP" for _, m in new)
        w.read = read
        self.put(w.st)
        return w

    def put(self, st):
        with open(self.d + "/state.json", "w") as f:
            json.dump(st, f)
        open(self.d + "/state.json.begun", "w").close()

    def state(self):
        with open(self.d + "/state.json") as f:
            return json.load(f)

    def metrics(self):
        with open(self.d + "/prom") as f:
            return f.read()

    def run_program(self, what="track", after=0):
        """Its exit status when it fails."""
        self.w.now += after
        try:
            g.main(["x", what])
        except (SystemExit, KeyError) as e:
            return str(e) or "failed"
        return ""

    def released(self, *films, hours=23):
        """`films` were released `hours` ago, the last run was just now."""
        w = self.world(*films)
        self.assertEqual(self.run_program("gc"), "")
        self.assertEqual((sorted(w.released), set(w.vault)), (sorted(films), {B}))
        self.canaries.clear()
        for _ in range(int(hours * 2) - 1):
            self.assertEqual(self.run_program(after=1800), "")
        self.assertEqual(self.canaries, [])
        return w

    def test_every_film_gets_one_look_in_its_last_hour(self):
        w = self.world(A)
        self.run_program("gc")
        at = {A: w.now}
        self.canaries.clear()
        for _ in range(2 * 2):          # a second film, released 2 h later
            self.run_program(after=1800)
        w.vault[C] = 10**10
        self.run_program()
        st = self.state()
        st["films"][C] |= {"since": st["clock"] - 31 * g.DAY, "notices": [1.0, 2.0, 3.0]}
        self.put(st)
        self.run_program("gc")
        at[C] = w.now
        self.assertEqual(w.released, [A, C])
        self.canaries.clear()
        for _ in range(2 * 40):
            self.assertEqual(self.run_program(after=1800), "")
        self.assertEqual([t for t, _ in self.canaries], [at[A] + 23 * 3600, at[C] + 23 * 3600])
        self.assertEqual({h for _, h in self.canaries}, {B})        # asked for one that is stored
        self.assertEqual(w.pledged, [])

    def test_a_look_that_fails_takes_the_film_back_at_once(self):
        def fails(error):
            def read(unit, cursor):
                raise error
            return lambda: setattr(self.w, "read", read)
        for name, broken in (("not in the record", lambda w: setattr(w, "canary_logged", False)),
                             ("refused", lambda w: setattr(w, "canary_ok", False)),
                             ("a bug", lambda w: setattr(w, "canary", mock.Mock(side_effect=KeyError("id")))),
                             ("the journal hangs", lambda w: setattr(self, "during", fails(g.Problem("journalctl failed (-9)")))),
                             ("the journal, a bug", lambda w: setattr(self, "during", fails(KeyError("x")))),
                             ("Webtor hangs", lambda w: setattr(w, "canary", mock.Mock(side_effect=g.NotYet("TimeoutError"))))):
            for films in ((A,), (C, A), (A, C)):
                with self.subTest(name, films=films):
                    w = self.released(*films)
                    broken(w)
                    self.assertNotEqual(self.run_program(after=1800), "")
                    self.assertEqual(set(w.vault), {B, *films})
                    self.assertFalse(any(x["looked"] for x in self.state()["leaving"].values()))
                self.during = None

    def test_a_film_wanted_during_the_look_is_kept_at_once(self):
        for name, lines in self.PLAYS.items():
            for what in ("track", "gc"):
                with self.subTest(name, what=what):
                    w = self.released(A)
                    self.during = lambda: [self.w.say(m) for m in lines]
                    self.assertEqual(self.run_program(what, after=1800), "")
                    self.assertIn(A, w.vault)
                    self.during = None
                    self.assertEqual(self.run_program(after=600), "")
                    self.assertEqual((self.state()["leaving"], self.state()["removed_items"]), ({}, 0))

    def test_a_gap_found_by_the_look_keeps_the_film_at_once(self):
        for what in ("track", "gc"):
            with self.subTest(what):
                w = self.released(A)
                self.during = lambda: self.w.say("GAP")
                self.run_program(what, after=1800)
                self.assertIn(A, w.vault)
                self.during = None

    def test_a_refused_pledge_is_tried_again(self):
        w = self.released(A)
        self.during = lambda: self.w.say(self.PLAYS["started"][0])
        w.refuse = True
        for n in range(3):          # loud, and again at once
            self.assertEqual(self.run_program(after=5 if n else 1800), "75")
            self.assertIn("webtor_vault_gc_ok 0", self.metrics())
        self.assertNotIn(A, w.vault)
        w.refuse, self.during = False, None
        self.assertEqual(self.run_program(after=5), "")
        self.assertIn(A, w.vault)
        self.assertIn("webtor_vault_gc_ok 1", self.metrics())

    def test_the_daily_run_hands_a_refused_pledge_to_track(self):
        for seconds in (0, 200, 1e9):   # Webtor refuses for so long
            w = self.released(A)
            self.during = lambda: self.w.say(self.PLAYS["started"][0])
            pledge, end = w.pledge, self.clock + seconds

            def refuses(h, timeout=15):
                if self.clock < end:
                    raise g.Problem("422")
                pledge(h)
            w.pledge = refuses
            self.assertEqual(self.run_program("gc", after=1800), "" if seconds < 1e9 else "75")
            self.assertEqual((A in w.vault, self.state()["gc"]["problem"]), (seconds < 1e9, ""))
        w.pledge = pledge
        w.refuse, self.during = False, None
        self.assertEqual(self.run_program(after=5), "")
        self.assertIn(A, w.vault)

    def test_a_failure_without_a_released_film_waits_for_the_timer(self):
        w = self.world()
        w.down = True
        self.assertEqual(self.run_program(after=600), "1")
        w = self.released(A)
        w.down = w.refuse = True
        self.assertEqual(self.run_program(after=600), "75")
        for broken in ({"films": mock.Mock(side_effect=KeyError("x"))}, {"films": mock.Mock(side_effect=g.Problem("500"))}):
            with mock.patch.multiple(w, **broken):
                self.assertEqual(self.run_program(after=5), "75")
                self.assertIn("webtor_vault_gc_ok 0", self.metrics())
        with mock.patch("vault_gc.fcntl.flock", side_effect=BlockingIOError):
            self.assertEqual(self.run_program(after=5), "75")
        with mock.patch("vault_gc.uptime", lambda: 60):
            w.down = g.NotYet("502")
            self.assertEqual(self.run_program(after=5), "75")       # also while the host boots

    def test_a_look_after_an_outage_past_the_reapers_time(self):
        """The reaper was off too: it comes at the next full hour."""
        for hours, looked in ((14, False), (22, False), (23, True)):
            for refuse in (False, True):
                with self.subTest(hours=hours, refuse=refuse):
                    w = self.released(A, hours=min(hours, 23))
                    self.assertEqual(self.run_program(after=2400 if looked else 60), "")
                    self.assertEqual(self.state()["leaving"][A]["looked"], looked)
                    w.refuse = refuse
                    self.assertEqual(self.run_program(after=12 * 3600), "75" if refuse else "")
                    w.refuse = False
                    self.assertEqual(self.run_program(after=5), "")
                    self.assertIn(A, w.vault)

    def test_wanted_between_the_plan_and_the_deletion(self):
        choose = g.choose

        def planned(then):
            def chosen(st, days):
                out = choose(st, days)
                self.assertIn(A, out)
                then()
                return out
            return mock.patch("vault_gc.choose", chosen)
        for name, lines in self.PLAYS.items():
            with self.subTest(name):
                w = self.world(A)
                with planned(lambda: [w.say(m) for m in lines]):
                    self.run_program("gc")
                self.assertEqual((w.released, set(w.vault)), ([], {A, B}))
            with self.subTest(name, while_another_goes=True):
                w = self.world(A, C)
                release = w.release

                def first(h):
                    release(h)
                    if len(w.released) == 1:
                        for m in lines:
                            w.say(m.replace(A, ({A, C} - {h}).pop()))
                w.release = first
                self.run_program("gc")
                self.assertEqual(len(w.released), 1)
        for error in (g.Problem("journalctl failed (-9)"), KeyError("x")):
            with self.subTest(str(error)):
                w = self.world(A)

                def read(unit, cursor):
                    raise error
                with planned(lambda: setattr(w, "read", read)):
                    self.run_program("gc")
                self.assertEqual(w.released, [])
        with self.subTest("a gap"):
            w = self.world(A)
            with planned(lambda: w.say("GAP")):
                self.run_program("gc")
            self.assertEqual(w.released, [])

    def test_wanted_right_after_the_release(self):
        for name, lines in self.PLAYS.items():
            with self.subTest(name):
                w = self.world(A)
                release = w.release

                def then(h):
                    release(h)
                    for m in lines:
                        w.say(m)
                w.release = then
                self.run_program("gc")
                self.assertEqual(w.released, [A])
                self.run_program(after=600)
                self.assertIn(A, w.vault)

    def real_time(self, wanted_at, lines, late=None, kill=None, down=(), wall=()):
        """From the release at 05:30 with the timer (every 10 min and at
        :59:20), systemd's restarts and the reaper at each full hour. `lines`
        come at `wanted_at` s after the release; no run between `late`;
        Webtor and its reaper are off in the `down` spans; the run due at
        kill[0] is killed before its kill[1]-th effect; `wall`: from when on
        the wall clock is off by how much. Returns whether the film was
        deleted, and whether that kill happened."""
        w = self.world(A)
        w.now += 5.5 * 3600 - w.now % g.DAY + g.DAY
        w.say(thp("f" * 40, bytes_=10**9))
        self.run_program()              # a day without runs: 2 h by the clock
        st = self.state()
        st["films"][A]["since"], st["proven"] = 0.0, st["clock"]
        self.put(st)
        self.assertEqual(self.run_program("gc"), "")
        self.assertEqual(w.released, [A])
        start, gone, said, killed, again = w.now, False, False, False, None
        off = lambda span, t: bool(span) and span[0] <= t < span[1]
        shift = lambda t: next((by for at, by in reversed(wall) if t >= at), 0)
        t = 0
        while t < 26 * 3600 - min([0, *(by for _, by in wall)]):
            t = min(x for x in (t - t % 600 + 600, t - t % 3600 + 1760 + (3600 if t % 3600 >= 1760 else 0), again) if x and x > t)
            again = None
            if not said and t >= wanted_at:
                w.now, said = start + wanted_at + shift(wanted_at), True
                for m in lines:
                    w.say(m)
            w.now = start + t + shift(t)
            w.down = g.NotYet("502") if any(off(d, t) for d in down) else False
            w.refuse = bool(w.down)
            reaper = t % 3600 == 1800 and not w.down
            if reaper and t + shift(t) >= g.DAY and A not in w.vault and not gone:
                gone = True             # Webtor deletes it, for good
            if off(late, t):
                continue
            if kill and t >= kill[0] and not killed:
                killed = self.killed_run(kill[1])
                again = t + 5
                kill = kill if killed else None
            elif self.run_program() == "75":
                again = t + 5
        self.assertTrue(said)
        w.down = w.refuse = False
        return gone, killed

    def killed_run(self, n, what="track"):
        """SIGKILL before the n-th thing the run does to the world."""
        class Killed(BaseException):
            pass
        left = [n]

        def deadly(f):
            def run(*a, **kw):
                if left[0] == 0:
                    raise Killed
                left[0] -= 1
                return f(*a, **kw)
            return run
        w = self.w
        names = ("films", "pledge", "release", "canary", "read")
        kept = {k: getattr(w, k) for k in names}
        try:
            for k in names:
                setattr(w, k, deadly(kept[k]))
            with mock.patch("vault_gc.write", self.half_way(deadly)):
                self.run_program(what)
            return False
        except Killed:
            return True
        finally:
            for k in names:
                setattr(w, k, kept[k])

    @staticmethod
    def half_way(deadly):
        write = g.write

        def run(path, text, mode):
            deadly(lambda: None)()
            write(path, text, mode)
        return run

    def test_in_real_time_a_wanted_film_outlives_the_reaper(self):
        gone, _ = self.real_time(25.9 * 3600, [])
        self.assertTrue(gone)           # the test's reaper works
        for name, lines in self.PLAYS.items():
            for at in (1, 12 * 3600, 23 * 3600 - 1, 23 * 3600 + 1, 23.5 * 3600, 24 * 3600 + 1, 24.5 * 3600 - 45):
                with self.subTest(name, at=at / 3600):
                    self.assertFalse(self.real_time(at, lines)[0])

    def test_in_real_time_late_runs(self):
        """No run for a while, over the time of the last look or up to the
        reaper: a film wanted before is kept, and so is every other one."""
        H = 3600
        for late in ((22 * H, 23.6 * H), (22.9 * H, 24.4 * H), (20 * H, 24.4 * H)):
            for lines in (self.PLAYS["played"], []):
                with self.subTest(late=late, wanted=bool(lines)):
                    self.assertFalse(self.real_time(late[0] + 60, lines, late=late)[0])
        # Webtor and its reaper off for hours, over the reaper's time
        for down in ((14 * H, 25.9 * H), (23.2 * H, 25.8 * H), (24.3 * H, 25.9 * H)):
            for lines in (self.PLAYS["played"], []):
                with self.subTest(down=down, wanted=bool(lines)):
                    self.real_time(down[0] - 60, lines, late=down, down=[down])
                    self.assertEqual(self.run_program(after=60), "")
                    self.assertIn(A, self.w.vault)

    def test_the_clock_is_set_during_the_daily_run(self):
        """Its test request may take minutes; Webtor notes the time after."""
        for step in (3 * 3600, -3 * 3600):
            with self.subTest(step):
                w = self.world(A)

                def once():
                    w.now += step
                    self.during = None
                self.during = once
                self.assertEqual(self.run_program("gc"), "")
                self.assertEqual((w.released, self.state()["leaving"][A]["at"]), ([A], w.now))

    def test_a_look_before_the_clock_was_set_back_is_void(self):
        self.released(A)
        self.run_program(after=1800)
        self.assertTrue(self.state()["leaving"][A]["looked"])
        self.run_program(after=-3600)
        self.assertFalse(self.state()["leaving"][A]["looked"])

    def test_one_full_hour_proves_no_deletion(self):
        """Webtor's reaper may fail or be slow once."""
        w = self.released(A)
        at = self.state()["leaving"][A]["at"]
        self.assertEqual(self.state()["leaving"][A]["reaps"], 0)
        while self.state()["leaving"][A]["reaps"] < 1:
            self.assertEqual(self.run_program(after=600), "")
            self.assertLess(w.now - at, 25.5 * 3600)
        w.say(thp(A, bytes_=1000, seconds=0.1))
        self.run_program(after=600)
        self.assertIn(A, w.vault)

    def test_refused_after_a_long_outage(self):
        w = self.released(A)
        for _ in range(7):
            self.run_program(after=600)
        w.refuse = True
        self.assertEqual(self.run_program(after=13 * 3600), "75")
        w.refuse = False
        self.assertEqual(self.run_program(after=5), "")
        self.assertIn(A, w.vault)

    def pledged_after(self, w):
        """Seconds from now to each pledge."""
        start, pledge, out = self.clock, w.pledge, []

        def noted(h, timeout=15):
            pledge(h)
            out.append(self.clock - start)
        w.pledge = noted
        return out

    def test_a_daily_run_that_fails_minutes_before_the_reaper(self):
        """Its test may go on for 5 min and more: not the film's taking back."""
        for name, how in (("refused", "canary_ok"), ("blind", "canary_logged")):
            with self.subTest(name):
                w = self.released(A)
                self.run_program(after=1800)
                self.assertTrue(self.state()["leaving"][A]["looked"])
                self.run_program(after=600)
                setattr(w, how, False)
                at = self.pledged_after(w)
                self.assertEqual(self.run_program("gc", after=2100), "")
                self.assertLessEqual(at[0], 0 if name == "refused" else 120)
                self.assertNotEqual(self.state()["gc"]["problem"], "")
        for name, lines in self.PLAYS.items():
            for what in ("track", "gc"):
                with self.subTest(name, what=what):     # read by a test that goes on
                    w = self.released(A)
                    w.canary_logged = False
                    self.during = lambda: [w.say(m) for m in lines]
                    at = self.pledged_after(w)
                    self.run_program(what, after=1800)
                    self.assertEqual(at[0], 0)

    def test_the_last_look_ends_in_time(self):
        for how in ("canary_ok", "canary_logged"):
            w = self.released(A)
            setattr(w, how, False)
            start = self.clock
            self.assertEqual(self.run_program(after=1800), "75")
            self.assertLess(self.clock - start, 300)

    def test_a_daily_run_without_an_answer_while_a_film_is_at_stake(self):
        w = self.released(A)
        w.down = w.refuse = True
        self.assertEqual(self.run_program("gc", after=600), "75")
        w = self.world(B)
        w.down = True
        self.assertEqual(self.run_program("gc", after=600), "")

    def test_an_unexpected_error_in_the_daily_test_forgets_nothing(self):
        w = self.released(A)
        self.run_program(after=1800)
        w.refuse = True
        with mock.patch.object(w, "canary", mock.Mock(side_effect=KeyError("id"))):
            self.assertNotEqual(self.run_program("gc", after=600), "")
        self.assertEqual(self.run_program(after=5), "75")
        w.refuse = False
        self.assertEqual(self.run_program(after=5), "")
        self.assertIn(A, w.vault)
        w = self.released(A)            # the error itself is loud too
        with mock.patch.object(w, "canary", mock.Mock(side_effect=KeyError("id"))):
            self.assertNotEqual(self.run_program("gc", after=600), "")
        self.assertIn(A, w.vault)

    def test_a_hanging_file_list_does_not_delay_the_taking_back(self):
        """Webtor answers for the pledge, but not for the file sizes."""
        for name, lines in self.PLAYS.items():
            with self.subTest(name):
                w = self.released(A)
                self.run_program(after=1800)

                def hangs(h):
                    self.clock += 60
                    raise g.NotYet("TimeoutError")
                w.videos = hangs
                for h in (B, C, A):     # others touched too
                    w.say(thp(h, bytes_=1000, seconds=0.1))
                for m in lines:
                    w.say(m)
                at = self.pledged_after(w)
                self.run_program(after=600)
                self.assertEqual(at, [0])

    def test_hanging_file_lists_cost_one_wait(self):
        """The run at :59:20 must not wait for the one before."""
        many = [f"{n:040x}" for n in range(12)]
        w = self.released(A)
        w.vault |= {h: 10**10 for h in many}
        self.run_program(after=600)

        def hangs(h):
            self.clock += 60
            raise g.NotYet("TimeoutError")
        w.videos = hangs
        for h in many:
            w.say(thp(h, bytes_=1000, seconds=0.1))
        start = self.clock
        self.assertEqual(self.run_program(after=600), "")
        self.assertEqual(self.clock - start, 60)
        st = self.state()
        self.assertEqual({g.idle(st, h) for h in many}, {0.0})      # in doubt played

    def test_a_slow_pledge_does_not_make_the_record_blind(self):
        w = self.released(A, C)
        self.during = lambda: [w.say(self.PLAYS["started"][0].replace(A, h)) for h in (A, C)]
        read, seen = w.read, []

        def late(unit, cursor):
            """The test's own lines come a second later."""
            events, cur, hole = read(unit, cursor)
            if any(e["mark"] for _, e in events) and not seen:
                seen.append(1)
                own = [x for x in events if x[1]["mark"]]
                rows = [r for r in w.rows if g.MARK in r[1]]
                w.rows[:] = [r for r in w.rows if r not in rows]
                cur = str(len(w.rows))
                w.rows += rows
                events = [x for x in events if x not in own]
            return events, cur, hole
        w.read = late
        pledge = w.pledge

        def slow(h, timeout=15):
            self.clock += 61
            pledge(h)
        w.pledge = slow
        self.assertEqual(self.run_program(after=1800), "")
        self.assertEqual((seen, self.state()["blind"], set(w.vault)), ([1], False, {A, B, C}))

    def test_what_was_read_counts_before_the_files_are_asked(self):
        """Webtor's file lists may hang; the film is back already."""
        w = self.released(A)
        order, pledge = [], w.pledge
        w.pledge = lambda h, timeout: (order.append("pledge"), pledge(h))
        w.videos = lambda h: order.append("files") or {}
        w.say(thp(A, bytes_=1000, seconds=0.1))
        self.run_program(after=600)
        self.assertEqual(order, ["pledge", "files"])

    def test_an_overdue_film_is_back_before_the_journal_is_read(self):
        """The journal may hang too."""
        w = self.released(A)
        order, pledge, read = [], w.pledge, w.read
        w.pledge = lambda h, timeout: (order.append("pledge"), pledge(h))
        w.read = lambda unit, cursor: order.append("read") or read(unit, cursor)
        self.run_program(after=3900)        # no look within 23.5 h
        self.assertEqual(order[:2], ["pledge", "read"])

    def test_a_blind_test_with_a_hanging_pledge_ends(self):
        w = self.released(A)
        w.canary_logged = False
        self.during = lambda: w.say(self.PLAYS["started"][0])

        def hangs(h, timeout=15):
            self.clock += 60
            raise g.NotYet("TimeoutError")
        w.pledge = hangs
        start = self.clock
        self.assertEqual(self.run_program(after=1800), "75")
        self.assertLess(self.clock - start, 600)

    def test_a_refusal_ends_when_the_film_is_listed(self):
        w = self.world(A)
        w.release = mock.Mock(side_effect=g.NotYet("TimeoutError"))
        self.run_program("gc")
        w.canary_ok, w.refuse = False, True
        self.run_program("gc", after=60)
        self.assertEqual(self.run_program(after=5), "")

    def test_a_refusal_after_a_failed_daily_test_is_loud(self):
        w = self.released(A)
        self.run_program(after=1800)
        w.canary_ok, w.refuse = False, True
        self.assertEqual(self.run_program("gc", after=600), "75")
        # refused for 3 s only: taken back while the test still goes on
        w = self.released(A)
        self.run_program(after=1800)
        w.canary_ok = False
        end, pledge = self.clock + 3, w.pledge

        def refuses(h, timeout=15):
            if self.clock < end:
                raise g.Problem("422")
            pledge(h)
        w.pledge = refuses
        at = self.pledged_after(w)
        self.run_program("gc", after=600)
        self.assertEqual(at[0], 3)

    def test_an_error_while_lines_are_used_reads_them_again(self):
        w = self.released(A)
        self.during = lambda: [w.say(m) for m in self.PLAYS["played"]]
        feed = g.feed

        def fails(st, t, ev):
            if ev["hash"] == A:
                raise KeyError("x")
            feed(st, t, ev)
        with mock.patch("vault_gc.feed", fails):
            self.assertEqual(self.run_program(after=1800), "75")
        first = next(n for n, (_, m) in enumerate(w.rows) if m == self.PLAYS["played"][0])
        self.assertLessEqual(int(self.state()["cursors"][UNITS[0]]), first)
        self.during = None
        self.assertEqual(self.run_program(after=5), "")
        self.assertLess(g.idle(self.state(), A), 60)

    def test_a_release_that_takes_effect_late(self):
        """The answer was lost, the pledge still there at the next run."""
        for name, lines in self.PLAYS.items():
            with self.subTest(name):
                w = self.world(A)
                w.release = mock.Mock(side_effect=g.NotYet("TimeoutError"))
                self.run_program("gc")
                self.assertEqual(self.run_program(after=5), "")
                del w.vault[A]
                for m in lines:
                    w.say(m)
                self.assertEqual(self.run_program(after=60), "")
                self.assertIn(A, w.vault)
        w = self.world(A)               # it never took effect
        w.release = mock.Mock(side_effect=g.NotYet("TimeoutError"))
        self.run_program("gc")
        for _ in range(2):
            self.run_program(after=600)
        st = self.state()
        self.assertEqual((st["leaving"], st["removed_items"]), ({}, 0))
        self.assertGreater(g.idle(st, A), 30 * g.DAY)

    def test_a_film_not_proven_deleted_is_not_forgotten(self):
        """Runs 20 min apart prove nothing."""
        w = self.released(A)
        self.run_program(after=1800)
        for _ in range(3 * 14):
            self.assertEqual(self.run_program(after=1200), "")
        self.assertEqual(w.pledged, [])
        w.say(thp(A, bytes_=1000, seconds=0.1))
        self.run_program(after=1200)
        self.assertIn(A, w.vault)

    def test_a_release_noted_by_an_older_version(self):
        self.released(A)
        st = self.state()
        del st["leaving"][A]["reaps"]
        self.put(st)
        self.assertEqual(self.run_program(after=60), "")
        new = self.state()
        self.assertEqual((new["leaving"][A]["reaps"], new["restarts"]), (0, st["restarts"]))
        with open(self.d + "/state.json.leaving", "w") as f:
            json.dump({A: 10**10}, f)
        self.assertEqual(g.recover(self.d + "/state.json", self.w.now, "x")["leaving"][A]["reaps"], 0)

    def test_a_daily_run_killed_anywhere_forgets_no_release(self):
        for name, lines in self.PLAYS.items():
            n, killed, gone = 0, True, 0
            while killed:
                w = self.world(A, C)
                killed = self.killed_run(n, "gc")
                gone += killed and bool(w.released)
                for h in (A, C):
                    for m in lines:
                        w.say(m.replace(A, h))
                with self.subTest(name, n=n):
                    self.assertEqual(self.run_program(after=5), "")
                    self.assertEqual(set(w.vault), {A, B, C})
                n += 1
            self.assertGreater(gone, 3)

    def test_a_released_film_wanted_while_another_goes(self):
        for name, lines in self.PLAYS.items():
            with self.subTest(name):
                w = self.world(A, C)
                release = w.release

                def then(h):
                    release(h)
                    if len(w.released) == 1:
                        for m in lines:
                            w.say(m.replace(A, h))
                w.release = then
                self.run_program("gc")
                self.assertIn(w.released[0], w.vault)       # by the same run

    def test_a_refused_pledge_is_not_forgotten_after_a_day(self):
        """Only opened, and Webtor refuses for longer than a film may take."""
        w = self.released(A)
        self.assertEqual(self.run_program(after=1800), "")
        self.assertTrue(self.state()["leaving"][A]["looked"])
        w.say(thp(A, bytes_=1000, seconds=0.1))
        w.refuse = True
        for _ in range(4 * 6):
            self.assertEqual(self.run_program(after=600), "75")
        w.refuse = False
        self.assertEqual(self.run_program(after=5), "")
        self.assertIn(A, w.vault)

    def test_in_real_time_two_short_outages(self):
        H = 3600
        down = [(24.3 * H, 24.99 * H), (25.3 * H, 25.99 * H)]
        for name in ("opened", "played"):
            lines = self.PLAYS[name]
            with self.subTest(name):
                self.real_time(25.995 * H, lines, down=down)
                self.run_program(after=300)
                self.assertIn(A, self.w.vault)

    def test_in_real_time_the_clock_is_set(self):
        """Webtor's reaper goes by the wall clock; whole hours, so that it
        still comes at the test's full hours."""
        H = 3600
        for wall in ([(10 * H, -3 * H)], [(10 * H, -13 * H)], [(10 * H, 7 * H), (10.25 * H, 0)],
                     [(23.2 * H, -2 * H)], [(24.2 * H, -5 * H)], [(12 * H, -1 * H), (15 * H, -2 * H), (20 * H, -3 * H)]):
            back = -wall[-1][1]
            for name in ("opened", "started", "played", "opened, unknown which"):
                for wanted in (10.1 * H, 23.1 * H + back, 24.3 * H + back):
                    with self.subTest(name, wall=wall, wanted=wanted / H):
                        self.assertFalse(self.real_time(wanted, self.PLAYS[name], wall=wall)[0])

    def test_an_outage_never_makes_a_film_count_as_gone(self):
        """Off just before the reaper's time, for minutes to days."""
        H = 3600
        for off in (0.4 * H, 0.9 * H, 1.1 * H, 1.9 * H, 3 * H, 50 * H):
            for what in ("a gap", "a failed read", "blind"):
                with self.subTest(off=off / H, what=what):
                    w = self.released(A)
                    self.run_program(after=1800)
                    for _ in range(2):
                        self.run_program(after=600)
                    self.assertTrue(self.state()["leaving"][A]["looked"])
                    # 24 h 50 min after the release, the reaper comes at 24 h 55
                    while w.now - self.state()["leaving"][A]["at"] < 24.8 * H:
                        self.run_program(after=600)
                    self.assertEqual(w.pledged, [])
                    if what == "a gap":
                        w.say("GAP")
                    elif what == "a failed read":
                        w.read = mock.Mock(side_effect=g.Problem("journalctl failed"))
                    else:
                        w.canary_logged = False
                    self.run_program(after=off)
                    if what != "blind" or off > g.OUTAGE:
                        self.assertIn(A, w.vault)

    def test_in_real_time_killed_runs(self):
        for name in ("started", "played", "opened"):
            for wanted, at in ((22.9 * 3600, 23 * 3600), (24.4 * 3600, 24.4 * 3600 + 1)):
                n = 0
                while True:
                    with self.subTest(name, at=at, n=n):
                        gone, killed = self.real_time(wanted, self.PLAYS[name], kill=(at, n))
                        self.assertFalse(gone)
                    if not killed:
                        break
                    n += 1
                self.assertGreater(n, 5)


class Headers(unittest.TestCase):
    def test_journal_files(self):
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(os.path.join(d, "m"))
            for name, text in (("id", b"m\n"), ("m/system.journal", b"LPKSHHRH" + bytes(16) + b"\1" * 16 + bytes(32) + b"\2" * 16
                                                 + bytes(64) + struct.pack("<QQQ", 5, 9, 4) + bytes(96)),
                               ("m/user-1.journal", b"short"), ("m/other", b"x" * 300), ("m/user-2@x.journal~", b"x" * 300)):
                with open(os.path.join(d, name), "wb") as f:
                    f.write(text)
            with mock.patch("vault_gc.JOURNALS", (d, d + "/none")), mock.patch("vault_gc.MACHINE_ID", d + "/id"):
                files, paths = g.journal_files()
                self.assertEqual(files, {"01" * 16: (d + "/m/system.journal", "02" * 16, 5, 4)})
                self.assertEqual(paths, [d + "/m/" + n for n in ("system.journal", "user-1.journal", "user-2@x.journal~")])

                with mock.patch("vault_gc.opens", lambda paths: True):
                    self.assertEqual(g.openable(paths), (paths, {g.file_mark(d + "/m/user-2@x.journal~")}))

                def denied(path, *args):
                    if str(path).endswith("system.journal"):
                        raise PermissionError(path)
                    return open(path, *args)
                with mock.patch("vault_gc.open", denied, create=True), mock.patch("vault_gc.time.sleep"), \
                        mock.patch("vault_gc.opens", lambda paths: d + "/m/system.journal" not in paths):
                    self.assertEqual(g.journal_files(), ({}, paths))
                    self.assertEqual(g.openable(paths), (paths[1:], {g.file_mark(paths[0]), g.file_mark(paths[2])}))

    def test_what_journalctl_says(self):
        """Logged when it succeeds, in the Problem when it fails."""
        real = subprocess.Popen
        for code in (0, 1):
            with (mock.patch("vault_gc.subprocess.Popen", lambda cmd, **kw: real(
                    [sys.executable, "-c", f"import sys; sys.stderr.write('odd\\nwords'); sys.exit({code})"], **kw)),
                  mock.patch("vault_gc.log") as log):
                if code:
                    with self.assertRaisesRegex(g.Problem, "odd words"):
                        list(g.journalctl(["/j/a.journal"], "x"))
                else:
                    self.assertEqual(list(g.journalctl(["/j/a.journal"], "x")), [])
                    self.assertIn("odd words", log.call_args[0][0])

    def test_the_mark_outlives_the_renaming_only(self):
        with tempfile.TemporaryDirectory() as d:
            a, b = d + "/user-1.journal", d + "/user-1@x.journal~"
            with open(a, "w") as f:
                f.write("x")
            mark = g.file_mark(a)
            os.rename(a, b)
            self.assertEqual(g.file_mark(b), mark)
            os.utime(b, (1, 1))       # still written to: more is lost
            self.assertNotEqual(g.file_mark(b), mark)


class Api(unittest.TestCase):
    def test_video_sizes(self):
        def item(n, **kw):
            return {"type": "file", "media_format": "video", "path": f"/P/{n}.mkv", "size": 5} | kw
        w = self.web(None)
        pages = [[item(n) for n in range(100)],
                 [item("last"), item("s", media_format="subtitle"), {"type": "directory", "path": "/P", "size": 9}, item("0", size=0)]]
        asked = []

        def call(method, path, ok, timeout=60):
            asked.append(path)
            return 200, {"items": pages[len(asked) - 1], "items_count": 104}
        w.call = call
        got = w.videos(A)
        self.assertEqual((len(got), got[g.file_key("P/last.mkv")]), (101, 5))
        self.assertTrue(asked[1].endswith("offset=100"))
        for bad in ({}, {"items": None}, {"items": [item("a", path=None)], "items_count": 1}, {"items": [item("a")]}):
            with self.assertRaises(g.Problem):
                self.web(bad).videos(A)

    def test_canary_film_of_another_shape(self):
        for bad in ({}, {"items": None}, {"items": []}, {"items": [{"type": "file", "size": 1}]}, []):
            with self.assertRaises(g.Problem):
                self.web(bad).canary(A, "0")

    def web(self, answer):
        w = g.Webtor({"api": "http://127.0.0.1:1", "front": "http://127.0.0.1:1", "publicHost": "webtor.example"}, "k")
        w.call = lambda *a, **k: (200, answer)
        return w

    def test_only_stored_and_pledged_films(self):
        p = {"resource_id": A, "vaulted": True, "funded": True, "expired": False, "frozen": False, "amount": 2}
        rows = [p] + [p | {"resource_id": B} | x for x in
                      ({"vaulted": False}, {"funded": False}, {"expired": True}, {"frozen": True})]
        self.assertEqual(self.web({"pledges": rows}).films(), {A: 2 * g.GIB})
        for bad in ({}, {"pledges": [{}]}, {"pledges": [p | {"resource_id": "../x"}]}, {"pledges": None}):
            with self.assertRaises(g.Problem):
                self.web(bad).films()


if __name__ == "__main__":
    unittest.main()
