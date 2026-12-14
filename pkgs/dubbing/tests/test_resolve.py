"""Unit tests: linking a dub to its Stremio video id (dubbing/resolve.py)
with stubbed bitmagnet and Cinemeta lookups, and dubd's job creation and
start-up backfill using it (no network)."""
import json
import os
import tempfile
import threading
import unittest

from dubbing import dubd, resolve, store

NATHAN_FILE = "Nathan.For.You.S01E01.720p.HDTV.x264-LMAO.mkv"
MEMENTO_YIFY = "Memento.2000.1080p.BrRip.x264.YIFY.mp4"
MEMENTO_IH = "ea69e4ca8642766ba3bfa2b0267e2cc53777afb2"

CINEMETA = {
    ("series", "nathan for you"): [
        {"id": "tt2297757", "imdb_id": "tt2297757", "type": "series", "name": "Nathan for You", "releaseInfo": "2013-2017"},
        {"id": "tt36979936", "imdb_id": "tt36979936", "type": "series", "name": "Love for You", "releaseInfo": "2026"},
    ],
    ("movie", "memento"): [
        {"id": "tt0209144", "imdb_id": "tt0209144", "type": "movie", "name": "Memento", "releaseInfo": "2000"},
        {"id": "tt2380307", "imdb_id": "tt2380307", "type": "movie", "name": "Coco", "releaseInfo": "2017"},
    ],
    ("movie", "dune"): [
        {"id": "tt1160419", "imdb_id": "tt1160419", "type": "movie", "name": "Dune", "releaseInfo": "2021"},
        {"id": "tt0087182", "imdb_id": "tt0087182", "type": "movie", "name": "Dune", "releaseInfo": "1984"},
    ],
}


def cinemeta(kind, query):
    return CINEMETA.get((kind, query.lower()), [])


def no_bitmagnet(ih):
    return None


def offline(*a):
    raise OSError("network is unreachable")


class Parse(unittest.TestCase):
    def test_episode_name(self):
        p = resolve.parse_name(NATHAN_FILE)
        self.assertEqual((p["title"], p["season"], p["episode"]), ("Nathan For You", 1, 1))

    def test_yify_name(self):
        p = resolve.parse_name(MEMENTO_YIFY)
        self.assertEqual((p["title"], p["year"], p["season"]), ("Memento", 2000, None))

    def test_garbage(self):
        self.assertIsNone(resolve.parse_name("")["title"])
        resolve.parse_name("\x00../..")   # no exception


class Resolve(unittest.TestCase):
    def test_nathan_by_name_and_cinemeta(self):
        r = resolve.resolve(file_name=NATHAN_FILE, bitmagnet=no_bitmagnet, cinemeta=cinemeta)
        self.assertEqual(r["video_id"], "tt2297757:1:1")
        self.assertEqual(r["display_title"], "Nathan for You S1E1")
        self.assertEqual(r["source"], "cinemeta")

    def test_memento_yify_by_name(self):
        r = resolve.resolve(file_name=MEMENTO_YIFY, cinemeta=cinemeta)
        self.assertEqual((r["video_id"], r["display_title"]), ("tt0209144", "Memento (2000)"))

    def test_webtor_hint_first(self):
        r = resolve.resolve(file_name=MEMENTO_YIFY, hint_video="tt0209144", bitmagnet=offline, cinemeta=offline)
        self.assertEqual((r["video_id"], r["source"]), ("tt0209144", "webtor"))

    def test_webtor_series_hint_gets_the_episode_from_the_name(self):
        r = resolve.resolve(file_name=NATHAN_FILE, hint_series="tt2297757", cinemeta=offline)
        self.assertEqual((r["video_id"], r["source"]), ("tt2297757:1:1", "webtor"))

    def test_bitmagnet_movie(self):
        bm = lambda ih: {"kind": "movie", "imdb": "tt0209144", "title": "Memento", "year": 2000,
                         "episodes": [], "torrent_name": "Memento (2000) [1080p]"} if ih == MEMENTO_IH else None
        r = resolve.resolve(file_name="Memento.2000.1080p.BluRay.x264.YIFY.mp4", infohash=MEMENTO_IH,
                            bitmagnet=bm, cinemeta=offline)
        self.assertEqual((r["video_id"], r["source"], r["display_title"]), ("tt0209144", "bitmagnet", "Memento (2000)"))

    def test_bitmagnet_series_pack_episode_from_file(self):
        bm = lambda ih: {"kind": "series", "imdb": "tt2297757", "title": "Nathan for You", "year": 2013,
                         "episodes": [], "torrent_name": "Nathan.for.You.S01.1080p.AMZN.WEBRip"}
        r = resolve.resolve(file_name="Nathan.for.You.S01E03.Gas.Station.1080p.mkv", infohash="a" * 40,
                            bitmagnet=bm, cinemeta=offline)
        self.assertEqual((r["video_id"], r["display_title"]), ("tt2297757:1:3", "Nathan for You S1E3"))

    def test_bitmagnet_single_episode_torrent(self):
        bm = lambda ih: {"kind": "series", "imdb": "tt2297757", "title": "Nathan for You",
                         "episodes": [(4, 7)], "torrent_name": "x"}
        r = resolve.resolve(file_name="episode.mkv", infohash="a" * 40, bitmagnet=bm, cinemeta=offline)
        self.assertEqual(r["video_id"], "tt2297757:4:7")

    def test_bitmagnet_down_falls_back_to_the_name(self):
        logs = []
        r = resolve.resolve(file_name=NATHAN_FILE, infohash="a" * 40, bitmagnet=offline, cinemeta=cinemeta, log=logs.append)
        self.assertEqual(r["video_id"], "tt2297757:1:1")
        self.assertTrue(any("bitmagnet" in m for m in logs), logs)

    def test_year_picks_among_same_names(self):
        self.assertEqual(resolve.resolve(file_name="Dune.1984.720p.mkv", cinemeta=cinemeta)["video_id"], "tt0087182")
        self.assertEqual(resolve.resolve(file_name="Dune.2021.2160p.mkv", cinemeta=cinemeta)["video_id"], "tt1160419")
        # no year, two films of that name: not guessed
        self.assertIsNone(resolve.resolve(file_name="Dune.mkv", cinemeta=cinemeta)["video_id"])

    def test_no_loose_match(self):
        # a search hit with another name is never taken
        r = resolve.resolve(file_name="Love.For.Me.S01E01.mkv", cinemeta=lambda k, q: CINEMETA[("series", "nathan for you")])
        self.assertIsNone(r["video_id"])
        self.assertTrue(r["note"])

    def test_nothing_resolves(self):
        r = resolve.resolve(file_name="VID_0001.mkv", bitmagnet=no_bitmagnet, cinemeta=offline)
        self.assertIsNone(r["video_id"])
        self.assertTrue(r["note"])

    def test_pack_file_named_by_episode_title(self):
        # guessit takes "Homecoming" as the title; a series of that name must not win
        cm = dict(CINEMETA)
        cm[("series", "homecoming")] = [{"id": "tt7008682", "imdb_id": "tt7008682", "type": "series", "name": "Homecoming", "releaseInfo": "2018"}]
        r = resolve.resolve(file_name="S01E03 - Homecoming.mkv", torrent_name="Nathan.for.You.S01.1080p.AMZN.WEBRip",
                            cinemeta=lambda k, q: cm.get((k, q.lower()), []))
        self.assertEqual(r["video_id"], "tt2297757:1:3")

    def test_non_latin_titles_never_match_each_other(self):
        metas = [{"id": "tt0000009", "imdb_id": "tt0000009", "type": "movie", "name": "デューン", "releaseInfo": "2021"}]
        self.assertIsNone(resolve.pick_cinemeta(metas, "Дюна", 2021))
        self.assertIsNone(resolve.pick_cinemeta(metas, "!!!", None))
        metas.append({"id": "tt0000010", "imdb_id": "tt0000010", "type": "movie", "name": "Дюна", "releaseInfo": "2021"})
        self.assertEqual(resolve.pick_cinemeta(metas, "Дюна", 2021)["id"], "tt0000010")

    def test_extras_are_not_the_film(self):
        bm = lambda ih: {"kind": "movie", "imdb": "tt0209144", "title": "Memento", "year": 2000, "episodes": [],
                         "torrent_name": "Memento (2000) [1080p]"}
        for name in ["Sample.mkv", "memento-sample.mkv", "Memento.2000.Trailer.mkv", "Behind the Scenes.mkv",
                     "Memento.2000.Featurette.mkv"]:
            r = resolve.resolve(file_name=name, infohash=MEMENTO_IH, hint_video="tt0209144", bitmagnet=bm, cinemeta=cinemeta)
            self.assertIsNone(r["video_id"], name)

    def test_other_film_in_a_collection(self):
        # the torrent's film id is not this file's; no year -> no guess
        bm = lambda ih: {"kind": "movie", "imdb": "tt0209144", "title": "Memento", "year": 2000, "episodes": [],
                         "torrent_name": "Nolan.Collection.1080p"}
        r = resolve.resolve(file_name="Insomnia.mkv", torrent_name="Nolan Collection", infohash=MEMENTO_IH,
                            hint_video="tt0209144", bitmagnet=bm, cinemeta=cinemeta)
        self.assertIsNone(r["video_id"])

    def test_bad_hints_ignored(self):
        r = resolve.resolve(file_name=MEMENTO_YIFY, hint_video="javascript:x", hint_series="tt1;x", cinemeta=cinemeta)
        self.assertEqual((r["video_id"], r["source"]), ("tt0209144", "cinemeta"))


class DubdLink(unittest.TestCase):
    """dubd.link() on a real job store, lookups stubbed."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.app = dubd.Dubd.__new__(dubd.Dubd)
        self.app.db = store.DB(os.path.join(self.tmp, "db.sqlite"))
        self.app.logs = {}
        self.app.bitmagnet_url = "stub"
        self.app.cinemeta_url = "stub"
        self.app.bitmagnet = lambda ih: {"kind": "movie", "imdb": "tt0209144", "title": "Memento", "year": 2000,
                                         "episodes": [], "torrent_name": "Memento (2000) [1080p]"} if ih == MEMENTO_IH else None
        self.app.cinemeta = cinemeta

    def tearDown(self):
        import shutil
        self.app.db.c.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_links_and_keeps(self):
        jid, _ = self.app.db.create_job("b" * 40, "1", "th", NATHAN_FILE)
        self.app.link(jid)
        m = self.app.db.meta(jid)
        self.assertEqual(m["video_id"], "tt2297757:1:1")
        self.assertEqual(m["display_title"], "Nathan for You S1E1")
        self.assertEqual(m["link"], {"state": "linked", "source": "cinemeta"})
        # a linked job is never re-resolved (a manual id stays)
        self.app.db.set_meta(jid, video_id="tt0000001")
        self.app.link(jid)
        self.assertEqual(self.app.db.meta(jid)["video_id"], "tt0000001")

    def test_backfill_shape_memento(self):
        jid, _ = self.app.db.create_job(MEMENTO_IH, "0", "th", "Memento (stub test)")
        self.app.link(jid)
        self.assertEqual(self.app.db.meta(jid)["video_id"], "tt0209144")

    def test_manual_id_set_during_lookup_wins(self):
        jid, _ = self.app.db.create_job("d" * 40, "1", "th", NATHAN_FILE)

        def slow(kind, q):
            self.app.db.set_meta(jid, video_id="tt0000001")   # POST .../video-id meanwhile
            return cinemeta(kind, q)
        self.app.cinemeta = slow
        self.app.link(jid)
        self.assertEqual(self.app.db.meta(jid)["video_id"], "tt0000001")

    def test_resolver_error_is_shown(self):
        import time
        jid, _ = self.app.db.create_job("e" * 40, "1", "th", NATHAN_FILE)
        self.app.link = lambda j: (_ for _ in ()).throw(RuntimeError("boom"))
        self.app.link_queue, self.app.link_queue_lock = set(), threading.Lock()
        self.app.link_slots = threading.Semaphore(2)
        dubd.Dubd.link_later(self.app, jid)
        for _ in range(100):
            if self.app.db.meta(jid).get("link"):
                break
            time.sleep(0.02)
        self.assertEqual(self.app.db.meta(jid)["link"]["state"], "unlinked")

    def test_unlinked_is_recorded(self):
        self.app.cinemeta = offline
        jid, _ = self.app.db.create_job("c" * 40, "0", "th", "VID_0001.mkv")
        self.app.link(jid)
        m = self.app.db.meta(jid)
        self.assertNotIn("video_id", m)
        self.assertEqual(m["link"]["state"], "unlinked")
        self.assertTrue(any("not linked to Nuvio" in l for l in self.app.logs[jid]))


class FilmFile(unittest.TestCase):
    def test_webtor_film_id_only_for_its_file(self):
        self.assertTrue(dubd.film_file_matches("", "x.mkv"))
        self.assertTrue(dubd.film_file_matches("Memento (2000)/Memento.2000.mkv", "Memento.2000.mkv"))
        self.assertFalse(dubd.film_file_matches("Memento (2000)/Memento.2000.mkv", "CD2.mkv"))


class BitmagnetParse(unittest.TestCase):
    """dubd.bitmagnet() turns bitmagnet's GraphQL answer into resolve's shape."""

    def test_series(self):
        import io
        import urllib.request
        answer = {"data": {"torrentContent": {"search": {"items": [{
            "contentType": "tv_show", "episodes": {"seasons": [{"season": 4, "episodes": [7]}]},
            "content": {"title": "Nathan for You", "releaseYear": 2013,
                        "attributes": [{"source": "tvdb", "key": "id", "value": "267002"},
                                       {"source": "imdb", "key": "id", "value": "tt2297757"}]},
            "torrent": {"name": "Nathan.For.You.S04E07.720p.WEB.x264-TBS[eztv].mkv"}}]}}}}
        app = dubd.Dubd.__new__(dubd.Dubd)
        app.bitmagnet_url = "http://127.0.0.1:1/graphql"
        seen = {}

        class R(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def fake(req, timeout=None):
            seen["body"] = json.loads(req.data)
            return R(json.dumps(answer).encode())
        orig = urllib.request.urlopen
        urllib.request.urlopen = fake
        try:
            b = app.bitmagnet("32422c4e996d71096aef3d558ba1242052fc402a")
        finally:
            urllib.request.urlopen = orig
        self.assertEqual(seen["body"]["variables"]["h"], ["32422c4e996d71096aef3d558ba1242052fc402a"])
        self.assertEqual(b["kind"], "series")
        self.assertEqual(b["imdb"], "tt2297757")
        self.assertEqual(b["episodes"], [(4, 7)])


if __name__ == "__main__":
    unittest.main()
