"""Runs ../../modules/browser/web-extract/fetch.py as the plugin would, with
three test seams (this file is the plugin's interpreter in the check; the
plugin itself is unchanged):

  - names resolve to 127.0.0.1 and pass the public-address check (the
    sandbox has no DNS; the sites are the stub);
  - a fetch without a proxy goes to the stub as a plain proxy without
    credentials (the stub sees it as the direct fetch from this host);
  - the headless browser retry gets the same answer as the plain fetch
    (no Camoufox here): fetch.py's merging of two failures still runs.

Usage (the plugin runs `<interpreter> <fetch.py> URL ...`; its interpreter
in the check is a wrapper adding this file and the stub's port):
  shim.py <stub port> <fetch.py> URL [FMT [COUNTRY [SESSION]]]
"""
import importlib.util
import sys

port, script = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("fetch", script)
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)

fetch.public_addr = lambda host, p: "127.0.0.1"

_get = fetch.requests.Session.get


def get(self, url, **kw):
    kw.setdefault("proxy", f"http://127.0.0.1:{port}")
    return _get(self, url, **kw)


fetch.requests.Session.get = get
fetch.rendered = lambda url, fmt, deadline: fetch.plain(url, fmt)
sys.argv = [script] + sys.argv[3:]
fetch.main()
