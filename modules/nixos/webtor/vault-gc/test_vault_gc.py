"""The rules of vault_gc.py without Webtor: a fake record and a fake API."""
import json
import os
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
            raise g.Problem("down")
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
        for bad in (out(), out("k1", code=1), out("k1", "k2", message=thp(A).replace("bytes=50000000", "bytes=48MB"))):
            with bad, self.assertRaises(g.Problem):
                g.journal(UNITS[0], "k1")

    def test_one_unit_lost_lines(self):
        w = World(A)
        w.pass_days(20)
        g.read_record(w.st, UNITS, lambda unit, cursor: ([], "c", unit == UNITS[0]))
        self.assertEqual(g.idle(w.st, A), 0)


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
