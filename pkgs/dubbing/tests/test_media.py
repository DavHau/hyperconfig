"""Unit tests: chunk planning, HLS append and playlist rendering, the
ffmpeg argument hygiene for untrusted file names. Run by the package's
checkPhase (needs ffmpeg on PATH for the encode test)."""
import os
import shutil
import subprocess
import tempfile
import unittest

from dubbing import dubd, media, store


def lines(dur, every=5.5, length=4.0):
    out, s = [], 0.5
    while s + length < dur:
        out.append({"start": s, "end": s + length})
        s += every
    return out


class Chunks(unittest.TestCase):
    def test_covers_film_front_to_back(self):
        dur = 2 * 3600 + 13.7
        b = media.plan_chunks(dur, lines(dur))
        self.assertEqual(b[0][0], 0.0)
        self.assertAlmostEqual(b[-1][1], dur, places=2)
        for (s1, e1), (s2, _) in zip(b, b[1:]):
            self.assertEqual(e1, s2)
        self.assertLessEqual(b[0][1], 120, "first chunk short, so the first dub is early")
        for s, e in b[1:-1]:
            self.assertGreaterEqual(e - s, 120 - 1e-6)
            self.assertLessEqual(e - s, 360 + 1e-6)

    def test_cuts_in_pauses(self):
        dur = 1800
        segs = lines(dur)
        for s, e in media.plan_chunks(dur, segs)[:-1]:
            for seg in segs:
                self.assertFalse(seg["start"] < e < seg["end"], f"cut {e} inside a line {seg}")

    def test_no_pause_hard_cut(self):
        b = media.plan_chunks(1000, [{"start": 0, "end": 1000}])
        self.assertGreater(len(b), 2)
        self.assertAlmostEqual(b[-1][1], 1000)

    def test_short_film_one_chunk(self):
        self.assertEqual(media.plan_chunks(70, lines(70)), [(0.0, 70.0)])
        self.assertEqual(media.plan_chunks(0, []), [])

    def test_segments_in(self):
        segs = [{"start": 1, "end": 2}, {"start": 5, "end": 9}, {"start": 10, "end": 11}]
        self.assertEqual(len(media.segments_in(segs, 0, 10)), 2)


class Playlists(unittest.TestCase):
    ENTRIES = [(6.0, "c0000-000.m4s", "c0000-init.mp4"), (6.0, "c0000-001.m4s", "c0000-init.mp4"),
               (4.0, "c0001-000.m4s", "c0001-init.mp4")]

    def test_event_without_endlist_until_done(self):
        p = media.render_media_playlist(self.ENTRIES, "/x/dub", complete=False)
        self.assertIn("#EXT-X-PLAYLIST-TYPE:EVENT", p)
        self.assertNotIn("#EXT-X-ENDLIST", p)
        self.assertEqual(p.count("#EXT-X-MAP"), 2)
        self.assertTrue(media.render_media_playlist(self.ENTRIES, "/x", complete=True).endswith("#EXT-X-ENDLIST\n"))

    def test_until_truncates_video(self):
        p = media.render_media_playlist(self.ENTRIES, "/v", complete=False, until=7)
        self.assertIn("c0000-001.m4s", p)
        self.assertNotIn("c0001-000.m4s", p)

    def test_parse_refuses_odd_uris(self):
        for bad in ["../x.m4s", "/etc/passwd", "http://a/b", "a b.m4s"]:
            with self.assertRaises(ValueError):
                media.parse_media_playlist(f"#EXTM3U\n#EXTINF:6,\n{bad}\n")

    def test_master(self):
        m = media.render_master([("Thai (AI dub)", "th", "d.m3u8", True), ("Original", "en", "o.m3u8", False)], "v.m3u8", 5e6, "avc1.640028")
        self.assertIn('TYPE=AUDIO,GROUP-ID="aud",NAME="Thai (AI dub)",LANGUAGE="th",DEFAULT=YES', m)
        self.assertIn('CODECS="avc1.640028,mp4a.40.2",AUDIO="aud"', m)

    def test_codec_string(self):
        self.assertEqual(media.codec_string({"codec_name": "h264", "profile": "High", "level": 40}), "avc1.640028")
        self.assertIsNone(media.codec_string({"codec_name": "hevc"}))


class Untrusted(unittest.TestCase):
    def test_input_args(self):
        for name in ["-i", "-f lavfi", "concat:/etc/passwd", "http://x/y", "a;rm -rf ~", "$(id)"]:
            a = media.untrusted_input(name)
            self.assertEqual(a[-2], "-i")
            self.assertTrue(a[-1].startswith("file:/"), a)
            self.assertIn("file", a[a.index("-protocol_whitelist") + 1])
            self.assertNotIn("hls", a[a.index("-format_whitelist") + 1].split(","))
            self.assertNotIn("concat", a[a.index("-format_whitelist") + 1].split(","))

    def test_run_never_a_shell(self):
        with self.assertRaises(AssertionError):
            media.run("echo hi")


@unittest.skipUnless(shutil.which(media.FFMPEG), "no ffmpeg")
class Encode(unittest.TestCase):
    BOUNDS = [(0.0, 13.0), (13.0, 20.5), (20.5, 33.25), (33.25, 41.0)]

    def sine(self, d, idx, dur):
        wav = os.path.join(d, f"{idx}.wav")
        subprocess.run([media.FFMPEG, "-loglevel", "error", "-y", "-f", "lavfi", "-i", f"sine=f={300 + 50 * idx}:d={dur}",
                        "-ar", "48000", "-ac", "2", wav], check=True)
        return wav

    def assert_film_timeline(self, d, entries, chunk_of):
        """One init; tfdt rises and equals the playlist's running time at
        every segment (within an AAC frame), chunk boundaries included."""
        self.assertEqual({mp for _, _, mp in entries}, {media.DUB_INIT})
        with open(os.path.join(d, media.DUB_INIT), "rb") as f:
            init = f.read()
        self.assertNotIn(b"elst", init)
        scale = media.mp4_timescale(init)
        t, last = 0.0, -1
        for (dur, uri, _), c in zip(entries, chunk_of):
            with open(os.path.join(d, uri), "rb") as f:
                (tf,) = media.fragment_times(f.read())
            self.assertGreater(tf, last, uri)
            self.assertAlmostEqual(tf / scale, t, delta=1024 / 48000 + 1e-3, msg=uri)
            last, t = tf, t + dur
        s = 0.0
        for i, (st, en) in enumerate(self.BOUNDS):
            s += sum(x[0] for x, c in zip(entries, chunk_of) if c == i)
            self.assertAlmostEqual(s, en, delta=1e-3, msg=f"chunk {i} ends at the film time")
        # the playlist renders with exactly one EXT-X-MAP and plays from the init
        pl = media.render_media_playlist(entries, "/x", True)
        self.assertEqual(pl.count("#EXT-X-MAP"), 1)

    def test_chunks_on_film_timeline(self):
        d = tempfile.mkdtemp()
        try:
            entries, chunk_of = [], []
            for idx, (s, e) in enumerate(self.BOUNDS):
                got = media.encode_chunk_audio(self.sine(d, idx, e - s), d, idx, s, e - s)
                entries += got
                chunk_of += [idx] * len(got)
            self.assert_film_timeline(d, entries, chunk_of)
            # ffmpeg's own files are gone; only the shared init and the fragments stay
            left = sorted(n for n in os.listdir(d) if not n.endswith(".wav"))
            self.assertEqual(left, sorted([media.DUB_INIT] + [u for _, u, _ in entries]))
            # a demuxer reading init + fragments of chunk 2 sees film time
            cat = os.path.join(d, "cat.mp4")
            with open(cat, "wb") as out:
                for n in [media.DUB_INIT] + [u for (_, u, _), c in zip(entries, chunk_of) if c == 2]:
                    with open(os.path.join(d, n), "rb") as f:
                        out.write(f.read())
            out = subprocess.run([media.FFPROBE, "-v", "error", "-show_entries", "packet=pts_time", "-of", "csv=p=0", cat],
                                 capture_output=True, text=True, check=True).stdout.split()
            self.assertAlmostEqual(float(out[0]), 20.5, delta=0.03)
        finally:
            shutil.rmtree(d)

    def test_migrate_old_layout(self):
        """Jobs mixed before the fix (tfdt from 0 per chunk, offset in a
        per-chunk init's edit list) are moved onto the film's timeline in
        place, idempotently."""
        d = tempfile.mkdtemp()
        try:
            app = dubd.Dubd.__new__(dubd.Dubd)
            app.state, app.logs = d, {}
            app.db = store.DB(os.path.join(d, "s.sqlite"))
            jid, _ = app.db.create_job("e" * 40, "0", "th", "E")
            app.db.set_chunks(jid, self.BOUNDS)
            hd = app.jdir(jid, "hls", "dub")
            os.makedirs(hd)
            for idx, (s, e) in enumerate(self.BOUNDS):
                name = f"c{idx:04d}"
                # the old encoder, argument for argument
                media.run([media.FFMPEG, "-nostdin", "-loglevel", "error", "-y", "-i", self.sine(d, idx, e - s),
                           "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-ar", "48000"]
                          + (["-output_ts_offset", f"{s:.3f}"] if s > 0 else [])
                          + media.hls_args(os.path.join(hd, name + "-"), name + "-init.mp4", os.path.join(hd, name + ".m3u8")))
                with open(os.path.join(hd, name + ".m3u8")) as f:
                    old = media.parse_media_playlist(f.read())
                with open(os.path.join(hd, old[0][1]), "rb") as f:
                    self.assertEqual(media.fragment_times(f.read()), [0], "the bug: every chunk from 0")
                app.db.append_segments(jid, idx, old, e)
            self.assertEqual(app.migrate_dub_timeline(jid), len(self.BOUNDS))
            entries = app.db.segments(jid)
            chunk_of = [r["chunk"] for r in app.db.q("SELECT chunk FROM segments WHERE job=? ORDER BY seq", jid)]
            self.assert_film_timeline(hd, entries, chunk_of)
            self.assertFalse([n for n in os.listdir(hd) if n.startswith("c")])
            self.assertEqual(app.migrate_dub_timeline(jid), 0, "idempotent")
            self.assertEqual(app.db.segments(jid), entries)
        finally:
            shutil.rmtree(d)

    def test_shift_and_strip_are_size_stable(self):
        d = tempfile.mkdtemp()
        try:
            media.encode_chunk_audio(self.sine(d, 0, 7.0), d, 0, 0.0)
            with open(os.path.join(d, "f0000-001.m4s"), "rb") as f:
                frag = f.read()
            moved = media.shift_fragment(frag, 48000 * 3600 * 5)
            self.assertEqual(len(moved), len(frag))
            self.assertEqual(media.fragment_times(moved)[0] - media.fragment_times(frag)[0], 48000 * 3600 * 5)
            with self.assertRaises(ValueError):
                media.shift_fragment(frag, -10 ** 9)
            with self.assertRaises(ValueError):
                media.shift_fragment(b"\x00\x00\x00\x08moof", 1)
        finally:
            shutil.rmtree(d)


class Store(unittest.TestCase):
    def test_lease_order_and_expiry(self):
        d = tempfile.mkdtemp()
        try:
            db = store.DB(os.path.join(d, "s.sqlite"))
            a, _ = db.create_job("a" * 40, "0", "th", "A")
            b, _ = db.create_job("b" * 40, "0", "th", "B")
            self.assertEqual(db.create_job("a" * 40, "0", "th", "A"), (a, False))
            db.add_task(a, "voice", 1)
            db.add_task(a, "voice", 0)
            db.add_task(b, "separate")
            db.set(b, priority=5)
            self.assertEqual(db.lease(["voice", "separate"], 60)["job"], b)
            t = db.lease(["voice"], -1)   # already expired
            self.assertEqual(t["chunk"], 0)
            self.assertEqual(db.lease(["voice"], 60)["chunk"], 0, "expired lease is handed out again")
            db.set(a, state="paused")
            self.assertIsNone(db.lease(["voice"], 60))
        finally:
            shutil.rmtree(d)


class Validation(unittest.TestCase):
    def test_script(self):
        dubd.validate_script({"segments": [{"start": 1, "end": 2, "text": "a"}]})
        for bad in [{"segments": [{"start": 2, "end": 1}]}, {"segments": [{"start": "x", "end": 1}]}, {"x": 1}, [],
                    {"segments": [{"start": True, "end": 1}]}, {"segments": [{"start": 0, "end": 1, "text": "a" * 20000}]},
                    {"segments": [{"start": float("nan"), "end": 1}]}]:
            with self.assertRaises(ValueError, msg=bad):
                dubd.validate_script(bad)

    def test_worker_audio(self):
        a = media.worker_audio("-x.flac")
        self.assertEqual(a[a.index("-format_whitelist") + 1], "flac,wav")
        self.assertTrue(a[-1].startswith("file:/"))

    def test_parse_size(self):
        self.assertEqual(dubd.parse_size("20G"), 20 << 30)
        self.assertEqual(dubd.parse_size("0"), 0)


class LeaseExpiry(unittest.TestCase):
    def test_expiring_task_fails_eventually(self):
        d = tempfile.mkdtemp()
        try:
            db = store.DB(os.path.join(d, "s.sqlite"))
            j, _ = db.create_job("c" * 40, "0", "th", "C")
            db.add_task(j, "separate")
            for _ in range(store.MAX_ATTEMPTS + 2):
                self.assertIsNotNone(db.lease(["separate"], -1))
            db.expire_leases()
            self.assertEqual(db.task_of(j, "separate")["state"], "failed")
            # ids are never reused (cached HLS URLs)
            db.q("DELETE FROM jobs WHERE id=?", j)
            j2, _ = db.create_job("d" * 40, "0", "th", "D")
            self.assertGreater(j2, j)
        finally:
            shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main()
