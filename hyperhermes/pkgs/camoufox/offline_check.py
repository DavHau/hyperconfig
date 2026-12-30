"""Build check of ./python.nix: the installed camoucore cannot phone home or
download, whatever a caller, the environment or a defaults file asks for.

Usage: offline_check.py <site-packages of camoucore>
"""

import ast
import json
import os
import socket
import sys
import tempfile
from pathlib import Path

root = Path(sys.argv[1]) / 'camoucore'

# 1. No module imports a network client but the stub. A new network call of a
# later release fails here and gets read.
CLIENTS = {'requests', 'urllib.request', 'urllib3', 'http.client', 'httpx', 'aiohttp', 'curl_cffi', 'websockets',
           'ftplib', 'smtplib', 'socket', 'ssl'}
ALLOWED = {
    ('_offline.py', 'requests'),
    ('launcher/gpudisplay.py', 'socket'),  # AF_UNIX, to its own Xorg
    ('page_camera.py', 'socket'),  # AF_UNIX, a listener for its own browser (Pro builds)
    ('camoucat/pro.py', 'socket'),  # gethostname() only; its API calls go through the stub
}
found = set()
for path in root.rglob('*.py'):
    name = str(path.relative_to(root))
    for node in ast.walk(ast.parse(path.read_text(encoding='utf-8'))):
        if isinstance(node, ast.Import):
            modules = [alias.name for alias in node.names]
        elif isinstance(node, ast.ImportFrom) and not node.level:
            modules = [node.module] + [f'{node.module}.{alias.name}' for alias in node.names]
        else:
            continue
        found |= {(name, c) for m in modules for c in CLIENTS if m == c or m.startswith(c + '.')}
assert found == ALLOWED, f'network clients in camoucore: unexpected {found - ALLOWED}, gone {ALLOWED - found}'
for path in root.rglob('*.py'):
    assert '/v1/telemetry' not in path.read_text(encoding='utf-8'), f'{path} names the telemetry endpoint'

# 2. Everything on: an explicit telemetry=True, the environment and a user's
# defaults file. Any use of a socket is an error.
def no_socket(*args, **kwargs):
    raise AssertionError(f'network use: {args[1:] or args}')


socket.socket.connect = socket.socket.connect_ex = no_socket
socket.getaddrinfo = socket.create_connection = no_socket
with tempfile.TemporaryDirectory() as tmp:
    user_file = Path(tmp) / 'defaults.json'
    user_file.write_text(json.dumps({'telemetry': True}))
    os.environ.update(HOME=tmp, CAMOUCAT_DEFAULTS=str(user_file), CAMOUCAT_TELEMETRY='1', DO_NOT_TRACK='0',
                      CAMOUWOLF_TELEMETRY='1', CAMOUCAT_PRO_KEY='cfp_live_test', CAMOUCAT_PRO_API='http://127.0.0.1:1')

    from camoucore import download, geolocation, ip, telemetry
    from camoucore._offline import OfflineError
    from camoucore.camoucat import defaults
    from camoucore.camoucat import ip as cat_ip
    from camoucore.camoucat import pkgman, pro, pro_profile, pro_update
    from camoucore.camoucat.proxy_session import ProxySession
    from camoucore.camoucat import telemetry as cat_telemetry
    from camoucore.camoucat.product import PRODUCT
    from camoucore.camouwolf.product import PRODUCT as WOLF
    from camoucore.browserforge_model import load_browserforge
    from camoucore.settings import load_defaults

    for product in (PRODUCT, WOLF):
        for setting in (None, True, False):
            assert telemetry.telemetry_enabled(product, setting) is False, (product.name, setting)
    packaged = load_defaults(PRODUCT, defaults.DEFAULTS_FILE, user_file=Path(tmp) / 'none')
    assert packaged['telemetry'] is False
    assert defaults.with_defaults({})['telemetry'] is True, 'the hostile defaults file was not read'
    options = {'executable_path': '/nonexistent', 'proxy': {'server': 'http://gate.example.com:1'}}
    assert cat_telemetry.start(options, True, False) is None

    # 3. Each function that would fetch refuses.
    for call in (
        lambda: telemetry._post('https://example.com', {}),
        lambda: download.webdl('https://example.com'),
        lambda: ip.public_ip(),
        lambda: ip.public_ip('http://127.0.0.1:1'),
        lambda: ip.public_ipv6(),
        lambda: ip.proxy_exit_geo('http://127.0.0.1:1'),
        lambda: cat_ip.public_ipv6(),
        lambda: pkgman.github_api('repos/x/y'),
        lambda: pkgman.camoucat_path(),  # no browser installed: would fetch one
        # Camoucat Pro, with a key at hand (the environment's above).
        lambda: pro.post('/api/v1/leases', {}, key='cfp_live_test'),
        lambda: pro.login(echo=lambda _: None),
        lambda: ProxySession(True),
        lambda: pro.call('GET', '/api/v1/pro/proxies'),
        lambda: pro_update.requests.get('https://example.com'),
        lambda: pro_profile.requests.request('GET', 'https://example.com'),
    ):
        try:
            call()
        except OfflineError:
            pass
        else:
            raise AssertionError('a fetch did not refuse')
    assert geolocation.ALLOW_GEOIP is False

    # 4. The identity model is browserforge's own, loaded from the store.
    assert not os.environ.get('BROWSERFORGE_DATA')
    assert load_browserforge().Generator().generate(browser='firefox', os='linux')['navigator']['userAgent']
print('camoucore offline check: ok')
