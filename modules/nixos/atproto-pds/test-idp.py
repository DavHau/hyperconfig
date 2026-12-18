"""A stand-in OpenID Connect provider for the atproto-pds test: discovery,
JWKS, an /authorize that signs in at once as the user its `test-idp-sub`
file names (no form: the "passkey" already happened) and redirects back
with a code, and /token issuing an RS256 ID token with the request's
nonce, after checking client secret, redirect URI and PKCE. A token can
be made wrong on purpose: <sub file>.mode holding bad-iss, bad-aud or
bad-nonce. No userinfo endpoint (tranquil falls back to it when the ID
token fails validation), so a bad token fails the sign-in.

    test-idp.py <port> <client id> <client secret> <sub file>
"""
import base64
import hashlib
import json
import secrets
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

import jwt
from cryptography.hazmat.primitives.asymmetric import rsa
from jwt.algorithms import RSAAlgorithm

port, client_id, client_secret, sub_file = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
issuer = f"http://127.0.0.1:{port}"
key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
jwk = json.loads(RSAAlgorithm.to_jwk(key.public_key()))
jwk.update(kid="test", use="sig", alg="RS256")
codes = {}


class Handler(BaseHTTPRequestHandler):
    def _send(self, status, body=b"", ctype="application/json", headers=()):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _json(self, obj, status=200):
        self._send(status, json.dumps(obj).encode())

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/.well-known/openid-configuration":
            self._json({
                "issuer": issuer,
                "authorization_endpoint": f"{issuer}/authorize",
                "token_endpoint": f"{issuer}/token",
                "userinfo_endpoint": f"{issuer}/userinfo",
                "jwks_uri": f"{issuer}/jwks",
            })
        elif u.path == "/jwks":
            self._json({"keys": [jwk]})
        elif u.path == "/authorize":
            if q.get("client_id") != client_id or q.get("code_challenge_method") != "S256":
                return self._json({"error": "invalid_request"}, 400)
            code = secrets.token_urlsafe(16)
            codes[code] = {
                "sub": open(sub_file).read().strip(),
                "nonce": q.get("nonce"),
                "challenge": q["code_challenge"],
                "redirect_uri": q["redirect_uri"],
            }
            loc = q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": q["state"]})
            self._send(302, headers=[("Location", loc)])
        else:
            self._send(404)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        f = dict(urllib.parse.parse_qsl(self.rfile.read(n).decode()))
        if self.path != "/token":
            return self._send(404)
        c = codes.pop(f.get("code", ""), None)
        if (c is None or f.get("client_id") != client_id or f.get("client_secret") != client_secret
                or f.get("redirect_uri") != c["redirect_uri"]):
            return self._json({"error": "invalid_grant"}, 400)
        digest = hashlib.sha256(f.get("code_verifier", "").encode()).digest()
        if base64.urlsafe_b64encode(digest).rstrip(b"=").decode() != c["challenge"]:
            return self._json({"error": "invalid_grant", "error_description": "pkce"}, 400)
        now = int(time.time())
        claims = {"iss": issuer, "aud": client_id, "sub": c["sub"], "iat": now, "exp": now + 300,
                  "email": "info@davhau.com", "email_verified": True,
                  "preferred_username": "dave"}
        if c["nonce"]:
            claims["nonce"] = c["nonce"]
        try:
            bad = open(sub_file + ".mode").read().strip()
        except FileNotFoundError:
            bad = ""
        if bad == "bad-iss":
            claims["iss"] = "http://127.0.0.1:1"
        elif bad == "bad-aud":
            claims["aud"] = "another-client"
        elif bad == "bad-nonce":
            claims["nonce"] = "not-the-nonce"
        tok = jwt.encode(claims, key, algorithm="RS256", headers={"kid": "test"})
        self._json({"access_token": secrets.token_urlsafe(16), "token_type": "Bearer", "id_token": tok})


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
