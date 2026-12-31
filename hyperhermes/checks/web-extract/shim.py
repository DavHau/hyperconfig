"""Runs ../../modules/browser/web-extract/fetch.py as the plugin would, with
these test seams (this file is the plugin's interpreter in the check; the
plugin itself is unchanged):

  - names resolve to 127.0.0.1 and pass the public-address check (the
    sandbox has no DNS; the sites are the stub);
  - a fetch without a proxy goes to the stub as a plain proxy without
    credentials (the stub sees it as the direct fetch from this host);
  - silent sites (SILENT) are dialled directly, without that stand-in:
    their connection goes to the stub's real sockets on port+1 (accepts,
    never answers the TLS hello), port+2 (never accepts) or port+3
    (answers at once, sends its page slowly);
  - the stub's own certificate is accepted (https through the proxy);
  - the headless browser retry gets the same answer as the plain fetch
    (no Camoufox here): fetch.py's merging of two failures still runs.

Usage (the plugin runs `<interpreter> <fetch.py> URL ...`; its interpreter
in the check is a wrapper adding this file and the stub's port):
  shim.py <stub port> <stub log> <fetch.py> URL [FMT [COUNTRY [SESSION]]]
"""
import importlib.util
import sys
from urllib.parse import urlsplit

from curl_cffi import CurlOpt

port, LOG, script = sys.argv[1:4]
spec = importlib.util.spec_from_file_location("fetch", script)
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)

fetch.public_addr = lambda host, p: "127.0.0.1"

_get = fetch.requests.Session.get
SILENT = {"mute": 1, "unreachable": 2, "slow": 3}


def get(self, url, **kw):
    kw["verify"] = False
    offset = SILENT.get(urlsplit(url).hostname.split(".")[0].split("-")[0])
    if "proxy" not in kw and offset:
        host = urlsplit(url).hostname
        self.curl_options = {CurlOpt.RESOLVE: [f"{host}:{int(port) + offset}:127.0.0.1"]}
        with open(LOG, "a") as log:
            log.write(f"direct {url.split('://', 1)[1]}\n")
        url = url.replace(host, f"{host}:{int(port) + offset}", 1)
    else:
        kw.setdefault("proxy", f"http://127.0.0.1:{port}")
    return _get(self, url, **kw)


fetch.requests.Session.get = get
fetch.rendered = lambda url, fmt, deadline: fetch.plain(url, fmt)
sys.argv = [script] + sys.argv[4:]
fetch.main()
