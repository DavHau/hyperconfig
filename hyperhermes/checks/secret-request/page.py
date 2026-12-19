"""The owner opens a secret_request link and sends the value, as a browser on the host does.

usage: page.py <dashboard origin> <login> <password> <request id> <value>

Signs in at dex, opens /vault/<id> (a cross-site navigation: a link from a chat app), checks the
page (one masked field, the name and the allowed host shown, no-store, CSP, no framing), sends the
value with a browser's headers and checks the link is used up. Prints one JSON line last, never
the value.
"""

import html
import json
import re
import sys
import urllib.parse

import requests

origin, login, password, rid, value = sys.argv[1:]
page = f"{origin}/vault/{rid}"
s = requests.Session()
nav = {"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}

r = s.get(page, headers=nav, allow_redirects=False)
assert r.status_code == 302 and "/auth/login" in r.headers["location"], (r.status_code, r.headers)
r = s.get(f"{origin}/auth/login", params={"provider": "self-hosted"}, headers=nav)
form = re.search(r'<form[^>]*action="([^"]*)"', r.text)
assert form, r.text[:300]
r = s.post(urllib.parse.urljoin(r.url, html.unescape(form.group(1))), data={"login": login, "password": password})
r.raise_for_status()

r = s.get(page, headers=nav)
assert r.status_code == 200, (r.status_code, r.text[:300])
for header, want in (("Cache-Control", "no-store"), ("X-Frame-Options", "DENY"), ("Referrer-Policy", "no-referrer")):
    assert r.headers.get(header) == want, (header, r.headers.get(header))
assert "default-src 'none'" in r.headers.get("Content-Security-Policy", ""), r.headers
assert 'name="value" type="password"' in r.text, r.text
assert "link-token" in r.text and "api.test" in r.text and "card" not in r.text.lower(), r.text
token = re.search(r'name="token" value="([^"]+)"', r.text).group(1)
shown = re.search(r'name="shown" value="([^"]+)"', r.text).group(1)

post = {"Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document", "Origin": "null"}
cross = s.post(page, data={"token": token, "shown": shown, "value": value}, headers={**post, "Sec-Fetch-Site": "cross-site"})
assert cross.status_code == 403, cross.status_code
bad = s.post(page, data={"token": token, "shown": shown, "value": ""}, headers=post)
assert bad.status_code == 400 and "Enter the secret" in bad.text, (bad.status_code, bad.text[:300])
extra = s.post(page, data={"token": token, "shown": shown, "value": value, "hosts": "evil.test"}, headers=post)
assert extra.status_code == 400, (extra.status_code, extra.text[:300])
# what the owner saw must still be what is saved (the agent owns the request file)
changed = s.post(page, data={"token": token, "shown": "0" * 32, "value": value}, headers=post)
assert changed.status_code == 400 and "changed since" in changed.text, (changed.status_code, changed.text[:300])
ok = s.post(page, data={"token": token, "shown": shown, "value": value}, headers=post)
assert ok.status_code == 200 and "Saved." in ok.text, (ok.status_code, ok.text[:500])
assert value not in ok.text
again = s.post(page, data={"token": token, "value": "other"}, headers=post)
assert again.status_code == 410, again.status_code
print(json.dumps({"saved": True}))
