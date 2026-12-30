"""camoucore/_offline.py: what the Nix build (./python.nix) puts in place of
`requests` and `urllib.request` in camoucore, so that nothing in it reaches the
network: no telemetry, browser, GeoIP or model download, no exit-IP lookup, no Camoucat
Pro API.
A call raises instead of being skipped, so a feature that needs one is noticed.
"""

from types import SimpleNamespace

import requests as _requests


class OfflineError(RuntimeError):
    """Not a requests exception: upstream's fallbacks catch those and go on."""


def _refuse(*args, **kwargs):
    target = args[0] if args else kwargs.get('url')
    raise OfflineError(f'camoucore makes no network request in this build (asked for {target!r})')


requests = SimpleNamespace(
    get=_refuse,
    request=_refuse,
    Response=_requests.Response,
    exceptions=_requests.exceptions,
    RequestException=_requests.RequestException,
    HTTPError=_requests.HTTPError,
)
urllib = SimpleNamespace(request=SimpleNamespace(Request=_refuse, urlopen=_refuse))
