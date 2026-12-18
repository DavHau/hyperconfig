"""Drive the atproto OAuth sign-in an app like Agave starts, through the
PDS's SSO button, as the browser would (the frontend's own API calls),
without any password: PAR as a loopback client, the PDS's login page,
/oauth/sso/initiate with the provider the login page lists, the IdP, the
PDS's SSO callback, consent, the code at the app's redirect URI, and the
DPoP-bound token exchange.

    test-sso-flow.py <pds url> <pds hostname>

Prints `LOGIN <did>` (signed in, token's sub) or `REGISTER` (the PDS sent
the IdP identity to its sign-up page: no account for it).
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
from cryptography.hazmat.primitives.asymmetric import ec
from jwt.algorithms import ECAlgorithm

base, host = sys.argv[1], sys.argv[2]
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


def req(method, url, body=None, ctype=None, headers=None):
    url = local(url)
    h = dict(headers or {})
    if url.startswith(base):
        h["Host"] = host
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
    return resp.status, resp.headers, raw


def must(cond, what):
    if not cond:
        sys.exit(f"FAIL: {what}")


verifier = secrets.token_urlsafe(32)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
state = secrets.token_urlsafe(8)

s, _, raw = req("POST", "/oauth/par", {
    "response_type": "code", "client_id": client_id, "redirect_uri": app_redirect,
    "scope": "atproto", "state": state, "code_challenge": challenge,
    "code_challenge_method": "S256"})
must(s == 201, f"PAR {s} {raw[:300]}")
request_uri = json.loads(raw)["request_uri"]

# The login page the app sends the browser to (the frontend; its SSO
# buttons come from /oauth/sso/providers). /oauth/authorize itself first
# runs a cookie round trip, which is the browser's business.
s, _, raw = req("GET", "/app/oauth/login?" + urllib.parse.urlencode({"request_uri": request_uri}))
must(s == 200 and b"<html" in raw.lower(), f"login page {s} {raw[:200]}")

s, _, raw = req("GET", "/oauth/sso/providers")
providers = json.loads(raw)["providers"]
print("providers:", providers)
must([p["provider"] for p in providers] == ["oidc"], "login page lists exactly the OIDC provider")

s, _, raw = req("POST", "/oauth/sso/initiate",
                {"provider": "oidc", "request_uri": request_uri, "action": "login"}, ctype="json")
must(s == 200, f"initiate {s} {raw[:300]}")
idp_url = json.loads(raw)["redirect_url"]

s, h, raw = req("GET", idp_url)
must(s == 302, f"IdP {s} {raw[:200]}")
callback = h["Location"]
must(callback.startswith(f"{public}/oauth/sso/callback?"), f"IdP redirect {callback}")

s, h, raw = req("GET", callback)
must(s in (302, 303, 307), f"callback {s} {raw[:200]}")
nxt = h["Location"]
print("callback ->", nxt)
if nxt.startswith("/app/oauth/sso-register"):
    print("REGISTER")
    sys.exit(0)
must(nxt.startswith("/app/oauth/consent?"), f"after callback: {nxt}")

s, _, raw = req("POST", "/oauth/authorize/consent",
                {"request_uri": request_uri, "approved_scopes": ["atproto"], "remember": False},
                ctype="json")
must(s == 200, f"consent {s} {raw[:300]}")
s, h, raw = req("GET", json.loads(raw)["redirect_uri"])
must(s in (302, 303), f"authorize/redirect {s} {raw[:200]}")
back = urllib.parse.urlparse(h["Location"])
must(f"{back.scheme}://{back.netloc}{back.path}" == app_redirect, f"back to the app: {h['Location']}")
q = dict(urllib.parse.parse_qsl(back.query))
must(q.get("state") == state and q.get("code"), f"code and state: {q}")

key = ec.generate_private_key(ec.SECP256R1())
pub = json.loads(ECAlgorithm.to_jwk(key.public_key()))
proof = jwt.encode(
    {"jti": secrets.token_urlsafe(12), "htm": "POST", "htu": f"{public}/oauth/token",
     "iat": int(time.time())},
    key, algorithm="ES256", headers={"typ": "dpop+jwt", "jwk": pub})
s, _, raw = req("POST", "/oauth/token", {
    "grant_type": "authorization_code", "code": q["code"], "redirect_uri": app_redirect,
    "code_verifier": verifier, "client_id": client_id}, headers={"DPoP": proof})
must(s == 200, f"token {s} {raw[:300]}")
tok = json.loads(raw)
print(f"LOGIN {tok['sub']}")
