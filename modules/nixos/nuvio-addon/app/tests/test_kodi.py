"""The vault as Kodi folders (kodi.py): stable names, dates that move, nothing
dropped while Webtor or Cinemeta cannot say."""

import re
import time
import xml.etree.ElementTree as ET
from urllib.parse import unquote

from nuvio_addon import kodi

A, B, C = "ab" * 20, "cd" * 20, "ef" * 20
META = {
    "name": "Some Show", "description": "Plot & more", "poster": "https://img.example/p.jpg", "genres": ["Drama"], "released": "2014-03-09T00:00:00Z",
    "videos": [{"season": 1, "episode": n, "name": f"Name {n}", "overview": "o", "thumbnail": "https://img.example/e.jpg", "released": "2014-03-09T00:00:00Z"} for n in (1, 2)],
}  # fmt: skip


def f(h=A, idx=0, **kw):
    d = {"type": "movie", "id": "tt0000001", "name": "Some: Film?", "year": "2021", "poster": "https://img.example/p.jpg", "hash": h, "idx": idx,
         "file": "x.mkv", "size": 5 * 1024**3, "added": 1700000000, "label": "4K HDR", "url": "jwt"}  # fmt: skip
    return d | kw


def ep(n, h=B, **kw):
    return f(h, n, type="series", id="tt0000002", name="Some Show", year="2014-2015", season=1, episode=n, episode_to=n) | kw


def lib(tmp_path):
    return kodi.Library(str(tmp_path / "kodi.json"))


def feed(l, files, failed=(), now=1000.0, details=True):
    assert l.merge({"files": files, "failed": list(failed)}, lambda u: u, now) == 0
    for _, i in l.wanted(now):
        if details:
            l.put_details(i, META, now)
    l.build(now)


def names(page):
    """As Kodi reads a list: link and name have to agree."""
    out = []
    for href, name, _ in re.findall(r'<a href="([^"]*)"[^>]*>\s*(.*?)\s*</a>(.+?)(?=<a|</tr|$)', page, re.S):
        name = name.replace("&amp;", "&").replace("&#x27;", "'").replace("&quot;", '"')
        assert unquote(href) == name
        out.append(name)
    return out


def test_shape_and_nfo(tmp_path):
    l = lib(tmp_path)
    assert l.files is None
    feed(l, [f(), ep(1), ep(2, episode_to=3)])
    assert names(l.find([])) == ["movies/", "shows/"]
    assert names(l.find(["movies"])) == ["Some Film (2021) [2880154539-0].mkv", "Some Film (2021) [2880154539-0].nfo"]
    (show,) = names(l.find(["shows"]))
    assert show == "Some Show (2014) [tt0000002]/"
    eps = names(l.find(["shows", show[:-1]]))
    assert [x for x in eps if x.endswith(".mkv")] == ["S01E01 Some Show [3452816845-1].mkv", "S01E02E03 Some Show [3452816845-2].mkv"]
    film = ET.fromstring(l.find(["movies", "Some Film (2021) [2880154539-0].nfo"])["text"])
    assert film.findtext("title") == "Some: Film?" and film.findtext("thumb") and "4K HDR · 5.0 GB" in film.findtext("plot")
    e = ET.fromstring(l.find(["shows", show[:-1], "S01E01 Some Show [3452816845-1].nfo"])["text"])
    assert (e.findtext("title"), e.findtext("season"), e.findtext("episode"), e.findtext("aired")) == ("Name 1", "1", "1", "2014-03-09")
    assert l.find(["shows", show[:-1], "S01E02E03 Some Show [3452816845-2].nfo"])["text"].count("<episodedetails>") == 2
    for p in (["x"], ["movies", "x"], ["movies", "a", "b"], ["shows", "x"], ["shows", "x", "y"], ["shows", show[:-1], "x", "y"]):
        assert l.find(p) is None, p


def test_names_survive_a_failed_lookup_and_a_restart(tmp_path):
    l = lib(tmp_path)
    feed(l, [f(), ep(1)])
    v, tree = l.version(), l.tree
    l.save()
    l = lib(tmp_path)
    assert l.version() == v
    # not identified this time, renamed by Cinemeta, numbers only guessed
    feed(l, [f(id="wtv:" + A, name="some.film"), ep(1, name="Some Show!", guess=True, episode=7)], now=9000.0)
    assert l.version() == v and l.tree["movies"].keys() == tree["movies"].keys()
    # not read this time: still there; gone: gone
    feed(l, [f()], failed=[B])
    assert l.version() == v
    feed(l, [f()])
    assert l.version() != v and l.tree["shows"] == {}
    # no answer at all changes nothing
    v = l.version()
    for bad in (None, [], {}, {"files": None}, {"files": []}):
        assert l.merge(bad, lambda u: u, 1.0) is None
    assert l.version() == v
    feed(l, [])
    assert names(l.find(["movies"])) == []


def test_a_folders_date_moves_with_its_content(tmp_path):
    l = lib(tmp_path)
    seen = []
    for files in ([ep(1)], [ep(1), ep(2)], [ep(1)]):
        feed(l, files, now=1000.0)
        seen.append(l.find(["shows"]))
        feed(l, files, now=5000.0)
        assert l.find(["shows"]) == seen[-1]
    assert len(set(seen)) == 3


def test_waits_for_details_but_not_for_ever(tmp_path):
    l = lib(tmp_path)
    feed(l, [])
    feed(l, [f(), f(C, id="wtv:" + C, name="Home Video")], details=False)
    assert [x for x in names(l.find(["movies"])) if x.endswith(".mkv")] == ["Home Video (2021) [4025479151-0].mkv"]
    l.save()
    l = lib(tmp_path)
    feed(l, [f(), f(C, id="wtv:" + C, name="Home Video")], now=1000.0 + kodi.DETAILS_WAIT + 1, details=False)
    assert len(names(l.find(["movies"]))) == 4


def test_two_releases_of_one_film_are_told_apart(tmp_path):
    l = lib(tmp_path)
    feed(l, [f(), f(B, size=10 * 1024**3, label="1080p")])
    titles = sorted(ET.fromstring(x["text"]).findtext("title") for x in l.tree["movies"].values() if "text" in x)
    assert titles == ["Some: Film? (1080p · 10.0 GB)", "Some: Film? (4K HDR · 5.0 GB)"]


def test_hostile_names_and_entries(tmp_path):
    l = lib(tmp_path)
    feed(l, [f(name='../..\\a<b>"&%2e\x01\ud800')])
    page = l.find(["movies"])
    assert all("/" not in n and "%" not in n and not n.startswith(".") for n in names(page))
    for x in l.tree["movies"].values():
        if "text" in x:
            ET.fromstring(x["text"].encode())
    for bad in (f(hash="x"), f(id="../x"), f(type="other"), f(size="x"), f(file="noext"), f(url=""), {}, None):
        assert kodi.Library.entry(bad, lambda u: u) is None, bad


def test_a_lost_state_lists_everything_at_once(tmp_path):
    # Kodi has it all already and would delete what is missing
    (tmp_path / "kodi.json").write_text('{"files": {}, "names": {}, "details": {}, "waiting": {}, "dates": {"x": [1]}}')
    lib(tmp_path)
    (tmp_path / "kodi.json").write_text("{")
    l = lib(tmp_path)
    assert l.tree is None
    l.merge({"files": [f()], "failed": []}, lambda u: u, 1e6)
    assert l.tree is None
    l.build(1e6)
    assert len(l.tree["movies"]) == 2


def test_a_guess_neither_replaces_nor_removes(tmp_path):
    l = lib(tmp_path)
    feed(l, [ep(1), ep(2)])
    v = l.version()
    # one of its sources silent: taken for a film, the other file left out
    guess = [f(B, 1, id="wtv:" + B, name="some show"), f(C, id="wtv:" + C, name="new")]
    feed(l, guess, failed=[B, C], now=5000.0)
    assert l.version() == v
    feed(l, guess, failed=[B, C], now=5000.0 + kodi.DETAILS_WAIT + 1)
    assert len(l.tree["movies"]) == 2 and len(l.tree["shows"]["Some Show (2014) [tt0000002]"]) == 5


def test_a_known_series_keeps_its_files_and_gets_new_ones(tmp_path):
    l = lib(tmp_path)
    feed(l, [ep(1), ep(2)])
    # no source failed, still it is not known any more, and one file short
    feed(l, [ep(1, id="wtv:" + B, name="x"), ep(3, id="wtv:" + B, name="x")], now=2000.0)
    (files,) = l.tree["shows"].values()
    assert len(files) == 7
    # uncertain for long: a new episode is listed all the same
    for now in (3000.0, 3001.0 + kodi.DETAILS_WAIT):
        feed(l, [ep(4, id="tt0000009", name="y")], failed=[B], now=now)
    (files,) = l.tree["shows"].values()
    assert len(files) == 9


def test_a_second_film_of_a_pack_keeps_its_own_name(tmp_path):
    l = lib(tmp_path)
    feed(l, [f()])
    feed(l, [f(id="wtv:" + A, name="First"), f(A, 1, id="wtv:" + A, name="Second")], now=2000.0)
    assert sorted(n for n in l.tree["movies"] if n.endswith(".mkv")) == ["Second (2021) [2880154539-1].mkv", "Some Film (2021) [2880154539-0].mkv"]


def test_a_lost_state_waits_for_every_torrent_a_little(tmp_path):
    l = lib(tmp_path)
    answer = {"files": [f()], "failed": [B]}
    assert l.merge(answer, lambda u: u, 1000.0) is None and l.files is None
    assert l.merge(answer, lambda u: u, 1000.0 + kodi.FIRST_WAIT) == 0


def test_entries_that_cannot_be_read_remove_nothing(tmp_path):
    l = lib(tmp_path)
    feed(l, [f(), ep(1)])
    v = l.version()
    assert l.merge({"files": [f(url=""), {}], "failed": []}, lambda u: u, 2000.0) == 2
    l.build(2000.0)
    assert l.version() == v


def test_identified_later_moves_when_details_are_there(tmp_path):
    l = lib(tmp_path)
    feed(l, [f(id="wtv:" + A, name="some.film")])
    old = set(l.tree["movies"])
    feed(l, [f()], now=90000.0, details=False)
    assert set(l.tree["movies"]) == old and l.wanted(90000.0) == [("movie", "tt0000001")]
    feed(l, [f()], now=90001.0)
    feed(l, [f()], now=90002.0)
    assert set(l.tree["movies"]) == {"Some Film (2021) [2880154539-0].mkv", "Some Film (2021) [2880154539-0].nfo"}


def test_no_play_token_on_disk(tmp_path):
    l = lib(tmp_path)
    feed(l, [f(url="secret-jwt")])
    l.save()
    assert "secret-jwt" not in (tmp_path / "kodi.json").read_text()


def test_date_format_is_nginx(tmp_path):
    assert " 14-Nov-2023 22:13 5\n" in kodi.listing([("a.mkv", 5, 1700000000)])
    assert time.gmtime(1700000000).tm_mon == 11
