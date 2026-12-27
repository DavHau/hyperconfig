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


def test_manifest_names():
    # the add-on is "Webtor" (all of Dave's server), its vault rows "Vault";
    # the id stays, so an installed add-on just updates
    m = core.manifest(core.DEFAULT_NAME, None)
    assert m["name"] == "Webtor" and m["id"] == "com.davhau.nuvio"
    assert [c["name"] for c in m["catalogs"][:2]] == ["Vault", "Vault"]
    assert "Vault" in m["description"] and "films" not in m["name"]


# --- stream rows as Nuvio shows them


def test_split_stream_name():
    assert core.split_stream_name("⭐ [⚡WT]\nVault\n2160p DV HDR Remux") == ("Vault", ["4K", "DV", "HDR", "Remux"], "⚡WT", True)
    assert core.split_stream_name("[WT]\nbitmagnet\n4k HDR") == ("bitmagnet", ["4K", "HDR"], "WT", False)
    assert core.split_stream_name("[WT]\nThe Pirate Bay\n1080p") == ("The Pirate Bay", ["1080p"], "WT", False)
    assert core.split_stream_name("[WT]\nbitmagnet") == ("bitmagnet", [], "WT", False)
    assert core.split_stream_name("") == ("", [], "", False)
    # Discover splits labels on "|" too (Torrentio-style names)
    assert core.split_stream_name("[P2P]\nTorrentio\n4k DV | HDR10+") == ("Torrentio", ["4K", "DV", "HDR10+"], "P2P", False)


def test_present_marker_rows():
    lib = {"name": "⭐ [⚡WT]\nWebtor.io\n1080p", "title": "Film\n💾 1.41 GB  ⚙️ Library"}
    assert core.present_stream(lib, None, False)["name"] == "⭐ ⚡ Library · 1080p"
    assert core.present_stream({"name": "[P2P]\nTorrentio\n4k", "title": "x"}, None, False)["name"] == "P2P · Torrentio · 4K"
    assert core.present_stream({"name": "[⚡RD]\nbitmagnet\n1080p", "title": "x"}, None, False)["name"] == "⚡ RD · bitmagnet · 1080p"


def test_runtime_minutes():
    assert core.runtime_minutes("166 min") == 166
    assert core.runtime_minutes("2h 46min") == 166
    assert core.runtime_minutes("1h") == 60
    assert core.runtime_minutes("45m") == 45
    for bad in (None, "", "N/A", "0 min", 166, "about two hours"):
        assert core.runtime_minutes(bad) is None, bad


def test_present_vault_stream():
    s = {
        "name": "⭐ [⚡WT]\nVault\n2160p DV HDR Remux",
        "title": "Dune.Part.Two.2024.UHD.BluRay.2160p.DV.HEVC.REMUX-FraMeSToR\n💾 64.29 GB ⚙️ Vault",
        "url": BASE + "/play/x",
        "behaviorHints": {"bingeGroup": "webtorio|ab", "videoSize": 69030000000},
    }
    out = core.present_stream(s, 166, False)
    assert out["name"] == "Vault · 4K DV HDR Remux"
    # 69.03e9 B x 8 / 9960 s = 55.4 Mbit/s
    assert out["description"] == "Dune.Part.Two.2024.UHD.BluRay.2160p.DV.HEVC.REMUX-FraMeSToR\n💾 64.3 GB · ~55 Mbit/s"
    assert out["title"] == out["description"]
    assert out["behaviorHints"] == {"bingeGroup": "webtorio|ab", "videoSize": 69030000000}
    assert out["url"] == s["url"] and s["name"].startswith("⭐")  # the input is not changed
    # Webtor before its vault rows were renamed / without a size
    old = core.present_stream({"name": "⭐ [⚡WT]\nWebtor vault\n2160p", "title": "Film.2160p\n⚙️ Vault"}, 120, False)
    assert old["name"] == "Vault · 4K" and old["description"] == "Film.2160p" and "behaviorHints" not in old


def test_present_search_stream():
    s = {"name": "[WT]\nbitmagnet\n2160p", "title": "Dune Part Two (2024) [2160p] [4K] [WEB] [YTS.MX]\n👤 233 💾 7.40 GB"}
    out = core.present_stream(s, 166, False)
    assert out["name"] == "bitmagnet · 4K"
    assert out["description"] == "Dune Part Two (2024) [2160p] [4K] [WEB] [YTS.MX]\n💾 7.4 GB · ~6.4 Mbit/s · 👤 233"
    assert out["behaviorHints"]["videoSize"] == int(7.40 * 1024**3)
    # already on the server
    assert core.present_stream(dict(s, name="[⚡WT]\nbitmagnet\n2160p"), 166, False)["name"] == "⚡ bitmagnet · 4K"
    # runtime unknown: size only
    assert core.present_stream(s, None, False)["description"].endswith("\n💾 7.4 GB · 👤 233")


def test_present_episode_streams():
    pack = {"name": "[WT]\nbitmagnet\n1080p", "title": "Show.S01.1080p.WEB-DL\n👤 9 💾 20.00 GB"}
    one = {"name": "[WT]\nbitmagnet\n1080p", "title": "Show.S01E05.1080p.WEB-DL\n👤 9 💾 1.50 GB"}
    rng = {"name": "[WT]\nbitmagnet\n1080p", "title": "Show.S01E01-E03.1080p.WEB-DL\n👤 9 💾 4.50 GB"}
    vault = {"name": "⭐ [⚡WT]\nVault\n1080p", "title": "Show.S01.1080p\n💾 1.20 GB ⚙️ Vault", "behaviorHints": {"videoSize": 1288490188}}
    # a season pack's size over one episode's runtime is no bitrate
    assert "Mbit/s" not in core.present_stream(pack, 45, True)["description"]
    assert "Mbit/s" not in core.present_stream(rng, 45, True)["description"]
    assert core.present_stream(one, 45, True)["description"].endswith("💾 1.5 GB · ~4.8 Mbit/s · 👤 9")
    # the vault row's size is the episode's own file
    assert core.present_stream(vault, 45, True)["description"].endswith("💾 1.2 GB · ~3.8 Mbit/s")


def test_bitrate_bounds():
    assert core.average_bitrate(10 * 1024**3, 1) is None  # not a film's
    assert core.average_bitrate(0, 100) is None and core.average_bitrate(10**9, None) is None
    assert core.fmt_bitrate(55.4e6) == "55 Mbit/s" and core.fmt_bitrate(6.4e6) == "6.4 Mbit/s"
    assert core.fmt_size(800 * 1024**2) == "800 MB" and core.fmt_size(int(1.5 * 1024**3)) == "1.5 GB"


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


def test_state_drops_removed_webdav_fields():
    # state.json from before WebDAV was removed: the account and its code
    # keep working, the password hash and its times are dropped on load
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, "state.json")
        c = State(p, KEY).code_for("philon")
        assert c
        with open(p) as f:
            data = json.load(f)
        data["accounts"]["philon"].update(dav="ab" * 32, dav_created=1, dav_used=2)
        with open(p, "w") as f:
            json.dump(data, f)
        s = State(p, KEY)
        assert s.resolve(c)[0] == "philon"
        assert not any(k.startswith("dav") for k in s.accounts["philon"])
        assert set(s.listing()[0]) == {"account", "created", "last_used", "revoked"}
        with open(p) as f:
            assert "dav" not in json.load(f)["accounts"]["philon"]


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


# --- the Local torrent add-on


def jwt(claims: dict) -> str:
    import base64 as b

    def enc(o):
        return b.urlsafe_b64encode(json.dumps(o).encode()).rstrip(b"=").decode()

    return f"{enc({'alg': 'HS256', 'typ': 'JWT'})}.{enc(claims)}.c2lnbmF0dXJl"


H1, H2 = "ab" * 20, "cd" * 20
TRACKERS = ["udp://tracker.example:1337/announce", "https://t2.example/announce"]


def wt_url(claims):
    return f"https://webtor.example/token/{WT}/stremio/resolve/{jwt(claims)}"


def test_torrent_of():
    assert core.torrent_of(wt_url({"hash": H1, "idx": 3, "exp": 1})) == (H1, 3)
    assert core.torrent_of(wt_url({"hash": H1.upper(), "s": 1, "e": 2})) == (H1, None)
    assert core.torrent_of(wt_url({"hash": H1, "idx": True})) == (H1, None)
    assert core.torrent_of(wt_url({"hash": "x" * 40})) is None
    assert core.torrent_of(wt_url({"idx": 0})) is None
    assert core.torrent_of("https://webtor.example/other") is None
    assert core.torrent_of(f"https://webtor.example/token/{WT}/stremio/resolve/not.a-jwt!") is None
    assert core.torrent_of(None) is None


def test_local_stream_shape():
    raw = {"name": "⭐ [⚡WT]\nVault\n2160p DV HDR Remux", "title": "Some.Film.2160p.REMUX\n💾 64.29 GB ⚙️ Vault",
           "url": wt_url({"hash": H1, "idx": 2}), "behaviorHints": {"bingeGroup": "webtorio|x", "videoSize": 69030000000}}
    s = core.local_stream(raw, 166, False, TRACKERS)
    assert s["name"] == "Local torrent · 4K DV HDR Remux"
    assert s["infoHash"] == H1 and s["fileIdx"] == 2 and "url" not in s
    assert s["sources"] == ["tracker:udp://tracker.example:1337/announce", "tracker:https://t2.example/announce", f"dht:{H1}"]
    assert s["behaviorHints"] == {"bingeGroup": "nuvio-local|4K DV HDR Remux", "videoSize": 69030000000}
    assert s["description"] == "Some.Film.2160p.REMUX\nVault · 💾 64.3 GB · ~55 Mbit/s" == s["title"]
    # the same lines the Webtor row shows (shared code)
    w = core.present_stream(raw, 166, False)
    assert w["description"].split("\n")[1] in s["description"]
    # nothing of Webtor's link or token in the stream
    assert WT not in json.dumps(s) and "resolve" not in json.dumps(s)


def test_local_stream_search_result():
    raw = {"name": "[WT]\nThe Pirate Bay\n1080p", "title": "Some.Film.1080p\n👤 12 💾 7.40 GB", "url": wt_url({"hash": H2})}
    s = core.local_stream(raw, 166, False, [])
    assert s["name"] == "Local torrent · 1080p" and "fileIdx" not in s
    assert s["description"] == "Some.Film.1080p\nThe Pirate Bay · 💾 7.4 GB · ~6.4 Mbit/s · 👤 12"
    assert s["sources"] == [f"dht:{H2}"] and s["behaviorHints"]["videoSize"] == 7945689497


def test_local_stream_skips():
    # no infohash in the link (Webtor could not resolve a Jackett
    # .torrent-only result: it never lists it; nor do we anything else)
    assert core.local_stream({"name": "[WT]\nYTS\n1080p", "url": wt_url({"s": 1})}, None, False, []) is None
    assert core.local_stream({"name": "p2p", "infoHash": H1}, None, False, []) is None
    assert core.local_stream({"name": "dub", "url": "https://webtor.example/dub/addon/x/hls/7/dub-only/master.m3u8"}, None, False, []) is None
    # an episode: a season pack without a known file would play the
    # largest file (Nuvio's engine): dropped; one named episode kept
    pack = {"name": "[WT]\nbitmagnet\n1080p", "title": "Show.S01.1080p\n💾 30 GB", "url": wt_url({"hash": H1, "s": 1, "e": 2})}
    one = {"name": "[WT]\nbitmagnet\n1080p", "title": "Show.S01E02.1080p\n💾 2 GB", "url": wt_url({"hash": H2, "s": 1, "e": 2})}
    known = dict(pack, url=wt_url({"hash": H1, "idx": 1}))
    assert core.local_stream(pack, 50, True, []) is None
    assert core.local_stream(one, 50, True, [])["infoHash"] == H2
    assert core.local_stream(known, 50, True, [])["fileIdx"] == 1
    # a film: no file index is fine (the largest video is the film)
    assert core.local_stream(pack, 50, False, []) is not None


def test_local_manifest():
    m = core.local_manifest()
    assert m["id"] == "com.davhau.nuvio.local" and m["id"] != core.manifest(core.DEFAULT_NAME, None)["id"]
    assert m["name"] == "Local torrent" and m["name"] != core.DEFAULT_NAME
    assert m["catalogs"] == [] and [r["name"] for r in m["resources"]] == ["stream", "subtitles"]
    assert "without a VPN" in m["description"]


# --- what was opened, for the vault's cleaner


def film_jwt(h):
    import base64

    return "e30." + base64.urlsafe_b64encode(json.dumps({"hash": h}).encode()).decode().rstrip("=") + ".s"


def row(h, name="[WT]\nbitmagnet\n1080p"):
    return {"name": name, "url": f"https://webtor.example/token/{WT}/stremio/resolve/{film_jwt(h)}"}


F1, F2, F3, F4 = "1" * 40, "2" * 40, "3" * 40, "4" * 40


def opened_app(tmp, answers):
    """A server with Webtor's answers by path (a missing one: Webtor down)."""
    import asyncio

    from nuvio_addon.server import App

    a = App.__new__(App)
    a.lookups = asyncio.Semaphore(4)
    a.opened_path = os.path.join(tmp, "opened.json")
    a.pending, a.looking, a.tasks, a.t, a.asked = a.load_opened(), set(), set(), {"webtor": 1}, []
    a.webtor_url = lambda p: p
    a.answers = answers

    async def fetch(name, url, timeout, **kw):
        a.asked.append(url)
        return answers.get(url)
    a.fetch = fetch
    return a


def lines(capfd):
    return [x for x in capfd.readouterr().err.splitlines() if "infohash=" in x]


def run_opened(a, *titles):
    import asyncio

    async def go():
        for t in titles:
            a.opened(*t)
        for key in list(a.pending):
            a.look_up(key)
        while a.tasks:
            await asyncio.gather(*a.tasks)
            await asyncio.sleep(0)
    asyncio.run(go())


CAT = "catalog/{}/webtor-vault.json"
NONE = {CAT.format("movie"): {"metas": []}, CAT.format("series"): {"metas": []}}


def test_opened_names_the_vault_films_only(tmp_path, capfd):
    answers = NONE | {
        CAT.format("movie"): {"metas": [{"id": "tt0000001"}, {"id": "wtv:" + F3}]},
        "stream/movie/tt0000001.json": {"streams": [row(F1, "⭐ [⚡WT]\nVault\n2160p"), row(F2), row(F3), row(F4, "⭐ [WT]\nwebtor.io\n1080p"), {"name": "x"}]},
    }
    a = opened_app(tmp_path, answers)
    run_opened(a, ("movie", "tt0000001"), ("movie", "tt0000001"))
    assert lines(capfd) == [f"<7>opened infohash={h}" for h in (F1, F3, F4)]
    assert a.pending == {} and json.load(open(a.opened_path)) == [] and a.asked.count("stream/movie/tt0000001.json") == 1


def test_opened_elsewhere_costs_no_search(tmp_path, capfd):
    a = opened_app(tmp_path, NONE)
    run_opened(a, ("movie", "tt0000009"), ("movie", "wt-abc"))
    assert lines(capfd) == [] and not [u for u in a.asked if u.startswith("stream/")] and a.pending == {}


def test_opened_but_absent_from_the_list(tmp_path, capfd):
    from nuvio_addon import server

    url = "stream/movie/tt0000001.json"
    answers = NONE | {CAT.format("movie"): {"metas": [{"id": "tt0000001"}]}, url: {"streams": [row(F2)]}}
    a = opened_app(tmp_path, answers)
    run_opened(a, ("movie", "tt0000001"))
    assert lines(capfd) == [] and a.pending["movie/tt0000001"]["absent"] == 1
    # the list is whole again
    answers[url] = {"streams": [row(F1, "Vault")]}
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}
    # another season only: dropped without a word
    answers[url] = {"streams": []}
    run_opened(a, ("movie", "tt0000001"))
    for _ in range(server.OPENED_TRIES_ABSENT):
        run_opened(a)
    assert lines(capfd) == [] and a.pending == {}


def test_opened_while_a_film_is_unnamed(tmp_path, capfd):
    # not identified for the moment: the catalogue is asked again, no search
    url = "stream/movie/tt0000001.json"
    answers = NONE | {CAT.format("movie"): {"metas": [{"id": "wtv:" + F1}]}, url: {"streams": []}}
    a = opened_app(tmp_path, answers)
    run_opened(a, ("movie", "tt0000001"))
    run_opened(a)
    assert a.asked.count(url) == 1 and len(a.pending) == 1
    answers[CAT.format("movie")] = {"metas": [{"id": "tt0000001"}]}
    answers[url] = {"streams": [row(F1, "Vault")]}
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}


def test_opened_mixed_failures(tmp_path, capfd):
    """No answer uses up neither the search nor the tries of an incomplete list."""
    from nuvio_addon import server

    url, cat = "stream/movie/tt0000001.json", CAT.format("movie")
    good = [row(F1, "Vault")]
    # a film Webtor cannot name: no answer at first, or none for the list
    for first in ({}, NONE | {cat: {"metas": [{"id": "wtv:" + F3}]}}):
        a = opened_app(tmp_path, dict(first))
        run_opened(a, ("movie", "tt0000001"))
        a.answers.update(NONE | {cat: {"metas": [{"id": "wtv:" + F3}]}, url: {"streams": [row(F3)]}})
        run_opened(a)
        assert lines(capfd) == [f"<7>opened infohash={F3}"] and a.pending == {}
    # silent for a while, then an incomplete list or an unnamed film, then good
    for then in ({cat: {"metas": [{"id": "tt0000001"}]}, url: {"streams": []}},
                 {cat: {"metas": [{"id": "wtv:" + F1}]}, url: {"streams": []}}):
        a = opened_app(tmp_path, {})
        run_opened(a, ("movie", "tt0000001"))
        for _ in range(server.OPENED_TRIES_ABSENT):
            run_opened(a)
        a.answers.update(NONE | then)
        run_opened(a)
        assert lines(capfd) == [] and len(a.pending) == 1
        a.answers.update({cat: {"metas": [{"id": "tt0000001"}]}, url: {"streams": good}})
        run_opened(a)
        assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}


def test_opened_unnamed_row_does_not_hide_the_vault(tmp_path, capfd):
    url, cat = "stream/movie/tt0000001.json", CAT.format("movie")
    a = opened_app(tmp_path, NONE | {cat: {"metas": [{"id": "tt0000001"}, {"id": "wtv:" + F3}]}, url: {"streams": [row(F3)]}})
    run_opened(a, ("movie", "tt0000001"))
    assert lines(capfd) == [f"<7>opened infohash={F3}"] and len(a.pending) == 1
    a.answers[url] = {"streams": [row(F3), row(F1, "Vault")]}
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}


def test_opened_name_lost_in_between(tmp_path, capfd):
    # an incomplete list while the title was named, then Webtor restarted
    url, cat = "stream/movie/tt0000001.json", CAT.format("movie")
    a = opened_app(tmp_path, NONE | {cat: {"metas": [{"id": "tt0000001"}]}, url: {"streams": []}})
    run_opened(a, ("movie", "tt0000001"))
    a.answers.update({cat: {"metas": [{"id": "wtv:" + F1}]}, url: {"streams": [row(F1)]}})
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}


def test_opened_tries_are_spread(tmp_path, capfd):
    import asyncio

    url = "stream/movie/tt0000001.json"
    a = opened_app(tmp_path, NONE | {CAT.format("movie"): {"metas": [{"id": "tt0000001"}]}, url: {"streams": []}})

    async def go():
        a.opened("movie", "tt0000001")
        at = []
        for minute in range(60):
            if minute:
                a.look_up_due()
            n = a.asked.count(url)
            while a.tasks:
                await asyncio.gather(*a.tasks)
                await asyncio.sleep(0)
            at += [minute] * (a.asked.count(url) - n)
        return at
    assert asyncio.run(go()) == [0, 2, 6, 14, 30]
    assert lines(capfd) == [] and a.pending == {}


def test_opened_again_while_pending(tmp_path, capfd):
    from nuvio_addon import server

    url = "stream/movie/tt0000001.json"
    a = opened_app(tmp_path, NONE | {CAT.format("movie"): {"metas": [{"id": "tt0000001"}]}, url: {"streams": []}})
    run_opened(a, ("movie", "tt0000001"))
    for _ in range(server.OPENED_TRIES_ABSENT - 2):
        run_opened(a)
    a.opened("movie", "tt0000001")
    assert a.pending["movie/tt0000001"]["wait"] == 1
    run_opened(a)
    a.answers[url] = {"streams": [row(F1, "Vault")]}
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}


def test_opened_again_searches_again_for_an_unnamed_film(tmp_path, capfd):
    url = "stream/movie/tt0000001.json"
    a = opened_app(tmp_path, NONE | {CAT.format("movie"): {"metas": [{"id": "wtv:" + F1}]}, url: {"streams": []}})
    run_opened(a, ("movie", "tt0000001"))
    a.answers[url] = {"streams": [row(F1)]}
    run_opened(a)
    assert lines(capfd) == [] and a.asked.count(url) == 1
    run_opened(a, ("movie", "tt0000001"))
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}


def test_opened_library_row_does_not_hide_the_vault(tmp_path, capfd):
    from nuvio_addon import server

    url, lib = "stream/movie/tt0000001.json", row(F4, "\u2b50 [WT]\nwebtor.io\n1080p")
    a = opened_app(tmp_path, NONE | {CAT.format("movie"): {"metas": [{"id": "tt0000001"}]}, url: {"streams": [lib]}})
    run_opened(a, ("movie", "tt0000001"))
    assert lines(capfd) == [f"<7>opened infohash={F4}"] and len(a.pending) == 1
    a.answers[url] = {"streams": [lib, row(F1, "Vault")]}
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}
    # the Library's row stands for the vault's film: said once, then done
    a.answers[url] = {"streams": [lib]}
    run_opened(a, ("movie", "tt0000001"))
    for _ in range(server.OPENED_TRIES_ABSENT):
        run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F4}"] and a.pending == {}


def test_opened_lookup_that_crashes_is_a_try(tmp_path, capfd):
    from nuvio_addon import server

    a = opened_app(tmp_path, {})

    async def broken(*_, **__):
        raise RuntimeError
    a.vault_films = broken
    run_opened(a, ("movie", "tt0000001"))
    for _ in range(server.OPENED_TRIES):
        run_opened(a)
    assert lines(capfd) == ["<7>opened infohash=unknown"] and a.pending == {}


def test_player_request_with_any_extra():
    from nuvio_addon.server import PLAYER, RESOURCE

    for rest in ("subtitles/movie/tt1.json", "local/subtitles/series/tt1%3A1%3A2.json", "subtitles/movie/tt1/filename=a%2Fb.json",
                 "subtitles/movie/tt1/filename=" + "x" * 2000 + ".json"):
        assert PLAYER.fullmatch(rest), rest
    assert not RESOURCE.fullmatch("subtitles/movie/tt1/filename=" + "x" * 2000 + ".json")
    for rest in ("stream/movie/tt1.json", "local/stream/movie/tt1.json", "meta/movie/tt1.json"):
        assert not PLAYER.fullmatch(rest), rest


def test_opened_without_a_title(tmp_path, capfd):
    a = opened_app(tmp_path, {})
    run_opened(a, ("series", f"wtv:{F1}:1:2"))
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.asked == []


def test_opened_survives_webtor_and_a_restart(tmp_path, capfd):
    from nuvio_addon import server

    run_opened(opened_app(tmp_path, {}), ("series", "tt0000003:1:2"))
    assert lines(capfd) == []
    a = opened_app(tmp_path, NONE | {
        CAT.format("series"): {"metas": [{"id": "tt0000003"}]},
        "stream/series/tt0000003:1:2.json": {"streams": [row(F1, "Vault")]},
    })
    assert stat.S_IMODE(os.stat(a.opened_path).st_mode) == 0o600
    run_opened(a)
    assert lines(capfd) == [f"<7>opened infohash={F1}"] and a.pending == {}
    # Webtor never answers: said once, then dropped
    a = opened_app(tmp_path, {})
    a.opened_path += "2"
    run_opened(a, ("movie", "tt0000001"))
    for _ in range(server.OPENED_TRIES):
        run_opened(a)
    assert lines(capfd) == ["<7>opened infohash=unknown"] and a.pending == {}
    # an unreadable file
    with open(a.opened_path, "w") as f:
        f.write("{")
    assert a.load_opened() == {} and lines(capfd) == ["<7>opened infohash=unknown"]


def test_etag():
    t = core.etag(b"{}")
    assert t.startswith('"') and t == core.etag(b"{}") and t != core.etag(b"[]")
    assert core.etag_matches(t, t) and core.etag_matches(f'"x", W/{t}', t) and core.etag_matches("*", t)
    assert not core.etag_matches(None, t) and not core.etag_matches('"x"', t)


def test_page_local_section():
    html = page.render({"releases": {}}, "philon", "https://tv.example/abcdefghjkmn", "c" * 64, None)
    assert "<div class=link id=locallink>https://tv.example/abcdefghjkmn/local</div>" in html
    assert 'href="stremio://tv.example/abcdefghjkmn/local/manifest.json"' in html
    assert page.LOCAL_NOTE in html and "without a VPN" in page.LOCAL_NOTE
    # no address (revoked): no Local torrent either
    assert "locallink" not in page.render({"releases": {}}, "philon", None, "c", None)


# --- play/: a torrent Webtor is still fetching


def play_run(answers, waited="", timeout=0.3):
    """play() against a Webtor whose /resolve gives `answers` in turn (a
    status, or None: no answer in time); the last one repeats."""
    import asyncio

    import aiohttp
    from aiohttp import web
    from nuvio_addon.server import App

    async def run():
        asked = []

        async def resolve(request):
            a = answers[min(len(asked), len(answers) - 1)]
            asked.append(a)
            if a is None:
                await asyncio.sleep(timeout * 3)
            if a == 302:
                raise web.HTTPFound("https://webtor.example/torrent-http-proxy/ab12/Some%20Film/film.mkv?token=x")
            return web.Response(status=a or 500)

        srv = web.Application()
        srv.router.add_get("/{p:.*}", resolve)
        runner = web.AppRunner(srv)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        port = site._server.sockets[0].getsockname()[1]
        app = App.__new__(App)
        app.gw, app.tok_webtor, app.webtor_host = f"http://127.0.0.1:{port}", WT, "webtor.example"
        app.t, app.resolved, app.gave_up, app.cfg, app.blob_key = {"resolve": timeout}, {}, {}, {}, KEY
        app.http = aiohttp.ClientSession()
        base, out, w = "https://tv.example/abcdefghjkmn", [], waited
        try:
            while True:
                r = await app.play("philon", "n", base, JWT, w)
                loc = r.headers.get("Location", "")
                out.append((r.status, loc))
                if not loc.startswith(f"{base}/play/{JWT}?w="):
                    # the phone app repeats a 404 at once: no second round
                    if r.status == 404 and app.gave_up:
                        n = len(asked)
                        assert (await app.play("philon", "n", base, JWT)).status == 404 and len(asked) == n
                    return out, len(asked)
                w = loc.rsplit("=", 1)[1]
        finally:
            await app.http.close()
            await runner.cleanup()

    return asyncio.run(run())


def test_play_holds_the_player_until_the_torrent_is_there():
    # "not yet" and a silent Webtor both send the player back, then it plays
    out, asked = play_run([503, None, 302])
    assert [s for s, _ in out] == [302, 302, 302] and asked == 3, out
    assert "/f/" in out[-1][1] and out[-1][1].endswith("/film.mkv"), out


def test_play_waits_take_their_time_and_a_known_link_wins():
    import asyncio
    import time

    from nuvio_addon.server import App

    t0 = time.monotonic()
    play_run([503], timeout=0.2)
    assert time.monotonic() - t0 >= 0.75  # 4 waits, though Webtor answered at once
    # another request gave up, then the torrent arrived: it plays
    app = App.__new__(App)
    app.resolved = {JWT: (time.time() + 60, ("ab12", "film.mkv", "token=x"))}
    app.gave_up, app.cfg, app.blob_key = {JWT: time.time() + 60}, {}, KEY
    r = asyncio.run(app.play("philon", "n", "https://tv.example/abcdefghjkmn", JWT))
    assert r.status == 302 and "/f/" in r.headers["Location"]


def test_play_waits_are_bounded_and_answers_stay_final():
    from nuvio_addon.server import PLAY_WAITS

    out, asked = play_run([503])
    assert out[-1] == (404, "") and asked == PLAY_WAITS + 1, out
    assert play_run([503], waited="99999")[1] == PLAY_WAITS + 1  # nonsense counts as none
    assert play_run([404]) == ([(404, "")], 1)
    assert play_run([403]) == ([(404, "")], 1)
    assert play_run([500]) == ([(502, "")], 1)
