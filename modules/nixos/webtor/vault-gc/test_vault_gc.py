"""The rules of vault_gc.py without Webtor: a fake record and a fake API."""
import contextlib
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

    def pledge(self, h):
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

    def pass_days(self, n, gc=True):
        """A tick every two hours, a run a day; the run's problems. Somebody
        always plays something that is not in the vault."""
        problems = []
        for _ in range(round(n)):
            for _ in range(12):
                self.now += 7200
                self.tick()
            self.say(thp("f" * 40, bytes_=10**9))
            if gc:
                problems.append(self.gc())
        return [p for p in problems if p]

    def gc(self):
        self.tick()
        try:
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
        for hours, play, kept in ((25.5, False, False), (26.5, True, True), (40, True, False)):
            w = World(A)
            w.pass_days(30)
            released = w.st["leaving"][A]["clock"]
            while w.st["clock"] - released < hours * 3600:
                w.now += 1800
                w.tick()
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
        while w.st["clock"] - w.st["leaving"][A]["clock"] < 26 * 3600:
            w.now += 1800
            w.tick()
        w.hole = True
        w.tick()
        g.take_back(w.st, w)
        self.assertEqual((w.pledged, w.st["removed_items"]), ([], 1))

    def test_last_look_before_the_reaper(self):
        w = self.released()
        self.assertFalse(g.last_look(w.st))
        while w.st["clock"] - w.st["leaving"][A]["clock"] < 23 * 3600:
            w.now += 1800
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

    def test_outage_after_a_release(self):
        w = self.released()                    # 14 h ago
        w.now += 10 * 3600                     # the clock gains 2 h of these
        w.tick()
        self.assertTrue(g.last_look(w.st))
        w.now += 3 * 3600
        w.tick()
        self.assertEqual(g.unreaped(w.st), [])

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
        while w.st["clock"] - w.st["leaving"][A]["clock"] < 25.5 * 3600:
            w.now += 1800
            w.tick()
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

                def pledge(h, back=0.0 if up == 240 else 5.0):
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
        for name, stub in (("marker", lambda uid, files, paths: "@end f"), ("journal_files", lambda: ({}, ["/j/a.journal"])),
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
        with out("k1", "k2", message=play):
            ev, last, hole = g.journal(UNITS[1], "k1")
            self.assertEqual(([(t, e["hash"]) for t, e in ev], last, hole), ([(1.0, A)], "k2", False))
            ev, last, hole = g.journal(UNITS[1], "k0")
            self.assertEqual((len(ev), last, hole), (2, "k2", True))
        with out("k9"):
            self.assertEqual(g.journal(UNITS[0], ""), ([], "k9", False))
        for bad in (out(code=1), out("k1", code=1), out("k1", "k2", message=thp(A).replace("bytes=50000000", "bytes=48MB"))):
            with bad, self.assertRaises(g.Problem):
                g.journal(UNITS[0], "k1")

    def test_one_unit_lost_lines(self):
        w = World(A)
        w.pass_days(20)
        g.read_record(w.st, UNITS, lambda unit, cursor: ([], "c", unit == UNITS[0]))
        self.assertEqual(g.idle(w.st, A), 0)


class Journald:
    """Journal files as journald writes, archives and deletes them."""

    def __init__(self):
        self.seq, self.files, self.now, self.fail = 0, [], 1.8e9, False
        self.log("system", "init.service", "boot")

    def log(self, owner, unit, message="x"):
        self.seq += 1
        f = next((f for f in self.files if f["owner"] == owner and not f["archived"]), None)
        if f is None:
            f = {"id": f"f{self.seq}", "owner": owner, "archived": False, "rows": []}
            self.files.append(f)
        f["rows"].append((self.seq, unit, self.now, message))

    def rotate(self):
        for f in self.files:
            f["archived"] = True

    def vacuum(self, n):
        """Deletes n archived files, the lowest first number first."""
        old = sorted((f for f in self.files if f["archived"]), key=lambda f: f["rows"][0][0])[:n]
        self.files = [f for f in self.files if f not in old]

    def file(self, owner):
        return next(f for f in self.files if f["owner"] == owner)

    # what vault_gc.py asks
    def name(self, f):
        return f["owner"] + ("@x" if f["archived"] else "") + ".journal" + "~" * f.get("given_up", 0)

    def journal_files(self):
        """The header of a damaged file may still look sound."""
        return ({f["id"]: ("/j/" + self.name(f), f.get("seqnums", "S"), len(f["rows"]), f["rows"][0][0] if f["rows"] else 0)
                 for f in self.files if not f.get("given_up") and not f.get("unreadable")},
                ["/j/" + self.name(f) for f in self.files])

    def file_mark(self, path):
        for f in self.files:
            if path == "/j/" + self.name(f):
                return f["id"]
        raise FileNotFoundError(path)

    def opens(self, paths):
        """One file that is gone or damaged fails them all."""
        return set(paths) <= {"/j/" + self.name(f) for f in self.files if not f.get("damaged") and not f.get("unreadable")}

    def journalctl(self, paths, *args):
        if self.fail or not self.opens(paths):
            raise g.Problem("journalctl failed")
        rows = sorted(r for f in self.files if "/j/" + self.name(f) in paths for r in f["rows"])
        for a in args:
            k, _, v = a.partition("=")
            if k == "_SYSTEMD_UNIT":
                rows = [r for r in rows if r[1] == v]
            elif k == "--cursor":
                rows = [r for r in rows if r[0] >= int(v.split("i=")[1])]
            elif a == "--lines=1":
                rows = rows[-1:]
        for n, _, t, m in rows:
            yield {"__CURSOR": f"s=S;i={n}", "__REALTIME_TIMESTAMP": str(int(t * 1e6)), "MESSAGE": m}


class Quiet(unittest.TestCase):
    """A unit whose lines journald has all deleted, or that never had one."""
    UIDS = {UNITS[0]: 1227, UNITS[1]: 1232}
    PLAY = f"INFO dubd: played infohash={A} bytes=90000000"
    real_files = staticmethod(g.journal_files)

    def setUp(self):
        self.j = j = Journald()
        for name in ("journal_files", "journalctl", "opens", "file_mark"):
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
        own = ["system.journal 1", "user-1232.journal 2", "user-7@x.journal 5"]
        self.assertEqual(needed(1232, files), own)
        self.assertEqual(needed(None, files), sorted([*own, "user-1005.journal 3"]))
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
            for name in ("journal_files", "journalctl", "opens", "file_mark"):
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

        def call(method, path, ok):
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
