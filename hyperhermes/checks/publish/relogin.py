"""Signed in with the wrong account, then the 403 page's button: the way a
browser does it.

usage: relogin.py <page url> <wrong login> <right login>   (logins as user@domain)

The wrong account signs in (the issuer's password form) and gets the 403
page; its form posts to /.hermes-serve-login/switch from the page's own
origin, which drops the host's login and sends the browser to
/.hermes-serve-login/reselect, a fresh sign-in whose issuer redirect asks
for the account choice (prompt=select_account). The right account signs in
there and lands on the page first asked for. Passwords are <user>-password
(the tests' dex).
"""

import html
import re
import sys
import urllib.parse

import requests

url, wrong, right = sys.argv[1:]
parts = urllib.parse.urlsplit(url)
host = parts.hostname
assert host, url
origin = f"{parts.scheme}://{parts.netloc}"
s = requests.Session()
# What a browser sends on a same-origin form post.
same_origin = {"Origin": origin, "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}


def sign_in(r, login):
    form = re.search(r'<form[^>]*action="([^"]*)"', r.text)
    assert form and 'name="password"' in r.text, (r.url, r.text[:500])
    action = urllib.parse.urljoin(r.url, html.unescape(form.group(1)))
    r = s.post(action, data={"login": login, "password": login.split("@")[0] + "-password"})
    if "/approval" in r.url:
        fields = dict(re.findall(r'<input type="hidden" name="([^"]+)" value="([^"]*)"', r.text))
        r = s.post(r.url, data={**fields, "approval": "approve"})
    return r


# 1. The wrong account: the 403 page, an HTML page with the button.
r = sign_in(s.get(url), wrong)
print("wrong account:", r.status_code, r.url)
assert r.status_code == 403 and r.url == url, (r.status_code, r.url)
assert r.headers["content-type"].startswith("text/html"), r.headers
assert "Not published, or not published for this account." in r.text, r.text
assert "Sign in with another passkey" in r.text, r.text
# Nothing about the host, the agent or the account on it.
for word in (host, host.split(".")[0], host.split(".")[1], wrong.split("@")[0], right.split("@")[0], "backend"):
    assert word not in r.text, (word, r.text)
form = re.search(r'<form method="post" action="([^"]*)"', r.text)
assert form, r.text
action = urllib.parse.urljoin(url, html.unescape(form.group(1)))
print("button:", action)
assert action == origin + "/.hermes-serve-login/switch?rd=" + urllib.parse.quote(parts.path + ("?" + parts.query if parts.query else ""), safe=""), action
session_name = "_hermes_serve" if parts.scheme == "http" else "__Host-hermes_serve"
assert any(c.name == session_name for c in s.cookies), list(s.cookies)

# 2. The button: the host's login is gone, on to the fresh sign-in.
r = s.post(action, headers=same_origin, allow_redirects=False)
print("switch:", r.status_code, r.headers.get("location"), r.headers.get("set-cookie"))
assert r.status_code == 303, (r.status_code, r.text)
reselect = urllib.parse.urljoin(url, r.headers["location"])
assert reselect.startswith(origin + "/.hermes-serve-login/reselect?rd="), reselect
assert re.search(rf"(^|, ){session_name}=; Path=/; Max-Age=0", r.headers["set-cookie"]), r.headers["set-cookie"]
assert not any(c.name == session_name for c in s.cookies), list(s.cookies)

# 3. reselect: oauth2-proxy's start, with the account choice asked for.
r = s.get(reselect, allow_redirects=False)
print("reselect:", r.status_code, r.headers.get("location"))
assert r.status_code == 302, (r.status_code, r.text)
authorize = r.headers["location"]
query = urllib.parse.parse_qs(urllib.parse.urlsplit(authorize).query)
assert query["prompt"] == ["select_account"] and query["client_id"] == ["hermes-serve"], query
assert query["redirect_uri"] == [origin + "/.hermes-serve-login/callback"], query

# 4. The right account: the page first asked for.
r = sign_in(s.get(authorize), right)
print("right account:", r.status_code, r.url, r.text[:80])
assert r.status_code == 200 and r.url == url, (r.status_code, r.url)
assert r.text == f"backend {host.split('.')[0]}\n", r.text
print("ok")
