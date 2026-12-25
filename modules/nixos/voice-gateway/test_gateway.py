"""Unit tests of the voice-gateway router: fake clock, mocked agents, ntfy,
announce and the OIDC/passkey step. Run: python -m pytest test_gateway.py
(the package's checkPhase does)."""

import asyncio
import json
import re

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import gateway as g
import unlock as ul
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

DEV = "sat-device"
OTHER = "other-device"


class Clock:
    def __init__(self):
        self.t = 1_000_000.0

    def __call__(self):
        return self.t


@pytest.fixture
def env(tmp_path):
    cfg = {
        "stateDir": str(tmp_path),
        "publicUrl": "https://voice.example",
        "allowedDevices": [DEV],
        "idleMinutes": 10,
        "unlockPhrases": ["unlock", "trusted mode", "entsperren"],
        "offPhrases": ["trusted mode off", "lock", "trusted modus aus"],
        "unlockRate": [3, 600],
        "replyTimeout": 5,
        "deviceNames": {DEV: "Living room"},
        "unlock": {"requestTtl": 90, "codeTtl": 60, "maxCodeFails": 3, "maxSigFails": 3,
                   "pairRate": [5, 3600], "pushHosts": ["ntfy.example"]},
        "oidc": {"clientId": "voice", "authorizationEndpoint": "https://id.example/authorize",
                 "user": "dave", "group": "voice", "maxAuthAge": 60},
    }
    clock = Clock()
    calls, pushes, announces, webpushes = [], [], [], []
    down = set()

    async def agent(name, text):
        calls.append((name, text))
        if name in down:
            raise g.AgentUnreachable(name)
        if name == "infra" and "done with admin" in text:
            gw.tool_lock("infra")  # what the agent does through MCP
            return "**Okay**, trusted mode is off."
        return f"{name} says hi"

    async def notify(title, message, **kw):
        pushes.append((title, message, kw))

    async def announce(msg):
        announces.append(msg)

    async def verify(code, flow, state):
        claims = {"nonce": flow.nonce, "auth_time": clock() - 5, "amr": ["phr"],
                  "preferred_username": "dave", "groups": ["voice"]}
        gw.check_claims(claims, flow)
        return claims

    async def push(endpoint, body, headers):
        webpushes.append((endpoint, body, headers))

    gw = g.Gateway(cfg, clock=clock, agent_call=agent, notify=notify, announce=announce,
                   verify_login=verify, push=push)
    return type("Env", (), dict(gw=gw, clock=clock, calls=calls, pushes=pushes, webpushes=webpushes,
                                announces=announces, down=down, cfg=cfg, tmp=tmp_path))


def run(coro):
    return asyncio.run(coro)


async def settle():
    for _ in range(5):
        await asyncio.sleep(0)


class Phone:
    """The app's side: a P-256 key (the Keystore key) and a push key pair."""

    def __init__(self):
        self.key = ec.generate_private_key(ec.SECP256R1())
        self.spki = ul.b64u(self.key.public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo))
        self.kid = ul.key_id(self.spki)
        self.push_key = ec.generate_private_key(ec.SECP256R1())
        self.auth = ul.b64u(b"0123456789abcdef")
        self.push = {"endpoint": "https://ntfy.example/upAbCdEf123456?up=1",
                     "p256dh": ul.b64u(self.push_key.public_key().public_bytes(
                         serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)),
                     "auth": self.auth}

    def sign(self, msg: bytes) -> str:
        return ul.b64u(self.key.sign(msg, ec.ECDSA(hashes.SHA256())))

    def read(self, body: bytes) -> dict:
        return json.loads(ul.webpush_decrypt(body, self.push_key, self.auth))

    def approve_sig(self, info: dict) -> str:
        return self.sign(ul.approval_message(info["rid"], info["nonce"], info["device"], info["expires"],
                                             self.kid))


def enroll(e, phone=None) -> Phone:
    phone = phone or Phone()
    pid, challenge = e.gw.pair_start()
    msg = ul.pair_message(pid, challenge, phone.spki, phone.push)
    st, info = e.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg),
                                 "name": "Pixel", "push": phone.push,
                                 "attestation": attestation_chain(phone.key, ul.unb64u(challenge))})
    assert st == "ok", st
    assert info["fingerprint"] == ul.fingerprint(phone.spki)
    assert e.gw.pair_confirm(pid) == phone.kid
    return phone


async def request(e, dev=DEV) -> g.Request:
    e.gw.convos.clear()  # a fresh wake-word turn, not a follow-up chain
    r = await e.gw.turn("Unlock", dev)
    assert r == ("Check your phone, or tell me the code.", True), r
    return e.gw.request_for(dev)


async def passkey_unlock(e, client=None):
    req = await request(e)
    url = e.pushes[-1][2]["click"]
    rid = url.rsplit("/", 1)[1]
    assert rid == req.rid
    assert e.gw.begin_unlock(rid)
    state, auth_url = e.gw.oidc_start(f"unlock:{rid}")
    assert "prompt=login" in auth_url and "max_age=0" in auth_url
    flow = e.gw.flows.pop(state)
    await e.gw.verify_login("code", flow, state)
    assert e.gw.complete_unlock(rid)


# ------------------------------------------------------------------ routing
def test_untrusted_goes_to_voice_agent(env):
    async def t():
        r = await env.gw.handle("What's the weather?", DEV)
        assert r == "voice says hi"
        assert env.calls == [("voice", "What's the weather?")]
    run(t())


def test_passkey_unlock_then_infra_then_idle_relock(env):
    async def t():
        await passkey_unlock(env)
        await settle()
        assert env.gw.trusted_device == DEV
        assert "Trusted mode on." in env.announces
        assert await env.gw.handle("deploy som", DEV) == "infra says hi"
        # another device stays untrusted
        assert await env.gw.handle("hello", OTHER) == "voice says hi"
        # activity keeps it on past 10 minutes in total
        for _ in range(3):
            env.clock.t += 9 * 60
            assert await env.gw.handle("status?", DEV) == "infra says hi"
        # 10 minutes idle relock
        env.clock.t += 10 * 60
        env.gw.tick()
        await settle()
        assert env.gw.trusted_device is None
        assert env.announces[-1] == "Trusted mode off."
        assert env.pushes[-1][0] == "Trusted mode off"
        assert await env.gw.handle("status?", DEV) == "voice says hi"
    run(t())


def test_unlock_link_single_use_and_expiry(env):
    async def t():
        await env.gw.handle("unlock", DEV)
        uid = env.pushes[-1][2]["click"].rsplit("/", 1)[1]
        assert env.gw.begin_unlock(uid)
        assert not env.gw.begin_unlock(uid)  # single use
        # "unlock" again while it is open: the same request, no new push
        n = len(env.pushes)
        assert await env.gw.handle("unlock", DEV) == "Check your phone, or tell me the code."
        assert len(env.pushes) == n
        env.clock.t += 91
        assert not env.gw.begin_unlock(uid)  # expired
        # a passkey login begun in time may finish up to 2 min late
        assert env.gw.complete_unlock(uid)
        env.gw.relock("test")
        assert await env.gw.handle("unlock", DEV) == "Check your phone, or tell me the code."
        uid2 = env.pushes[-1][2]["click"].rsplit("/", 1)[1]
        assert uid2 != uid
        env.gw.requests.clear()
        assert await env.gw.handle("unlock", DEV) == "Check your phone, or tell me the code."
        env.gw.requests.clear()
        # rate limit: 3 requests per 10 min
        assert "Too many" in await env.gw.handle("unlock", DEV)
    run(t())


def test_unlock_needs_known_device(env):
    async def t():
        assert await env.gw.handle("unlock", OTHER) == "voice says hi"
        assert not env.pushes
    run(t())


def test_claims_checks(env):
    flow = g.OidcFlow("code", "v", "n", env.clock())
    good = {"nonce": "n", "auth_time": env.clock() - 3, "amr": ["phr"],
            "preferred_username": "dave", "groups": ["voice"]}
    env.gw.check_claims(good, flow)
    for bad in ({"auth_time": env.clock() - 600}, {"preferred_username": "eve"},
                {"groups": []}, {"nonce": "x"}):
        with pytest.raises(PermissionError):
            env.gw.check_claims({**good, **bad}, flow)


def test_tool_relock_free_form(env):
    async def t():
        await passkey_unlock(env)
        r = await env.gw.handle("I'm done with admin stuff", DEV)
        assert r == "Okay, trusted mode is off."  # markdown stripped
        assert env.gw.trusted_device is None
        assert await env.gw.handle("hi", DEV) == "voice says hi"
        assert env.gw.tool_lock("voice") == "Trusted mode was already off."
    run(t())


def test_fallback_phrase_when_infra_unreachable(env):
    async def t():
        await passkey_unlock(env)
        env.down.add("infra")
        assert "not reachable" in await env.gw.handle("deploy", DEV)
        assert env.gw.trusted
        assert await env.gw.handle("Trusted mode off", DEV) == "Trusted mode off."
        assert not env.gw.trusted
    run(t())


# ------------------------------------------------------- one-time code
def test_code_unlocks_and_is_not_forwarded(env):
    async def t():
        req = await request(env)
        assert re.fullmatch(r"\d{6}", req.code)
        spoken = " ".join(ul._EN[int(c)] for c in req.code)
        assert await env.gw.turn(f"the code is {spoken}", DEV) == ("Trusted mode on.", False)
        await settle()
        assert env.gw.trusted_device == DEV
        assert env.calls == []  # nothing of the exchange reached an agent
        assert env.gw.request_for(DEV) is None
        assert "Trusted mode on." not in env.announces  # said in the reply already
    run(t())


def test_code_german_thai_and_digits(env):
    async def t():
        for say in (lambda c: " ".join(ul._DE[int(x)] for x in c),
                    lambda c: c[:3] + " " + c[3:],
                    lambda c: "".join("ศูนย์ หนึ่ง สอง สาม สี่ ห้า หก เจ็ด แปด เก้า".split()[int(x)] for x in c)):
            req = await request(env)
            assert (await env.gw.turn(say(req.code), DEV))[0] == "Trusted mode on."
            env.gw.relock("test")
            env.gw.unlock_times.clear()
    run(t())


# Transcripts of TTS'd codes from the live speech stack on vit (speech-tts
# EN Kokoro / DE Supertonic / TH Wayu -> speech-stt Whisper + Pathumma).
REAL_TRANSCRIPTS = [
    ("407219.", "407219"), ("835501.", "835501"), ("407 219", "407219"),
    ("สี่ศูนย์เจ็ดสองหนึ่งเก้า", "407219"), ("แปดสามห้าห้าศูนย์หนึ่ง", "835501"),
    ("หกหกสองเจ็ดแปดสาม", "662783"),
]


def test_code_real_transcripts():
    for text, code in REAL_TRANSCRIPTS:
        assert ul.parse_code(text) == code, text


def test_sentences_never_use_up_attempts(env):
    async def t():
        req = await request(env)
        for text in ("I want to go for a walk to the shop for one hour or two",
                     "set a timer for 2 minutes and 30 seconds",
                     "ich will um acht drei sachen und eins zwei kaufen"):
            speech, _ = await env.gw.turn(text, DEV)
            assert not speech.startswith("Wrong code"), text
        assert req.code_fails == 0
        # the code inside a sentence: not an attempt, not forwarded
        speech, cont = await env.gw.turn(f"the code is {req.code} I think, really", DEV)
        assert speech == "Please say only the six digits." and cont and req.code_fails == 0
        assert ul.code_attempt("the code is 4 0 7, 2 1 9 please") == ("407219", True)
        assert ul.code_attempt("ok vier null sieben zwei eins neun") == ("407219", True)
        assert ul.code_attempt("รหัส สี่ศูนย์เจ็ดสองหนึ่งเก้า ครับ") == ("407219", True)
    run(t())


def test_code_wrong_three_times_kills_request(env):
    async def t():
        req = await request(env)
        wrong = f"{(int(req.code) + 1) % 10 ** 6:06d}"
        assert await env.gw.turn(wrong, DEV) == ("Wrong code. Try again.", True)
        assert await env.gw.turn(wrong, DEV) == ("Wrong code. Try again.", True)
        assert (await env.gw.turn(wrong, DEV))[0] == "Wrong code. The request is cancelled."
        assert env.gw.request_for(DEV) is None
        # the right code after the request died: an ordinary turn
        assert await env.gw.handle(req.code, DEV) == "voice says hi"
        assert not env.gw.trusted
        await settle()
        assert any("wrong codes" in t_ for t_, _, _ in env.pushes)
    run(t())


def test_code_lockout_across_requests_until_strong_unlock(env):
    async def t():
        for _ in range(2):
            req = await request(env)
            wrong = f"{(int(req.code) + 1) % 10 ** 6:06d}"
            for _ in range(3):
                await env.gw.turn(wrong, DEV)
            env.gw.unlock_times.clear()
        assert env.gw.code_locked
        # persisted: a restarted gateway keeps the lock
        assert json.loads(env.gw.state_path.read_text())["codeStrikes"] == 6
        req = await request(env)
        assert env.gw.pending_view()["requests"] == []
        speech, _ = await env.gw.turn(req.code, DEV)
        assert "locked" in speech and not env.gw.trusted
        # the phone (a strong factor) clears it
        info = env.gw.request_info(req.rid)
        phone = enroll(env)
        assert env.gw.approve(req.rid, phone.kid, phone.approve_sig(info)) == "ok"
        assert not env.gw.code_locked
        env.gw.relock("test")
        env.gw.unlock_times.clear()
        req = await request(env)
        assert (await env.gw.turn(req.code, DEV))[0] == "Trusted mode on."
    run(t())


def test_code_misheard_length_is_no_attempt(env):
    async def t():
        req = await request(env)
        r = await env.gw.turn("four oh seven two", DEV)
        assert r[1] and "six digits" in r[0]
        assert req.code_fails == 0
        assert (await env.gw.turn(req.code, DEV))[0] == "Trusted mode on."
    run(t())


def test_code_expires(env):
    async def t():
        req = await request(env)
        env.clock.t += 61
        assert "expired" in (await env.gw.turn(req.code, DEV))[0]
        assert not env.gw.trusted
    run(t())


def test_code_bound_to_requesting_device(env):
    async def t():
        env.gw.allowed.add(OTHER)
        req = await request(env)
        # not an unlock there, never forwarded to an agent, and it voids
        # the request (so hearing whether it matched is worth nothing)
        assert (await env.gw.handle(req.code, OTHER)).startswith("That code is void")
        assert env.calls == []
        assert not env.gw.trusted
        assert env.gw.request_for(DEV) is None
        assert await env.gw.handle("hello", OTHER) == "voice says hi"
    run(t())


def test_no_code_oracle_and_every_wrong_code_counts(env):
    async def t():
        env.gw.allowed.add(OTHER)
        req = await request(env)
        wrong = f"{(int(req.code) + 1) % 10 ** 6:06d}"
        # the reply to digits inside a sentence never depends on the code
        hit = await env.gw.turn(f"call 1 2 3 {' '.join(req.code)} 4 5 6 please now", DEV)
        miss = await env.gw.turn(f"call 1 2 3 {' '.join(wrong)} 4 5 6 please now", DEV)
        assert hit == miss and req.code_fails == 0 and env.calls == []
        # two wrong codes then cancel, three times: locked all the same
        for i in range(3):
            if i:
                env.gw.unlock_times.clear()
                req = await request(env)
            wrong = f"{(int(req.code) + 1) % 10 ** 6:06d}"
            for _ in range(2):
                last = await env.gw.turn(wrong, DEV)
            if i < 2:
                assert await env.gw.turn("cancel", DEV) == ("Cancelled.", False)
        # the 6th wrong code locks spoken codes and ends that request
        assert last == ("Wrong code. Spoken codes are now locked.", False)
        assert env.gw.state["codeStrikes"] == 6
        assert env.gw.code_locked and env.gw.request_for(DEV) is None
        # a locked gateway pushes no code to the phone (it would not work)
        env.gw.unlock_times.clear()
        req = await request(env)
        assert "code" not in env.gw.push_payload(req, "k")
    run(t())


def test_correct_code_keeps_the_strikes(env):
    async def t():
        req = await request(env)
        wrong = f"{(int(req.code) + 1) % 10 ** 6:06d}"
        for _ in range(2):
            await env.gw.turn(wrong, DEV)
        assert (await env.gw.turn(req.code, DEV))[0] == "Trusted mode on."
        assert env.gw.state["codeStrikes"] == 2  # only a phone/passkey unlock clears them
    run(t())


def test_sophon_bridge_voids_an_open_code(env):
    async def t():
        req = await request(env)
        assert (await env.gw.ask_untrusted(f"the code is {req.code}")).startswith("That code is void")
        assert env.calls == [] and env.gw.request_for(DEV) is None
    run(t())


def test_cancel_by_voice(env):
    async def t():
        await request(env)
        assert await env.gw.turn("cancel", DEV) == ("Cancelled.", False)
        assert env.gw.request_for(DEV) is None
    run(t())


def test_two_requests_two_devices(env):
    async def t():
        env.gw.allowed.add(OTHER)
        a = await request(env, DEV)
        b = await request(env, OTHER)
        assert a.rid != b.rid
        # a's code spoken on OTHER is b's wrong code, not a's unlock
        if a.code != b.code:
            assert (await env.gw.turn(a.code, OTHER))[0].startswith("Wrong code")
        assert (await env.gw.turn(a.code, DEV))[0] == "Trusted mode on."
        assert env.gw.trusted_device == DEV
        assert env.gw.request_for(OTHER) is not None
        assert len(env.gw.pending_view()["requests"]) == 1
    run(t())


def test_codes_are_fresh_and_uniform(env):
    async def t():
        seen = set()
        for _ in range(40):
            env.gw.unlock_times.clear()
            env.gw.requests.clear()
            seen.add((await request(env)).code)
        assert len(seen) >= 38
    run(t())


def test_login_waits_for_the_issuer(env):
    """The issuer answers 502 at first: the login page says so (503, no flow
    started), discovery keeps trying, and the login works once it answers."""
    async def t():
        up, hits = False, 0

        async def well_known(req):
            nonlocal hits
            hits += 1
            if not up:
                return web.Response(status=502, text="{}", content_type="application/json")
            return web.json_response({"authorization_endpoint": "https://id.example/a",
                                      "token_endpoint": "https://id.example/t",
                                      "jwks_uri": "https://id.example/j"})

        app = web.Application()
        app.router.add_get("/.well-known/openid-configuration", well_known)
        async with TestServer(app) as idp, TestClient(TestServer(g.web_app(env.gw))) as c:
            o = env.gw.cfg["oidc"]
            del o["authorizationEndpoint"]
            o["issuer"] = str(idp.make_url("")).rstrip("/")
            task = asyncio.ensure_future(g.discover_until_found(env.gw.cfg, delay=0.01))
            while hits < 40:
                await asyncio.sleep(0.01)
            rid = (await request(env)).rid
            for path in ("/keys", f"/unlock/{rid}"):
                r = await c.get(path, allow_redirects=False)
                assert r.status == 503 and not env.gw.flows
            up = True
            await asyncio.wait_for(task, 10)
            # the unlock link is still good, once
            for path, status in (("/keys", 302), (f"/unlock/{rid}", 302), (f"/unlock/{rid}", 410)):
                r = await c.get(path, allow_redirects=False)
                assert r.status == status, (path, r.status)
                if status == 302:
                    assert r.headers["Location"].startswith("https://id.example/a?")
    run(t())


def test_spoken_digits():
    p = ul.parse_code
    assert p("four zero seven two one nine") == "407219"
    assert p("Vier null sieben zwei eins neun.") == "407219"
    assert p("407 219") == "407219"
    assert p("4-0-7-2-1-9") == "407219"
    assert p("double four seven two one nine") == "447219"
    assert p("สี่ศูนย์เจ็ดสองหนึ่งเก้า") == "407219"
    assert p("รหัส สี่ ศูนย์ เจ็ด สอง หนึ่ง เก้า ครับ") == "407219"
    assert p("๔๐๗๒๑๙") == "407219"
    assert p("oh one two three four five") == "012345"
    assert p("one two three") is None
    assert p("what's the weather") is None


# ------------------------------------------------------------ phone app
def test_phone_approve(env):
    async def t():
        phone = enroll(env)
        req = await request(env)
        await settle()
        ep, body, hdr = env.webpushes[-1]
        assert ep == phone.push["endpoint"] and hdr["Content-Encoding"] == "aes128gcm"
        msg = phone.read(body)
        assert msg["t"] == "req" and msg["code"] == req.code and msg["deviceName"] == "Living room"
        ask = [kw for t_, _, kw in env.pushes if t_ == "Voice unlock"][-1]
        assert ask["actions"][0]["url"] == f"voiceunlock://approve/{req.rid}"
        assert req.code not in json.dumps(env.pushes)  # never through plain ntfy
        assert env.gw.approve(msg["rid"], phone.kid, phone.approve_sig(msg)) == "ok"
        await settle()
        assert env.gw.trusted_device == DEV and "Trusted mode on." in env.announces
        assert phone.read(env.webpushes[-1][1]) == {"t": "done", "rid": req.rid, "reason": "unlocked"}
    run(t())


def test_phone_replay_and_wrong_bindings(env):
    async def t():
        phone = enroll(env)
        req = await request(env)
        info = env.gw.request_info(req.rid)
        good = phone.approve_sig(info)
        # signature over another device / nonce / expiry / key id: refused
        for k, v in (("device", OTHER), ("nonce", "x" * 32), ("expires", info["expires"] + 1)):
            assert env.gw.approve(req.rid, phone.kid, phone.approve_sig({**info, k: v})) == "bad-signature"
        assert env.gw.request_for(DEV) is None  # 3 bad signatures killed it
        req = await request(env)
        assert env.gw.approve(req.rid, phone.kid, good) == "bad-signature"  # old nonce
        info = env.gw.request_info(req.rid)
        sig = phone.approve_sig(info)
        assert env.gw.approve(req.rid, phone.kid, sig) == "ok"
        env.gw.relock("test")
        assert env.gw.approve(req.rid, phone.kid, sig) == "unknown"  # single use
        assert not env.gw.trusted
    run(t())


def test_phone_unenrolled_key_and_expiry(env):
    async def t():
        enroll(env)
        stranger = Phone()
        req = await request(env)
        info = env.gw.request_info(req.rid)
        assert env.gw.approve(req.rid, stranger.kid, stranger.approve_sig(info)) == "bad-key"
        assert env.gw.approve(req.rid, None, "x") == "bad-key"
        phone_sig = None
        env.clock.t += 91
        assert env.gw.approve(req.rid, stranger.kid, phone_sig) == "expired"
        assert not env.gw.trusted
    run(t())


def test_phone_deny(env):
    async def t():
        enroll(env)
        req = await request(env)
        assert env.gw.deny(req.rid)
        await settle()
        assert env.gw.request_for(DEV) is None and "Unlock denied." in env.announces
        assert not env.gw.deny(req.rid)
    run(t())


def _der(tag: int, body: bytes) -> bytes:
    n = len(body)
    ln = bytes([n]) if n < 128 else bytes([0x82, n >> 8, n & 0xFF])
    return bytes([tag]) + ln + body


def _ctx(num: int, inner: bytes) -> bytes:
    """[num] EXPLICIT, high tag number form (KeyMint tags are > 30)."""
    t = [num & 0x7F]
    num >>= 7
    while num:
        t.insert(0, 0x80 | (num & 0x7F))
        num >>= 7
    return _der(0xBF, b"")[:1] + bytes(t) + _der(0, inner)[1:]


def attestation_chain(phone_priv, challenge: bytes, auth_type=2, timeout=None, no_auth=False):
    """A self-made root -> leaf chain whose leaf carries a KeyDescription
    shaped like a KeyMint one (only the fields the gateway reads)."""
    import datetime
    from cryptography import x509
    from cryptography.x509.oid import NameOID
    integer = lambda v: _der(0x02, v.to_bytes(max(1, (v.bit_length() + 8) // 8), "big"))
    enum = lambda v: _der(0x0A, bytes([v]))
    hw = b""
    if no_auth:
        hw += _ctx(503, _der(0x05, b""))
    hw += _ctx(504, integer(auth_type))
    if timeout is not None:
        hw += _ctx(505, integer(timeout))
    hw += _ctx(704, _der(0x30, _der(0x04, b"\x11" * 32) + _der(0x01, b"\xff") + enum(0)))
    kd = _der(0x30, integer(300) + enum(2) + integer(300) + enum(2) + _der(0x04, challenge)
              + _der(0x04, b"") + _der(0x30, b"") + _der(0x30, hw))
    root_key = ec.generate_private_key(ec.SECP256R1())
    name = lambda n: x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, n)])
    now = datetime.datetime(2026, 1, 1)
    def cert(subject, pub, issuer, key, ext=None):
        b = (x509.CertificateBuilder().subject_name(name(subject)).issuer_name(name(issuer))
             .public_key(pub).serial_number(1).not_valid_before(now)
             .not_valid_after(now + datetime.timedelta(days=1)))
        if ext:
            b = b.add_extension(x509.UnrecognizedExtension(ul.ATTESTATION_OID, ext), critical=False)
        return b.sign(key, hashes.SHA256()).public_bytes(serialization.Encoding.DER)
    root = cert("root", root_key.public_key(), "root", root_key)
    leaf = cert("leaf", phone_priv.public_key(), "root", root_key, kd)
    return [ul.b64u(leaf), ul.b64u(root)]


def test_attestation_requires_fingerprint_per_use(env):
    for kw, want in (({}, "ok"), ({"auth_type": 1}, "bad-attestation"),
                     ({"timeout": 30}, "bad-attestation"), ({"no_auth": True}, "bad-attestation")):
        pid, challenge = env.gw.pair_start()
        phone = Phone()
        msg = ul.pair_message(pid, challenge, phone.spki, phone.push)
        chain = attestation_chain(phone.key, ul.unb64u(challenge), **kw)
        status, info = env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg),
                                           "push": phone.push, "attestation": chain})
        assert status == want, (kw, status)
        if want == "ok":
            att = env.gw.pairings[pid].key["attestation"]
            assert att["keymasterSecurityLevel"] == "strongbox" and att["rootTrusted"] is False
            assert att["hardwareEnforced"]["verifiedBootState"] == "verified"


def test_pairing_rules(env):
    phone = Phone()
    pid, challenge = env.gw.pair_start()
    msg = ul.pair_message(pid, challenge, phone.spki, {})
    other = Phone()
    good_att = attestation_chain(phone.key, ul.unb64u(challenge))
    # signed by another key than the one submitted
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": other.sign(msg)})[0] == "bad-signature"
    # a push endpoint on a foreign host
    bad = {**phone.push, "endpoint": "https://evil.example/upAbCdEf123"}
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(ul.pair_message(pid, challenge, phone.spki, bad)),
                               "push": bad, "attestation": good_att})[0] == "bad-push"
    # a push subscription swapped in after signing
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg),
                               "push": phone.push})[0] == "bad-signature"
    # garbage attestation is refused, not ignored
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg),
                               "attestation": ["AAAA"]})[0] == "bad-attestation"
    # no attestation at all: refused
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg)})[0] == "bad-attestation"
    # another pairing's challenge in the attestation: refused
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg),
                               "attestation": attestation_chain(phone.key, b"x" * 32)})[0] == "bad-attestation"
    # another key's attestation: refused
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg),
                               "attestation": attestation_chain(other.key, ul.unb64u(challenge))})[0] == "bad-attestation"
    att = attestation_chain(phone.key, ul.unb64u(challenge))
    assert env.gw.pair_submit({"pid": pid, "spki": phone.spki, "sig": phone.sign(msg), "attestation": att})[0] == "ok"
    assert env.gw.pair_submit({"pid": pid, "spki": other.spki, "sig": "x"})[0] == "unknown"  # once
    assert env.gw.keys == {}  # nothing enrolled before the passkey confirmation
    assert env.gw.pair_confirm(pid) == phone.kid
    assert env.gw.pair_confirm(pid) is None
    for _ in range(4):
        assert env.gw.pair_start() is not None
    assert env.gw.pair_start() is None  # 5 per hour
    st = json.loads((env.tmp / "state.json").read_text())
    assert list(st["keys"]) == [phone.kid]
    assert oct((env.tmp / "state.json").stat().st_mode & 0o777) == "0o600"


def test_endpoint_update_signed(env):
    phone = enroll(env)
    new = {**phone.push, "endpoint": "https://ntfy.example/upNewEndpoint99?up=1"}
    ts = int(env.clock())
    msg = ul.endpoint_message(phone.kid, new, ts)
    assert env.gw.update_endpoint({"kid": phone.kid, "push": new, "ts": ts, "sig": Phone().sign(msg)}) == "bad-signature"
    assert env.gw.update_endpoint({"kid": phone.kid, "push": new, "ts": ts - 400, "sig": phone.sign(msg)}) == "invalid"
    assert env.gw.update_endpoint({"kid": phone.kid, "push": new, "ts": ts, "sig": phone.sign(msg)}) == "ok"
    assert env.gw.keys[phone.kid]["push"]["endpoint"] == new["endpoint"]


def test_old_voice_code_state_migrates(env, tmp_path):
    (tmp_path / "state.json").write_text(json.dumps({"code": "123456", "uses": 2, "fails": 1, "source": "seed"}))
    gw2 = g.Gateway(env.cfg, clock=env.clock, agent_call=env.gw.agent_call,
                    notify=env.gw.notify, announce=env.gw.announce)
    assert gw2.state == {"version": 2, "keys": {}, "codeStrikes": 0}
    assert "123456" not in (tmp_path / "state.json").read_text()


def test_keys_survive_restart(env):
    phone = enroll(env)
    gw2 = g.Gateway(env.cfg, clock=env.clock, agent_call=env.gw.agent_call,
                    notify=env.gw.notify, announce=env.gw.announce)
    assert phone.kid in gw2.keys


def test_webpush_roundtrip():
    phone = Phone()
    body = ul.webpush_encrypt(b'{"a":1}', phone.push["p256dh"], phone.auth)
    assert phone.read(body) == {"a": 1}


def test_desk_view(env):
    async def t():
        assert env.gw.pending_view()["requests"] == []
        req = await request(env)
        v = env.gw.pending_view()
        assert v["requests"] == [{"device": "Living room", "code": req.code,
                                  "codeExpires": int(req.code_expires), "remaining": 60}]
        env.clock.t += 61
        assert env.gw.pending_view()["requests"] == []
    run(t())


# ------------------------------------------------------------------- HTTP
def test_http_surfaces(env, tmp_path):
    secret = tmp_path / "ha"
    secret.write_text("s3cret")

    async def t():
        ha = TestClient(TestServer(g.ha_app(env.gw, lambda: "s3cret")))
        web_ = TestClient(TestServer(g.web_app(env.gw)))
        mcp = TestClient(TestServer(g.mcp_app(env.gw, lambda: {"infra": "tok-i", "voice": "tok-v"})))
        for c in (ha, web_, mcp):
            await c.start_server()
        try:
            r = await ha.post("/v1/converse", json={"text": "hi", "device_id": DEV})
            assert r.status == 401
            r = await ha.post("/v1/converse", json={"text": "hi", "device_id": DEV},
                              headers={"Authorization": "Bearer s3cret"})
            assert (await r.json())["speech"] == "voice says hi"
            # the unlock page redirects to the IdP with prompt=login
            await env.gw.handle("unlock", DEV)
            path = "/unlock/" + env.pushes[-1][2]["click"].rsplit("/", 1)[1]
            r = await web_.get(path, allow_redirects=False)
            assert r.status == 302 and "prompt=login" in r.headers["Location"]
            r = await web_.get(path, allow_redirects=False)
            assert r.status == 410
            # MCP
            r = await mcp.post("/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
            assert r.status == 401
            h = {"Authorization": "Bearer tok-v"}
            r = await mcp.post("/mcp", json={"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                             "params": {"protocolVersion": "2025-06-18"}}, headers=h)
            assert (await r.json())["result"]["serverInfo"]["name"] == "voice-gateway"
            r = await mcp.post("/mcp", json={"jsonrpc": "2.0", "method": "notifications/initialized"}, headers=h)
            assert r.status == 202
            r = await mcp.post("/mcp", json={"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, headers=h)
            tools = (await r.json())["result"]["tools"]
            assert [x["name"] for x in tools] == ["voice_trusted_mode_off"]
            env.gw.enter_trusted(DEV, "test")
            r = await mcp.post("/mcp", json={"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                             "params": {"name": "voice_trusted_mode_off", "arguments": {}}},
                               headers=h)
            assert "off now" in (await r.json())["result"]["content"][0]["text"]
            assert not env.gw.trusted
        finally:
            for c in (ha, web_, mcp):
                await c.close()
    run(t())



def test_session_rotates_after_idle(env):
    gw = env.gw
    gw.cfg["agents"] = {"voice": {"session": "voice"}}
    a = gw.session_id("voice")
    env.clock.t += 60
    assert gw.session_id("voice") == a          # follow-up keeps context
    env.clock.t += 11 * 60
    b = gw.session_id("voice")
    assert b != a and b.startswith("voice-")    # new conversation after 10 min silence



def test_reply_language():
    assert g.reply_language("What time is it?") == "English"
    assert g.reply_language("Turn on the aircon in the living room.") == "English"
    assert g.reply_language("Wie spät ist es?") == "German"
    assert g.reply_language("Schalt die Klimaanlage an.") == "German"
    assert g.reply_language("ปิดแอร์") == "Thai"
    assert g.with_language("What time is it?").endswith("(Dave spoke English. Reply in English only.)")


# --------------------------------------------------- follow-up listening
def scripted(env, replies):
    """Agent replies from a list (the last one repeats)."""
    async def agent(name, text):
        env.calls.append((name, text))
        return replies.pop(0) if len(replies) > 1 else replies[0]
    env.gw.agent_call = agent


def test_marker_continues_and_is_stripped(env):
    async def t():
        scripted(env, ["Which room, living room or bedroom? [listen]", "Done."])
        assert await env.gw.turn("Turn on the light", DEV) == ("Which room, living room or bedroom?", True)
        env.clock.t += 5
        assert await env.gw.turn("The living room.", DEV) == ("Done.", False)
    run(t())


def test_bare_question_mark_does_not_continue(env):
    async def t():
        scripted(env, ["It is sunny. Anything else?"])
        assert await env.gw.turn("Weather?", DEV) == ("It is sunny. Anything else?", False)
    run(t())


def test_http_returns_continue_flag(env):
    async def t():
        scripted(env, ["Should I? [listen]"])
        ha = TestClient(TestServer(g.ha_app(env.gw, lambda: "s")))
        await ha.start_server()
        try:
            r = await ha.post("/v1/converse", json={"text": "do it", "device_id": DEV},
                              headers={"Authorization": "Bearer s"})
            assert await r.json() == {"speech": "Should I?", "continue_conversation": True}
        finally:
            await ha.close()
    run(t())


def test_conversation_mode_on_off(env):
    async def t():
        scripted(env, ["Sure."])
        assert await env.gw.turn("Let's talk.", DEV) == ("Okay, I'm listening.", True)
        assert env.calls == []
        for q in ("How are you?", "Tell me more."):
            env.clock.t += 8
            assert await env.gw.turn(q, DEV) == ("Sure.", True)
        env.clock.t += 8
        assert await env.gw.turn("That's all.", DEV) == ("Okay.", False)
        env.clock.t += 8
        assert await env.gw.turn("Weather?", DEV) == ("Sure.", False)
        assert await env.gw.turn("Lass uns reden.", DEV) == ("Okay, ich höre zu.", True)
        env.clock.t += 5
        assert await env.gw.turn("Das war's.", DEV) == ("Alles klar.", False)
        assert len(env.calls) == 3
    run(t())


def test_conversation_mode_other_phrases_and_idle(env):
    async def t():
        scripted(env, ["Sure."])
        assert (await env.gw.turn("Lass uns quatschen", DEV))[1]
        env.clock.t += 5
        assert (await env.gw.turn("Ende", DEV)) == ("Alles klar.", False)
        assert (await env.gw.turn("conversation mode", DEV))[1]
        # 5 min without speech: the reopened mic gave nothing, mode is over
        env.clock.t += 301
        assert await env.gw.turn("hello", DEV) == ("Sure.", False)
        # a stop word outside any follow-up is a normal request
        assert await env.gw.turn("stop", DEV) == ("Sure.", False)
        # "conversation mode off" is not "on"
        assert await env.gw.turn("conversation mode off", DEV) == ("Sure.", False)
    run(t())


def test_filler_or_empty_followup_ends_chain(env):
    async def t():
        scripted(env, ["Which one? [listen]"])
        for chatter in ("you", "Oh.", "All that.", ""):
            env.calls.clear()
            assert (await env.gw.turn("Turn on the light", DEV))[1]
            env.clock.t += 5
            assert await env.gw.turn(chatter, DEV) == ("", False)
            assert len(env.calls) == 1  # chatter never reached the agent
        # a short confirmation is an answer, not filler
        assert (await env.gw.turn("Turn on the light", DEV))[1]
        env.clock.t += 5
        assert (await env.gw.turn("Okay.", DEV))[0] == "Which one?"
        env.clock.t += 5
        assert (await env.gw.turn("Ja", DEV))[0] == "Which one?"
        env.clock.t += 120
        # in conversation mode too
        assert (await env.gw.turn("let's talk", DEV))[1]
        env.clock.t += 5
        assert await env.gw.turn("you", DEV) == ("", False)
        env.clock.t += 5
        assert await env.gw.turn("Hi", DEV) == ("Which one?", True)  # wake-word turn, mode off
    run(t())


def test_silence_after_reopen_ends_chain(env):
    async def t():
        scripted(env, ["Sure."])
        assert (await env.gw.turn("let's talk", DEV))[1]
        env.clock.t += 60  # no answer on the reopened mic (HA never calls us)
        assert await env.gw.turn("What time is it", DEV) == ("Sure.", False)
    run(t())


def test_followup_cap(env):
    async def t():
        scripted(env, ["Really? [listen]"])
        conts = []
        for _ in range(12):
            conts.append((await env.gw.turn("yes, go on please", DEV))[1])
            env.clock.t += 5
        assert conts[:10] == [True] * 10 and conts[10] is False
        # a fresh wake-word turn starts a new chain
        env.clock.t += 120
        assert (await env.gw.turn("one more thing please", DEV))[1]
    run(t())


def test_followups_per_device(env):
    async def t():
        scripted(env, ["Sure."])
        assert (await env.gw.turn("let's talk", DEV))[1]
        assert await env.gw.turn("hello there", OTHER) == ("Sure.", False)
        assert await env.gw.turn("hello there", DEV) == ("Sure.", True)
    run(t())


def test_late_reply_strips_marker(env):
    async def t():
        async def slow(name, text):
            await asyncio.sleep(0.05)
            return "Finished. Shall I deploy? [listen]"
        env.gw.agent_call = slow
        env.gw.cfg["replyTimeout"] = 0.01
        r = await env.gw.turn("build it", DEV)
        assert r[1] is False and "still working" in r[0]
        await asyncio.sleep(0.1)
        await settle()
        assert env.announces == ["Finished. Shall I deploy?"]
    run(t())


def test_late_reply_on_the_ask_path_is_pushed_not_announced(env):
    """/v1/ask (the Sophon bridge, the Voice PE off HA's pipeline): a late
    reply goes to Dave's phone, never to HA's satellite."""
    async def t():
        async def slow(name, text):
            await asyncio.sleep(0.05)
            return "The backup finished."
        env.gw.agent_call = slow
        env.gw.cfg["replyTimeout"] = 0.01
        r = await env.gw.ask_untrusted("how is the backup doing")
        assert "your phone" in r
        await asyncio.sleep(0.1)
        await settle()
        assert env.announces == []
        assert [(t, m) for t, m, _ in env.pushes] == [("Voice: late answer", "The backup finished.")]
    run(t())


def test_time_injection(env, monkeypatch):
    monkeypatch.setenv("TZ", "<+07>-7")  # POSIX form: no tzdata in the build sandbox
    import time as _t
    _t.tzset()
    try:
        env.clock.t = 1794575340.0  # 2026-11-13 13:09 UTC
        assert g.time_line(env.clock()) == "Current time: Fri 2026-11-13 20:09 (+07)"
        c = env.gw.user_content("What time is it?")
        assert c.startswith("What time is it?\n\n(Dave spoke English.")
        assert c.endswith("(Current time: Fri 2026-11-13 20:09 (+07))")
        assert "use it, never guess" in " ".join(g.SPOKEN_PREFIX.split())
    finally:
        monkeypatch.delenv("TZ")
        _t.tzset()


def test_http_phone_and_desk(env):
    async def t():
        web_ = TestClient(TestServer(g.web_app(env.gw)))
        desk = TestClient(TestServer(g.desk_app(env.gw, lambda: "desk-s")))
        for c in (web_, desk):
            await c.start_server()
        try:
            # pairing over the API, confirmed only after the passkey page
            r = await web_.post("/api/pair/start")
            d = await r.json()
            phone = Phone()
            msg = ul.pair_message(d["pid"], d["challenge"], phone.spki, phone.push)
            r = await web_.post("/api/pair/submit", json={
                "pid": d["pid"], "spki": phone.spki, "sig": phone.sign(msg), "push": phone.push,
                "attestation": attestation_chain(phone.key, ul.unb64u(d["challenge"]))})
            sub = await r.json()
            assert sub["status"] == "ok" and sub["url"].endswith("/pair/" + d["pid"])
            assert (await (await web_.get("/api/pair/" + d["pid"])).json())["status"] == "submitted"
            r = await web_.get("/pair/" + d["pid"], allow_redirects=False)
            assert r.status == 302 and "prompt=login" in r.headers["Location"]
            state = r.headers["Location"].split("state=")[1].split("&")[0]
            web_.session.cookie_jar.update_cookies({"__Host-vg_state": state})
            r = await web_.get(f"/callback?state={state}&code=c")
            page_ = await r.text()
            assert ul.fingerprint(phone.spki) in page_
            token = re.search(r'name=t value="([^"]+)"', page_).group(1)
            r = await web_.post("/pair/confirm", data={"t": token})
            assert "Phone paired" in await r.text()
            assert (await (await web_.get("/api/pair/" + d["pid"])).json())["status"] == "enrolled"
            assert phone.kid in env.gw.keys
            # desk: unauthorized, then the long-poll wakes on the request
            assert (await desk.get("/v1/pending")).status == 401
            h = {"Authorization": "Bearer desk-s"}
            v = await (await desk.get("/v1/pending", headers=h)).json()
            assert v["requests"] == []
            waiter = asyncio.ensure_future(desk.get(f"/v1/pending?since={v['generation']}&wait=5", headers=h))
            await asyncio.sleep(0.05)
            assert not waiter.done()
            req = await request(env)
            v = await (await waiter).json()
            assert v["requests"][0]["code"] == req.code
            # approve over HTTP
            info = await (await web_.get("/api/request/" + req.rid)).json()
            r = await web_.post("/api/approve", json={"rid": req.rid, "kid": phone.kid, "sig": "AAAA"})
            assert r.status == 403
            r = await web_.post("/api/approve", json={"rid": req.rid, "kid": phone.kid,
                                                      "sig": phone.approve_sig(info)})
            assert (await r.json())["status"] == "ok" and env.gw.trusted
            assert (await web_.get("/api/request/" + req.rid)).status == 404
            r = await web_.post("/api/approve", data=b"not json")
            assert r.status == 410
        finally:
            for c in (web_, desk):
                await c.close()
    run(t())


def test_push_endpoint_validation(env):
    phone = Phone()
    good = phone.push
    assert env.gw.valid_push(good) is not None
    for ep in ("http://ntfy.example/upAbCdEf123456?up=1",
               "https://evil.example/upAbCdEf123456?up=1",
               "https://u:p@ntfy.example/upAbCdEf123456?up=1",
               "https://ntfy.example:8443/upAbCdEf123456?up=1",
               "https://ntfy.example/up/../admin?up=1",
               "https://ntfy.example/upAbCdEf123456",
               "https://ntfy.example/upAbCdEf123456?up=1#x",
               "https://ntfy.example.evil.example/upAbCdEf123456?up=1"):
        assert env.gw.valid_push({**good, "endpoint": ep}) is None, ep
    assert env.gw.valid_push({**good, "auth": ul.b64u(b"short")}) is None


def test_nothing_secret_in_the_logs(env, caplog):
    import logging
    caplog.set_level(logging.DEBUG)

    async def t():
        phone = enroll(env)
        req = await request(env)
        wrong = f"{(int(req.code) + 1) % 10 ** 6:06d}"
        await env.gw.turn(wrong, DEV)
        info = env.gw.request_info(req.rid)
        sig = phone.approve_sig(info)
        env.gw.approve(req.rid, phone.kid, "AAAA")
        assert env.gw.approve(req.rid, phone.kid, sig) == "ok"
        return req, sig, wrong
    req, sig, wrong = run(t())
    text = caplog.text
    for secret in (req.code, wrong, req.nonce, req.rid, sig):
        assert secret not in text, secret


def test_removed_key_cannot_approve_an_open_request(env):
    async def t():
        phone = enroll(env)
        req = await request(env)
        info = env.gw.request_info(req.rid)
        assert env.gw.remove_key(phone.kid)
        assert env.gw.approve(req.rid, phone.kid, phone.approve_sig(info)) == "bad-key"
        assert not env.gw.trusted
    run(t())


def test_phone_still_approves_after_the_code_expired(env):
    async def t():
        phone = enroll(env)
        req = await request(env)
        env.clock.t += env.gw.code_ttl + 1
        assert (await env.gw.turn(req.code, DEV))[0].startswith("That code has expired")
        # the request is gone with its code: a fresh one, phone after code expiry
        env.gw.unlock_times.clear()
        req = await request(env)
        env.clock.t += env.gw.code_ttl + 1
        assert env.gw.pending_view()["requests"] == []
        info = env.gw.request_info(req.rid)
        assert env.gw.approve(req.rid, phone.kid, phone.approve_sig(info)) == "ok"
    run(t())
