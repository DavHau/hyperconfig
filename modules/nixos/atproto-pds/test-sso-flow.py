"""Drive the atproto OAuth sign-in an app like Agave starts, as browsers
would (the PDS frontend's own API calls, each browser with its own
cookies), without any password: PAR as a loopback client, the PDS's login
page, /oauth/sso/initiate with the provider the login page lists, the IdP,
the PDS's SSO callback, consent, the code at the app's redirect URI, and
the DPoP-bound token exchange.

    test-sso-flow.py <pds url> <pds hostname> [mode] [args]

Modes:
  login (default)  one browser all the way. Prints `LOGIN <did>` (signed
                   in, token's sub), `REGISTER <token>` (the PDS sent the IdP
                   identity to its sign-up page) or `REFUSED <where>`.
  cross-callback   login CSRF: the attacker's browser makes the request and
                   starts SSO, the victim's browser (own cookies, signed in
                   at the IdP) follows the IdP link to the callback; then
                   the attacker polls consent and replays the callback.
                   Prints `ATTACK-REFUSED` or `ATTACK-TOKENS <did>`.
  cross-consent    one browser signs in through SSO, another one holding
                   only the request_uri approves consent. Prints
                   `CONSENT-REFUSED` or `ATTACK-TOKENS <did>`.
  register <token> <handle>   SSO sign-up without an invite code; prints
                   the HTTP status and error.
  password <user> <password> <state file>   OAuth sign-in with a password
                   (no SSO); saves tokens and the DPoP key to the file.
                   Then twice more in the same browser: the remembered
                   account picked (`SAVED-LOGIN <did>`), and the password
                   with consent remembered (`DIRECT-LOGIN <did>`).
  refresh <state file>   refresh_token grant with the saved key; prints
                   `REFRESHED <sub>` or `REFRESH-FAILED <status>`.
  signup-refused   finish a sign-up for a request that is none; prints
                   `SIGNUP-REFUSED <status> <request_uri>`.
  no-cookie-callback   PAR + initiate, then call the callback with the
                   IdP's `state` but without the browser's cookie (what
                   a link opened elsewhere sends); prints the redirect.
"""
import base64
import hashlib
import json
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from jwt.algorithms import ECAlgorithm

base, host = sys.argv[1], sys.argv[2]
mode = sys.argv[3] if len(sys.argv) > 3 else "login"
args = sys.argv[4:]
public = f"https://{host}"
app_redirect = "http://127.0.0.1:9/cb"
client_id = "http://localhost/?" + urllib.parse.urlencode(
    {"redirect_uri": app_redirect, "scope": "atproto"})


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


opener = urllib.request.build_opener(NoRedirect)


def local(url):
    """A URL on the PDS's public name -> the local nginx with Host kept."""
    if url.startswith(public):
        url = base + url[len(public):]
    elif url.startswith("/"):
        url = base + url
    return url


class Browser:
    """Cookies of the PDS's host only (the test runs on plain http, so a
    cookie jar would drop the Secure ones; Path is ignored: all PDS paths
    here are below /oauth or the cookie is Path=/). Real-browser cookie
    rules (Secure, __Host-, SameSite on the IdP's redirect) are not
    exercised here: the post-deploy check reads the live Set-Cookie."""

    def __init__(self, name):
        self.name = name
        self.cookies = {}

    def req(self, method, url, body=None, ctype=None, headers=None):
        url = local(url)
        h = dict(headers or {})
        ours = url.startswith(base)
        if ours:
            h["Host"] = host
            if self.cookies:
                h["Cookie"] = "; ".join(f"{k}={v}" for k, v in self.cookies.items())
        data = None
        if body is not None:
            if ctype == "json":
                data, h["Content-Type"] = json.dumps(body).encode(), "application/json"
            else:
                data = urllib.parse.urlencode(body).encode()
                h["Content-Type"] = "application/x-www-form-urlencoded"
        r = urllib.request.Request(url, data=data, headers=h, method=method)
        try:
            resp = opener.open(r, timeout=30)
        except urllib.error.HTTPError as e:
            resp = e
        raw = resp.read()
        if ours:
            for c in resp.headers.get_all("Set-Cookie") or []:
                kv, *attrs = [p.strip() for p in c.split(";")]
                k, _, v = kv.partition("=")
                gone = v == "" or any(a.lower() == "max-age=0" for a in attrs)
                if gone:
                    self.cookies.pop(k, None)
                else:
                    self.cookies[k] = v
        return resp.status, resp.headers, raw


def must(cond, what):
    if not cond:
        sys.exit(f"FAIL: {what}")


def par(b):
    verifier = secrets.token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state = secrets.token_urlsafe(8)
    s, _, raw = b.req("POST", "/oauth/par", {
        "response_type": "code", "client_id": client_id, "redirect_uri": app_redirect,
        "scope": "atproto", "state": state, "code_challenge": challenge,
        "code_challenge_method": "S256"})
    must(s == 201, f"PAR {s} {raw[:300]}")
    return json.loads(raw)["request_uri"], verifier, state


def login_page(b, request_uri):
    # The login page the app sends the browser to (the frontend; its SSO
    # buttons come from /oauth/sso/providers). /oauth/authorize itself
    # first runs a cookie round trip, which is the browser's business.
    s, _, raw = b.req("GET", "/app/oauth/login?" + urllib.parse.urlencode({"request_uri": request_uri}))
    must(s == 200 and b"<html" in raw.lower(), f"login page {s} {raw[:200]}")
    s, _, raw = b.req("GET", "/oauth/sso/providers")
    providers = json.loads(raw)["providers"]
    print("providers:", providers)
    must([p["provider"] for p in providers] == ["oidc"], "login page lists exactly the OIDC provider")


def initiate(b, request_uri):
    # tranquil allows 10 initiates a minute per address; the test makes more
    for _ in range(90):
        s, _, raw = b.req("POST", "/oauth/sso/initiate",
                          {"provider": "oidc", "request_uri": request_uri, "action": "login"}, ctype="json")
        if s != 429:
            break
        time.sleep(1)
    must(s == 200, f"initiate {s} {raw[:300]}")
    return json.loads(raw)["redirect_url"]


def idp(b, idp_url):
    s, h, raw = b.req("GET", idp_url)
    must(s == 302, f"IdP {s} {raw[:200]}")
    callback = h["Location"]
    must(callback.startswith(f"{public}/oauth/sso/callback?"), f"IdP redirect {callback}")
    return callback


def callback(b, url):
    s, h, raw = b.req("GET", url)
    must(s in (302, 303, 307), f"callback {s} {raw[:200]}")
    nxt = h["Location"]
    print(f"{b.name}: callback ->", nxt)
    return nxt


def consent(b, request_uri, remember=False):
    s, _, raw = b.req("POST", "/oauth/authorize/consent",
                      {"request_uri": request_uri, "approved_scopes": ["atproto"], "remember": remember},
                      ctype="json")
    print(f"{b.name}: consent {s} {raw[:200]!r}")
    return s, raw


def dpop(key, htu):
    pub = json.loads(ECAlgorithm.to_jwk(key.public_key()))
    return jwt.encode(
        {"jti": secrets.token_urlsafe(12), "htm": "POST", "htu": htu, "iat": int(time.time())},
        key, algorithm="ES256", headers={"typ": "dpop+jwt", "jwk": pub})


def finish(b, consent_raw, verifier, state, key=None):
    """From consent's answer to the tokens (the app's part)."""
    s, h, raw = b.req("GET", json.loads(consent_raw)["redirect_uri"])
    must(s in (302, 303), f"authorize/redirect {s} {raw[:200]}")
    back = urllib.parse.urlparse(h["Location"])
    must(f"{back.scheme}://{back.netloc}{back.path}" == app_redirect, f"back to the app: {h['Location']}")
    q = dict(urllib.parse.parse_qsl(back.query))
    must(q.get("state") == state and q.get("code"), f"code and state: {q}")
    key = key or ec.generate_private_key(ec.SECP256R1())
    s, _, raw = b.req("POST", "/oauth/token", {
        "grant_type": "authorization_code", "code": q["code"], "redirect_uri": app_redirect,
        "code_verifier": verifier, "client_id": client_id},
        headers={"DPoP": dpop(key, f"{public}/oauth/token")})
    must(s == 200, f"token {s} {raw[:300]}")
    tokens = json.loads(raw)
    # the way back works until the code is used
    s, h, _ = b.req("GET", json.loads(consent_raw)["redirect_uri"])
    must(s == 303 and h["Location"].startswith("/app/oauth/error?"), f"used code: {s} {h.get('Location')}")
    return tokens, key


def login():
    b = Browser("browser")
    request_uri, verifier, state = par(b)
    login_page(b, request_uri)
    nxt = callback(b, idp(b, initiate(b, request_uri)))
    if nxt.startswith("/app/oauth/sso-register"):
        token = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(nxt).query))["token"]
        print(f"REGISTER {token}")
        return
    if not nxt.startswith("/app/oauth/consent?"):
        print(f"REFUSED callback {nxt}")
        return
    s, raw = consent(b, request_uri)
    if s != 200:
        print(f"REFUSED consent {s}")
        return
    tok, _ = finish(b, raw, verifier, state)
    print(f"LOGIN {tok['sub']}")


def cross_callback():
    attacker, victim = Browser("attacker"), Browser("victim")
    request_uri, verifier, state = par(attacker)
    idp_url = initiate(attacker, request_uri)
    must(any(k.endswith("oauth_sso_binding") for k in attacker.cookies),
         f"initiate set no binding cookie: {attacker.cookies}")
    # The victim opens the link; their IdP session answers at once.
    cb = idp(victim, idp_url)
    nxt = callback(victim, cb)
    refused = not nxt.startswith("/app/oauth/consent?")
    # The attacker tries to collect: consent with the request_uri, then
    # the victim's callback URL (code + state) replayed with the
    # attacker's own binding cookie.
    s, raw = consent(attacker, request_uri)
    if s == 200:
        tok, _ = finish(attacker, raw, verifier, state)
        print(f"ATTACK-TOKENS {tok['sub']}")
        return
    nxt2 = callback(attacker, cb)
    if nxt2.startswith("/app/oauth/consent?"):
        s, raw = consent(attacker, request_uri)
        if s == 200:
            tok, _ = finish(attacker, raw, verifier, state)
            print(f"ATTACK-TOKENS {tok['sub']}")
            return
    must(refused, "the victim's callback was accepted (consent refused only later)")
    must("another browser" in urllib.parse.unquote(nxt), f"refused for another reason: {nxt}")
    print("ATTACK-REFUSED")


def cross_consent():
    signer, other = Browser("signer"), Browser("other")
    request_uri, verifier, state = par(signer)
    nxt = callback(signer, idp(signer, initiate(signer, request_uri)))
    must(nxt.startswith("/app/oauth/consent?"), f"signer's own sign-in: {nxt}")
    must("oauth_device_id" in signer.cookies, f"SSO sign-in set no device cookie: {signer.cookies}")
    s, raw = consent(other, request_uri)
    if s == 200:
        tok, _ = finish(other, raw, verifier, state)
        print(f"ATTACK-TOKENS {tok['sub']}")
        return
    print("CONSENT-REFUSED")
    # the signer itself still can
    s, raw = consent(signer, request_uri)
    must(s == 200, f"signer's consent {s} {raw[:200]}")
    tok, _ = finish(signer, raw, verifier, state)
    print(f"SIGNER-LOGIN {tok['sub']}")


def register(token, handle):
    b = Browser("browser")
    s, _, raw = b.req("POST", "/oauth/sso/complete-registration",
                      {"token": token, "handle": handle, "email": "eve@example.com"}, ctype="json")
    print(f"REGISTER-STATUS {s} {raw[:300].decode(errors='replace')}")


def password_page(b, request_uri, user, pw):
    s, _, raw = b.req("POST", "/oauth/authorize",
                      {"request_uri": request_uri, "username": user, "password": pw,
                       "remember_device": True},
                      ctype="json", headers={"Accept": "application/json"})
    must(s == 200, f"authorize {s} {raw[:300]}")
    return raw, json.loads(raw)["redirect_uri"]


def password(user, pw, path):
    b = Browser("browser")
    request_uri, verifier, state = par(b)
    raw, nxt = password_page(b, request_uri, user, pw)
    if "/app/oauth/consent" in nxt:
        s, raw = consent(b, request_uri)
        must(s == 200, f"consent {s} {raw[:200]}")
    else:
        raw = json.dumps({"redirect_uri": nxt}).encode()
    tok, key = finish(b, raw, verifier, state)
    pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                            serialization.NoEncryption()).decode()
    with open(path, "w") as f:
        json.dump({"tok": tok, "key": pem}, f)
    print(f"LOGIN {tok['sub']}")

    request_uri, verifier, state = par(b)
    s, _, raw = b.req("POST", "/oauth/authorize/select", {"request_uri": request_uri, "did": tok["sub"]}, ctype="json")
    must(s == 200 and "/app/oauth/consent" in json.loads(raw).get("redirect_uri", ""), f"select {s} {raw[:300]}")
    s, raw = consent(b, request_uri, remember=True)
    must(s == 200, f"consent {s} {raw[:200]}")
    print(f"SAVED-LOGIN {finish(b, raw, verifier, state)[0]['sub']}")

    request_uri, verifier, state = par(b)
    raw, nxt = password_page(b, request_uri, user, pw)
    must("/oauth/authorize/redirect?" in nxt, f"consent asked again: {nxt}")
    print(f"DIRECT-LOGIN {finish(b, raw, verifier, state)[0]['sub']}")


def refresh(path):
    st = json.load(open(path))
    key = serialization.load_pem_private_key(st["key"].encode(), None)
    b = Browser("app")
    s, _, raw = b.req("POST", "/oauth/token", {
        "grant_type": "refresh_token", "refresh_token": st["tok"]["refresh_token"],
        "client_id": client_id}, headers={"DPoP": dpop(key, f"{public}/oauth/token")})
    if s != 200:
        print(f"REFRESH-FAILED {s} {raw[:300]!r}")
        return
    tok = json.loads(raw)
    st["tok"] = tok
    with open(path, "w") as f:
        json.dump(st, f)
    print(f"REFRESHED {tok['sub']}")


def signup_refused():
    b = Browser("browser")
    request_uri, _, _ = par(b)
    s, _, _ = b.req("POST", "/oauth/register/complete",
                    {"request_uri": request_uri, "did": "did:web:dave.davhau.com", "app_password": "x"}, ctype="json")
    print(f"SIGNUP-REFUSED {s} {request_uri}")


def no_cookie_callback():
    b = Browser("browser")
    request_uri, _, _ = par(b)
    idp_url = initiate(b, request_uri)
    q = dict(urllib.parse.parse_qsl(urllib.parse.urlparse(idp_url).query))
    nxt = callback(Browser("elsewhere"), f"{public}/oauth/sso/callback?" + urllib.parse.urlencode(
        {"code": "x", "state": q["state"]}))
    print("NO-COOKIE ->", nxt)


{
    "login": login,
    "cross-callback": cross_callback,
    "cross-consent": cross_consent,
    "register": lambda: register(*args),
    "password": lambda: password(*args),
    "refresh": lambda: refresh(*args),
    "signup-refused": signup_refused,
    "no-cookie-callback": no_cookie_callback,
}[mode]()
