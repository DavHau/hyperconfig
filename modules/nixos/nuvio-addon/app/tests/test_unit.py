"""Unit tests (pytest; the package build's checkPhase): codes, sealed file
links, URL rewriting (no shared token survives), merging and ordering,
the state file (reset, revoke, restore, 0600), the page."""

import json
import os
import stat
import tempfile
import time

from nuvio_addon import core, page
from nuvio_addon.state import State

WT = "11111111-2222-4333-8444-555555555555"
SUBS = "ab" * 24
DUB = "99999999-8888-4777-8666-555555555555"
KEY = b"k" * 32
BASE = "https://tv.example/abcdefghjkmn"
JWT = "eyJhbGciOiJIUzI1NiJ9.eyJoYXNoIjoiYWJjIn0.c2lnbmF0dXJl"


def rw():
    return core.Rewriter(BASE, WT, SUBS, DUB)


# --- codes


def test_code_shape_and_alphabet():
    c = core.make_code(KEY, "philon", "n1")
    assert len(c) == 12 and core.CODE_RE.fullmatch(c)
    assert not set(c) & set("ilo01")


def test_codes_differ_by_account_nonce_and_key():
    a = core.make_code(KEY, "philon", "n1")
    assert a != core.make_code(KEY, "dave", "n1")
    assert a != core.make_code(KEY, "philon", "n2")
    assert a != core.make_code(b"x" * 32, "philon", "n1")
    assert a == core.make_code(KEY, "philon", "n1")


def test_entropy_is_enough():
    import math

    assert core.CODE_LEN * math.log2(len(core.ALPHABET)) > 59


# --- sealed links


def test_seal_roundtrip_and_tamper():
    b = core.seal(KEY, "philon", "n1", "/torrent-http-proxy/h/x.mkv", "api-key=a&token=t", 60)
    d = core.unseal(KEY, b)
    assert d["a"] == "philon" and d["n"] == "n1" and d["d"].endswith("x.mkv") and d["q"].startswith("api-key")
    assert "torrent-http-proxy" not in b and "api-key" not in b
    flipped = b[:-2] + ("A" if b[-2] != "A" else "B") + b[-1]
    assert core.unseal(KEY, flipped) is None
    assert core.unseal(b"z" * 32, b) is None


def test_seal_expires():
    b = core.seal(KEY, "a", "n", "/torrent-http-proxy/h/x", "", 10, now=1000)
    assert core.unseal(KEY, b, now=1005)
    assert core.unseal(KEY, b, now=1011) is None


def test_split_file_link():
    host = "webtor.example"
    assert core.split_file_link(f"https://{host}/torrent-http-proxy/abc/dir%20x/f.mkv?api-key=k&token=t", host) == (
        "/torrent-http-proxy/abc/dir%20x",
        "f.mkv",
        "api-key=k&token=t",
    )
    assert core.split_file_link("/torrent-http-proxy/abc/f.mkv", host) == ("/torrent-http-proxy/abc", "f.mkv", "")
    assert core.split_file_link("https://evil.example/torrent-http-proxy/a/f", host) is None
    assert core.split_file_link(f"https://{host}/paywall/clip.mp4", host) is None
    assert core.split_file_link(f"https://{host}/torrent-http-proxy/../token/x", host) is None


# --- rewriting


def test_webtor_stream_rewritten():
    s = {"name": "[WT] bitmagnet 1080p", "url": f"https://webtor.example/token/{WT}/stremio/resolve/{JWT}"}
    out = rw().webtor_stream(s)
    assert out["url"] == f"{BASE}/play/{JWT}"
    assert WT not in json.dumps(out)


def test_stream_with_token_elsewhere_dropped():
    s = {"name": "x", "url": f"https://webtor.example/token/{WT}/stremio/other", "title": "t"}
    assert rw().webtor_stream(s) is None
    s = {"name": "x", "url": f"https://webtor.example/token/{WT}/stremio/resolve/{JWT}", "description": WT}
    assert rw().webtor_stream(s) is None


def test_dub_stream_and_playlist():
    s = {"name": "Thai dub (AI)", "url": f"https://webtor.example/dub/addon/{DUB}/hls/7/dub-only/master.m3u8"}
    assert rw().dub_stream(s)["url"] == f"{BASE}/d/7/master.m3u8"
    pl = (
        "#EXTM3U\n"
        f'#EXT-X-MEDIA:TYPE=AUDIO,URI="https://webtor.example/dub/addon/{DUB}/hls/7/dub-only/dub.m3u8"\n'
        f"https://webtor.example/dub/addon/{DUB}/hls/7/dub-only/video.m3u8\n"
        f'#EXT-X-MAP:URI="https://webtor.example/dub/addon/{DUB}/hls/7/dub-only/video/init.mp4"\n'
        f"https://webtor.example/dub/addon/{DUB}/hls/7/dub-only/video/v-1.m4s\n"
    )
    out = rw().playlist(pl)
    assert DUB not in out
    assert f"{BASE}/d/7/dub.m3u8" in out and f"{BASE}/d/7/video/v-1.m4s" in out
    assert rw().playlist(f"#EXTM3U\nhttps://x/{DUB}/other\n") is None


def test_subtitle_rewritten():
    job = "0123456789abcdef0123456789abcdef"
    s = {"id": "a", "lang": "tha", "label": "Thai (AI)", "url": f"https://subs.example/token/{SUBS}/sub/{job}.tha.srt"}
    assert rw().subtitle(s)["url"] == f"{BASE}/sub/{job}.tha.srt"


def test_webtor_file_links_never_pass():
    # Webtor's own api-key and file token, in whatever field
    assert rw().tainted({"externalUrl": "https://webtor.example/torrent-http-proxy/ab/f.mkv?api-key=k&token=t"})
    assert rw().tainted({"poster": "https://x/?API-KEY=k"})
    assert not rw().tainted({"poster": "https://img.example/p.jpg"})


def test_split_file_link_refuses_encoded_traversal():
    host = "webtor.example"
    for bad in ("%2e%2e", "a%2Fb", "a%5cb", "a%00"):
        assert core.split_file_link(f"https://{host}/torrent-http-proxy/ab/{bad}/f.mkv", host) is None, bad


def test_clean_drops_tainted():
    assert rw().clean([{"id": "tt1"}, {"id": "x", "poster": f"https://x/{WT}"}, "junk"]) == [{"id": "tt1"}]


# --- merging


def test_merge_subtitles_order():
    ours = [{"lang": "eng", "url": "u-eng-ai"}, {"lang": "tha", "url": "u-tha"}]
    os_ = [{"lang": "ger", "url": "o-ger"}, {"lang": "eng", "url": "o-eng"}, {"lang": "eng", "url": "u-eng-ai"}]
    assert [s["url"] for s in core.merge_subtitles(ours, os_)] == ["u-tha", "u-eng-ai", "o-eng", "o-ger"]
    assert core.merge_subtitles(None, os_)[0]["url"] == "o-eng"
    # OpenSubtitles' human Thai right after the AI one
    got = core.merge_subtitles(ours, os_ + [{"lang": "tha", "url": "o-tha"}])
    assert [s["url"] for s in got][:2] == ["u-tha", "o-tha"]
    assert core.merge_subtitles(ours, None)[0]["url"] == "u-tha"


def test_merge_streams_order():
    assert core.merge_streams([{"n": "vault"}, {"n": "wt"}], [{"n": "dub"}]) == [{"n": "vault"}, {"n": "wt"}, {"n": "dub"}]
    assert core.merge_streams(None, [{"n": "dub"}]) == [{"n": "dub"}]


def test_manifest_has_everything():
    m = core.manifest("Dave", [{"type": "movie", "id": "top", "name": "Popular", "extra": [{"name": "search"}]}, {"type": "movie", "id": "calendar-videos"}])
    names = {r["name"] for r in m["resources"]}
    assert names == {"catalog", "meta", "stream", "subtitles"}
    ids = [c["id"] for c in m["catalogs"]]
    assert ids[:2] == ["webtor-vault", "webtor-vault"] and "cinemeta.top" in ids and "cinemeta.calendar-videos" not in ids
    assert all(c.get("name") for c in m["catalogs"])
    # Cinemeta down: rows and search still listed
    m = core.manifest("Dave", None)
    assert any(c["id"] == "cinemeta.top" and any(e["name"] == "search" for e in c["extra"]) for c in m["catalogs"])


def test_validation():
    assert core.valid_id("tt0111161") and core.valid_id("tt0903747:1:5") and core.valid_id("wtv:" + "a" * 40)
    assert not core.valid_id("../x") and not core.valid_id("tt1/../../x")
    assert core.valid_extra("search=the%20matrix&skip=20")
    assert core.valid_extra("filename=a:b.mkv")
    assert not core.valid_extra("a%2fb") and not core.valid_extra("a/b") and not core.valid_extra("a%5Cb")


# --- state


def test_state_lifecycle():
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, "state.json")
        s = State(p, KEY)
        c1 = s.code_for("philon")
        c2 = s.code_for("dave")
        assert c1 != c2 and s.resolve(c1)[0] == "philon"
        assert stat.S_IMODE(os.stat(p).st_mode) == 0o600
        assert c1 not in open(p).read() and c2 not in open(p).read()
        # survives a restart
        assert State(p, KEY).resolve(c1)[0] == "philon"
        # reset: a new code, the old one dead, the other person untouched
        s.reset("philon")
        n1 = s.code_for("philon")
        assert n1 != c1 and s.resolve(c1) is None and s.resolve(c2)[0] == "dave"
        # revoke: dead, no code; restore: a NEW code
        nonce = s.accounts["philon"]["nonce"]
        s.revoke("philon")
        assert s.resolve(n1) is None and s.code_for("philon") is None and not s.active("philon", nonce)
        assert s.resolve(c2)[0] == "dave"
        s.restore("philon")
        r = s.code_for("philon")
        assert r and r not in (c1, n1)
        assert s.resolve("zzzzzzzzzzzz") is None and s.resolve("short") is None


def test_state_touch_and_listing():
    with tempfile.TemporaryDirectory() as d:
        s = State(os.path.join(d, "state.json"), KEY)
        s.code_for("philon")
        s.touch("philon")
        assert s.dirty
        s.flush()
        rows = s.listing()
        assert rows[0]["account"] == "philon" and rows[0]["last_used"] >= int(time.time()) - 5


# --- page


def test_page_contents():
    cfg = {"webtorUrl": "https://webtor.example", "releases": {"tv": "https://r/tv", "mobile": "https://r/m", "tvShort": "x"}, "links": [{"name": "bitmagnet", "url": "https://b", "text": "search"}]}
    html = page.render(cfg, "philon", "https://tv.example/abcdefghjkmn", "c" * 64, None)
    assert "https://tv.example/abcdefghjkmn" in html and "<svg" in html
    assert "stremio://tv.example/abcdefghjkmn/manifest.json" in html
    assert "Accounts (admin)" not in html
    admin = page.render(cfg, "dave", "https://tv.example/x", "c", [{"account": "philon", "created": 1, "last_used": None, "revoked": None}])
    assert "Accounts (admin)" in admin and "Revoke" in admin
    assert "<script" in html and "src=" not in html.split("<script", 1)[1].split(">", 1)[0]
    evil = page.render(cfg, "<b>x", None, "c", None)
    assert "<b>x" not in evil


def test_page_stremio_section():
    cfg = {"releases": {}}
    html = page.render(cfg, "philon", "https://tv.example/abcdefghjkmn", "c" * 64, None)
    assert "Stremio (Samsung, LG, Hisense or any TV with Stremio)" in html
    assert '<div class=link id=stremiolink>https://tv.example/abcdefghjkmn/manifest.json</div>' in html
    assert "data-copy=stremiolink>Copy address<" in html and ">Install in Stremio<" in html
    assert "https://web.stremio.com/#/addons?addon=https%3A%2F%2Ftv.example%2Fabcdefghjkmn%2Fmanifest.json" in html
    assert "same Stremio account" in html and "Thai (AI)" in html
    # no address (revoked): no Stremio section either
    assert "id=stremiolink" not in page.render(cfg, "philon", None, "c", None)
    assert "/manifest.json" in page.open_page("https://tv.example/abcdefghjkmn")


# --- codes typed on a TV (capitals)


def test_route_folds_case_without_widening_the_code_space():
    from nuvio_addon.server import ADDON_ROUTE
    with tempfile.TemporaryDirectory() as d:
        s = State(os.path.join(d, "state.json"), KEY)
        c = s.code_for("philon")
        for typed in (c.upper(), c[:6].upper() + c[6:], c):
            m = ADDON_ROUTE.match(f"/{typed}/manifest.json")
            assert m and s.resolve(m.group("code").lower())[0] == "philon"
        # the state itself stays strict: only the server folds
        assert s.resolve(c.upper()) is None
    # every character that folds into the alphabet is the alphabet's own
    # letter in either case: no other typed character maps onto a code
    folded = {ch for ch in map(chr, range(0x110000)) if ch.lower() in core.ALPHABET and ADDON_ROUTE.match(f"/{ch}")}
    assert folded == set(core.ALPHABET) | {x.upper() for x in core.ALPHABET if x.isalpha()}
    for bad in "IiLlOo01":
        assert not core.CODE_RE.fullmatch((bad + "abcdefghjkm").lower())


# --- redirects of Cinemeta and OpenSubtitles


def test_redirect_target():
    cur = "https://v3-cinemeta.strem.io/catalog/movie/top.json"
    dom = ["strem.io"]
    assert core.redirect_target("https://cinemeta-catalogs.strem.io/top/catalog/movie/top.json", cur, dom) == (
        "https://cinemeta-catalogs.strem.io/top/catalog/movie/top.json", False)
    assert core.redirect_target("https://Cinemeta-Catalogs.strem.io:443/top/catalog/movie/top/skip=100.json?x=1#f", cur, dom) == (
        "https://cinemeta-catalogs.strem.io/top/catalog/movie/top/skip=100.json?x=1", False)
    assert core.redirect_target("HTTPS://cinemeta-catalogs.strem.io/x.json", cur, dom) == ("https://cinemeta-catalogs.strem.io/x.json", False)
    # relative and same origin: as trusted as the base
    assert core.redirect_target("/x/y.json", cur, dom) == ("https://v3-cinemeta.strem.io/x/y.json", True)
    assert core.redirect_target("/x.json", "http://127.0.0.1:3380/cinemeta/a.json", []) == ("http://127.0.0.1:3380/x.json", True)
    for bad in [
        "http://cinemeta-catalogs.strem.io/top.json",  # not https
        "https://127.0.0.1/x", "https://[::1]/x", "https://2130706433/x", "https://10.0.0.1/x",
        "https://evil.example/x", "https://strem.io.evil.example/x", "https://evilstrem.io/x",
        "https://user@cinemeta-catalogs.strem.io/x", "https://cinemeta-catalogs.strem.io:8443/x",
        "https://cinemeta-catalogs.strem.io\\@evil.example/x", "//evil.example/x", "https://a.strem.io/../x",
        "https://a.strem.io/x y", "ftp://a.strem.io/x", "", "https://a.strem.io/x?a=<b>",
        "http://127.0.0.1:3341/x",
    ]:
        assert core.redirect_target(bad, cur, dom) is None, bad
    # the stub's base: another loopback port is another origin, refused
    assert core.redirect_target("http://127.0.0.1:3341/x", "http://127.0.0.1:3380/cinemeta/a.json", ["strem.io"]) is None
    assert core.redirect_target("https://a.strem.io/x", cur, []) is None


def test_public_address():
    from nuvio_addon.server import public_address
    assert public_address("1.1.1.1") and public_address("2606:4700::1111")
    for a in ["127.0.0.1", "10.1.2.3", "192.168.1.1", "100.64.0.1", "169.254.169.254", "::1", "fd00::1", "fe80::1%eth0",
              "::ffff:127.0.0.1", "0.0.0.0", "224.0.0.1", "nonsense", "::7f00:1", "64:ff9b::7f00:1", "64:ff9b::a00:1",
              "2002:7f00:1::1", "::"]:
        assert not public_address(a), a


def test_public_resolver_drops_private_answers():
    import asyncio

    import pytest
    from nuvio_addon.server import PublicResolver

    class Fake:
        def __init__(self, addrs):
            self.addrs = addrs

        async def resolve(self, host, port=0, family=0):
            return [{"hostname": host, "host": a, "port": port, "family": family, "proto": 0, "flags": 0} for a in self.addrs]

        async def close(self):
            pass

    async def run(addrs):
        r = PublicResolver.__new__(PublicResolver)
        r.inner = Fake(addrs)
        return [x["host"] for x in await r.resolve("cinemeta-catalogs.strem.io", 443)]

    assert asyncio.run(run(["127.0.0.1", "1.1.1.1", "10.0.0.1"])) == ["1.1.1.1"]
    with pytest.raises(OSError):
        asyncio.run(run(["127.0.0.1", "::1", "192.168.1.5"]))


# --- WebDAV logins


def test_dav_password_and_basic():
    pws = {core.new_dav_password() for _ in range(50)}
    assert len(pws) == 50 and all(core.DAV_RE.fullmatch(p) for p in pws)
    import base64 as b

    def hdr(s):
        return "Basic " + b.b64encode(s.encode()).decode()

    assert core.parse_basic(hdr("Chris:pw:with:colons")) == ("chris", "pw:with:colons")
    assert core.parse_basic(hdr("nocolon")) is None
    assert core.parse_basic(hdr("../x:pw")) is None
    assert core.parse_basic("Bearer abc") is None
    assert core.parse_basic("Basic !!!") is None
    assert core.parse_basic("Basic " + "A" * 600) is None
    assert core.dav_hash(KEY, "chris", "p") != core.dav_hash(KEY, "dave", "p")
    assert core.dav_hash(KEY, "chris", "p") != core.dav_hash(b"x" * 32, "chris", "p")


def test_state_dav_lifecycle():
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, "state.json")
        s = State(p, KEY)
        s.code_for("chris")
        s.code_for("dave")
        assert not s.dav_on("chris") and not s.dav_check("chris", "x")
        h1 = core.dav_hash(KEY, "chris", "pw1")
        assert s.dav_set("chris", h1) and s.dav_on("chris")
        assert s.dav_check("chris", h1) and not s.dav_check("chris", core.dav_hash(KEY, "chris", "pw2"))
        assert not s.dav_check("dave", h1), "another account's hash"
        assert "pw1" not in open(p).read()
        # survives a restart
        assert State(p, KEY).dav_check("chris", h1)
        # a new password: the old one stops
        h2 = core.dav_hash(KEY, "chris", "pw2")
        s.dav_set("chris", h2)
        assert not s.dav_check("chris", h1) and s.dav_check("chris", h2)
        # the address reset leaves WebDAV alone; off switches it off
        s.reset("chris")
        assert s.dav_check("chris", h2)
        s.dav_off("chris")
        assert not s.dav_on("chris") and not s.dav_check("chris", h2)
        # revoke drops it, restore does not bring it back
        s.dav_set("chris", h2)
        s.revoke("chris")
        assert not s.dav_check("chris", h2) and not s.dav_set("chris", h2)
        s.restore("chris")
        assert not s.dav_on("chris") and not s.dav_check("chris", h2)
        assert not s.dav_set("nobody", h2)
        rows = {r["account"]: r for r in s.listing()}
        assert rows["chris"]["dav"] is False


def test_page_dav_section():
    cfg = {"webtorUrl": "https://webtor.example", "releases": {}, "links": []}
    url = "https://tv.example/webdav/"
    off = page.render(cfg, "chris", "https://tv.example/abcdefghjkmn", "c" * 64, None, "", {"url": url, "on": False, "password": None})
    assert "Make a WebDAV password" in off and "Switch WebDAV off" not in off and "WebDAV server (HTTPS)" in off
    shown = page.render(cfg, "chris", "https://tv.example/abcdefghjkmn", "c" * 64, None, "", {"url": url, "on": True, "password": "abcdefghjkmnpqrstuvw"})
    assert "abcdefghjkmnpqrstuvw" in shown and "shown only this once" in shown and "Switch WebDAV off" in shown
    on = page.render(cfg, "chris", "https://tv.example/abcdefghjkmn", "c" * 64, None, "", {"url": url, "on": True, "password": None})
    assert "abcdefghjkmnpqrstuvw" not in on and "Make a new password" in on
    none = page.render(cfg, "chris", None, "c", None)
    assert "WebDAV" not in none
