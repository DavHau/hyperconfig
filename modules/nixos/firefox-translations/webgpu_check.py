# Behaviour check for ./webgpu.nix: Dave's Firefox exposes WebGPU (navigator.gpu) on pages and in workers.
"""Behaviour check for ./webgpu.nix: with its prefs, Firefox exposes
`navigator.gpu` to a secure page and to a dedicated worker; with stock
prefs it does not (the "Missing required: WebGPU" bug on Linux).

usage: webgpu_check.py FIREFOX GECKODRIVER PREFS_JSON

Only the API's presence is asserted: requestAdapter() needs a real GPU,
which the build sandbox lacks; its outcome is printed for information.
"""

import functools
import http.server
import json
import os
import sys
import tempfile
import threading

from selenium import webdriver
from selenium.webdriver.firefox.options import Options
from selenium.webdriver.firefox.service import Service

FIREFOX, GECKODRIVER, PREFS_JSON = sys.argv[1:4]
PREFS = json.load(open(PREFS_JSON))
OFFLINE = {
    "services.settings.server": "http://127.0.0.1:1/v1",
    "browser.region.network.url": "",
    "browser.region.update.enabled": False,
}

# 127.0.0.1 over http counts as a secure context, like the https page.
PAGE = "<!doctype html><html><head><meta charset='utf-8'></head><body>webgpu</body></html>"
WORKER = """
onmessage = async () => {
  const r = { gpu: 'gpu' in navigator };
  try {
    const a = r.gpu ? await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' }) : null;
    r.adapter = a ? 'yes' : 'null';
  } catch (e) { r.adapter = 'error: ' + e; }
  postMessage(r);
};
"""

PROBE_JS = """
const done = arguments[arguments.length - 1];
(async () => {
  const r = { secure: isSecureContext, gpu: 'gpu' in navigator };
  try {
    const a = r.gpu ? await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' }) : null;
    r.adapter = a ? 'yes' : 'null';
  } catch (e) { r.adapter = 'error: ' + e; }
  const w = new Worker('worker.js');
  r.worker = await new Promise(res => { w.onmessage = e => res(e.data); w.onerror = e => res({ error: String(e.message) }); w.postMessage(0); });
  return r;
})().then(done, e => done({ error: String(e) }));
"""


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass


def serve(root):
    handler = functools.partial(QuietHandler, directory=root)
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd.server_address[1]


def run(port, prefs):
    options = Options()
    options.binary_location = FIREFOX
    options.add_argument("-headless")
    for key, value in {**OFFLINE, **prefs}.items():
        options.set_preference(key, value)
    driver = webdriver.Firefox(options=options, service=Service(GECKODRIVER, log_output=os.devnull))
    try:
        driver.set_script_timeout(60)
        driver.get(f"http://127.0.0.1:{port}/index.html")
        return driver.execute_async_script(PROBE_JS)
    finally:
        driver.quit()


def main():
    root = tempfile.mkdtemp()
    for name, text in {"index.html": PAGE, "worker.js": WORKER}.items():
        with open(os.path.join(root, name), "w", encoding="utf-8") as f:
            f.write(text)
    port = serve(root)
    failures = []

    def expect(name, prefs, want):
        state = run(port, prefs)
        worker = state.get("worker") or {}
        ok = state.get("secure") is True and state.get("gpu") is want and worker.get("gpu") is want
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {state}")
        if not ok:
            failures.append(name)

    # The control proves the stock package hides WebGPU on Linux, so the
    # next line tests the prefs and not a changed Firefox default.
    expect("stock prefs: no navigator.gpu (the bug)", {}, False)
    expect("our prefs: navigator.gpu on the page and in a worker", PREFS, True)

    if failures:
        print(f"firefox-webgpu check failed: {', '.join(failures)}")
        sys.exit(1)
    print("firefox-webgpu check passed")


main()
