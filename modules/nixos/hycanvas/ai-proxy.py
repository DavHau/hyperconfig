# Loopback HTTP shim in front of the instance's Anthropic provider (./default.nix
# `ai`): HyCanvas speaks the plain Messages API (x-api-key + anthropic-version),
# which Anthropic refuses with a headerless 429 on subscription-backed requests
# (through the TeamClaude gateway, like any non-Claude-Code client). HyCanvas is
# built unmodified (its trademark policy), so the Claude Code wire shape the
# hermes claude-auth patch already applies is applied here: the same
# anthropic_billing_bypass module, called on every /v1/messages body.
# Every request must carry the site's AI key (systemd credential `ai-key`,
# checked before the body is read), so the public nginx path cannot be used
# as an anonymous proxy or to exhaust the shim.
# Usage: ai_proxy.py <listen port> <upstream base url> <claude code version> [key file]
import hmac
import http.client
import http.server
import json
import logging
import os
import socket
import socketserver
import ssl
import sys
import threading
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import anthropic_billing_bypass as bypass

logging.basicConfig(
    level=logging.INFO,
    format="hycanvas-ai: %(levelname)s %(message)s",
    stream=sys.stderr,
)
log = logging.getLogger("hycanvas-ai")

PORT = int(sys.argv[1])
UPSTREAM = sys.argv[2].rstrip("/")
VERSION = sys.argv[3]

# Same version everywhere: the billing header, the user-agent and the minimum
# version check all read it (see hyperhermes' claude-code-version).
bypass._CC_VERSION_CACHE = VERSION

# Built-in Claude Code OAuth betas plus the ones the hermes patch appends to
# them (anthropic_billing_bypass._EXTRA_OAUTH_BETAS).
BETAS = ["claude-code-20250219", "oauth-2025-04-20", *bypass._EXTRA_OAUTH_BETAS]

HOP_BY_HOP = frozenset(
    (
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "host",
        "content-length",
        "accept-encoding",
    )
)

MAX_BODY = 32 * 1024 * 1024
# Measured peak RSS is ~4.5x the in-flight body bytes (up to ~360 MiB for a
# 31 MiB body); 32 MiB across all concurrent requests with MemoryMax=640M
# keeps a guest flood from OOMing it.
MAX_TOTAL_BODY = 32 * 1024 * 1024
CONNECT_TIMEOUT = 5.0
READ_TIMEOUT = 50.0
# HyCanvas gives up at 60s; the watchdog shuts the socket down a little
# earlier so an abandoned request cannot hold a slot. The env override lets
# the VM test exercise the deadline in seconds.
UPSTREAM_TOTAL_TIMEOUT = float(os.environ.get("HYCANVAS_AI_TOTAL_TIMEOUT", "55"))


def read_expected_key():
    """The gateway key HyCanvas sends (systemd LoadCredential `ai-key`)."""
    creds = os.environ.get("CREDENTIALS_DIRECTORY")
    if creds:
        path = os.path.join(creds, "ai-key")
    elif len(sys.argv) > 4:
        path = sys.argv[4]
    else:
        raise SystemExit("hycanvas-ai: no ai-key credential")
    with open(path, encoding="utf-8") as handle:
        return handle.read().strip()


EXPECTED_KEY = read_expected_key().encode("utf-8")


def request_headers(client_headers, extra_headers):
    """Client headers (key, content-type...) plus the Claude Code spoof set."""
    out = {}
    for key, value in client_headers.items():
        lk = key.lower()
        if lk in HOP_BY_HOP or lk in ("user-agent", "x-app", "anthropic-beta"):
            continue
        out[lk] = value
    spoof = dict(bypass._build_spoof_headers())
    spoof["user-agent"] = f"claude-cli/{VERSION} (external, sdk-cli)"
    spoof["x-app"] = "cli"
    for key, value in spoof.items():
        out[key.lower()] = value
    for key, value in (extra_headers or {}).items():
        out[str(key).lower()] = str(value)
    betas = []
    existing = client_headers.get("anthropic-beta", "")
    for token in [*BETAS, *existing.split(",")]:
        token = token.strip()
        if token and token not in betas:
            betas.append(token)
    out["anthropic-beta"] = ",".join(betas)
    out.setdefault("anthropic-version", "2023-06-01")
    out.setdefault("content-type", "application/json")
    return out


def transform_messages(raw):
    """Apply the billing bypass to a /v1/messages body.

    Returns (body bytes, extra headers, extra query). A body that is not JSON
    is forwarded unchanged rather than refused here.
    """
    try:
        payload = json.loads(raw)
    except ValueError:
        return raw, {}, {}
    if not isinstance(payload, dict):
        return raw, {}, {}
    # These are hermes' SDK-side kwargs, not Messages API fields: a caller
    # could otherwise inject arbitrary upstream headers through the body.
    payload.pop("extra_headers", None)
    payload.pop("extra_query", None)
    bypass.apply_claude_code_bypass(payload, VERSION, context_management=False)
    extra_headers = payload.pop("extra_headers", None)
    extra_query = payload.pop("extra_query", None)
    if not isinstance(extra_headers, dict):
        extra_headers = {}
    if not isinstance(extra_query, dict):
        extra_query = {}
    # The patch rewrites tool names to the Claude Code mcp__hermes__ namespace;
    # a forced tool_choice must name the rewritten tool.
    choice = payload.get("tool_choice")
    if (
        isinstance(choice, dict)
        and choice.get("type") == "tool"
        and isinstance(choice.get("name"), str)
    ):
        choice["name"] = bypass._wrap_tool_name(choice["name"])
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    return body, extra_headers, extra_query


class IPv4HTTPSConnection(http.client.HTTPSConnection):
    """HTTPS connection that dials IPv4 only.

    On som the gateway name resolves IPv6-first to the host's own address,
    which the mullvad-egress loopback rules drop for the hycanvas uid; a
    sequential dialer would sit in the IPv6 timeout (minutes) before trying
    IPv4. SNI and certificate verification still use the real hostname.
    """

    def connect(self):
        last = None
        self._deadline_sock = None
        if getattr(self, "_aborted", False):
            raise OSError("request deadline exceeded")
        infos = socket.getaddrinfo(
            self.host, self.port, socket.AF_INET, socket.SOCK_STREAM
        )
        for family, socktype, proto, _, address in infos:
            sock = socket.socket(family, socktype, proto)
            self._deadline_sock = sock
            try:
                sock.settimeout(CONNECT_TIMEOUT)
                sock.connect(address)
                self.sock = self._context.wrap_socket(
                    sock, server_hostname=self.host
                )
                self.sock.settimeout(READ_TIMEOUT)
                self._deadline_sock = self.sock
                if getattr(self, "_aborted", False):
                    self.abort()
                    raise OSError("request deadline exceeded")
                return
            except OSError as exc:
                last = exc
                sock.close()
        raise last or OSError("no IPv4 address")

    def abort(self):
        """Called by the watchdog: shut the socket down to unblock a read."""
        self._aborted = True
        sock = getattr(self, "_deadline_sock", None)
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass


def upstream_request(method, url, headers, data):
    """Send one request to the upstream URL; returns (status, content-type, body)."""
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or not parts.hostname:
        raise ValueError("upstream must be an https URL")
    target = parts.path or "/"
    if parts.query:
        target = f"{target}?{parts.query}"
    outer = {k.lower(): v for k, v in headers.items()}
    outer["host"] = parts.netloc
    conn = IPv4HTTPSConnection(
        parts.hostname,
        parts.port or 443,
        timeout=READ_TIMEOUT,
        context=ssl.create_default_context(),
    )
    conn._aborted = False
    # Hard total deadline: HyCanvas gives up at 60s, and socket timeouts
    # alone bound each operation, not the whole request.
    watchdog = threading.Timer(UPSTREAM_TOTAL_TIMEOUT, conn.abort)
    watchdog.daemon = True
    watchdog.start()
    try:
        conn.request(method, target, body=data, headers=outer)
        res = conn.getresponse()
        body = res.read()
        return res.status, res.getheader("content-type", "application/json"), body
    finally:
        watchdog.cancel()
        conn.abort()
        conn.close()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 30
    slots = threading.BoundedSemaphore(4)
    budget_lock = threading.Lock()
    inflight_bytes = 0

    def log_message(self, fmt, *args):  # no request lines; nothing to leak
        log.debug(fmt, *args)

    def reply(self, status, body, content_type="application/json"):
        self.close_connection = True
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def handle_any(self):
        if not Handler.slots.acquire(blocking=False):
            self.reply(
                503,
                b'{"type":"error","error":{"type":"overloaded_error","message":"busy"}}',
            )
            return
        try:
            self.handle_checked()
        finally:
            Handler.slots.release()

    def handle_checked(self):
        # Authenticate before reading any body: this listener is reachable
        # through a public nginx path.
        provided = (self.headers.get("x-api-key") or "").strip().encode("utf-8")
        if not provided or not hmac.compare_digest(provided, EXPECTED_KEY):
            self.reply(
                401,
                b'{"type":"error","error":{"type":"authentication_error","message":"invalid API key"}}',
            )
            return
        parts = urllib.parse.urlsplit(self.path)
        if not parts.path.startswith("/v1/"):
            self.reply(404, b'{"error":"not found"}')
            return
        if self.headers.get("transfer-encoding"):
            self.reply(
                411,
                b'{"type":"error","error":{"type":"invalid_request_error","message":"length required"}}',
            )
            return
        try:
            length = int(self.headers.get("content-length") or 0)
        except ValueError:
            length = -1
        if length < 0 or length > MAX_BODY:
            self.reply(
                413,
                b'{"type":"error","error":{"type":"invalid_request_error","message":"request too large"}}',
            )
            return
        busy = False
        with Handler.budget_lock:
            if Handler.inflight_bytes + length > MAX_TOTAL_BODY:
                busy = True
            else:
                Handler.inflight_bytes += length
        if busy:
            self.reply(
                503,
                b'{"type":"error","error":{"type":"overloaded_error","message":"busy"}}',
            )
            return
        try:
            self.forward(parts, length)
        finally:
            with Handler.budget_lock:
                Handler.inflight_bytes -= length

    def forward(self, parts, length):
        raw = self.rfile.read(length) if length > 0 else b""
        extra_headers = {}
        extra_query = {}
        if (
            self.command == "POST"
            and parts.path.rstrip("/") == "/v1/messages"
            and raw
        ):
            raw, extra_headers, extra_query = transform_messages(raw)
        query = urllib.parse.parse_qs(parts.query, keep_blank_values=True)
        for key, value in extra_query.items():
            query[str(key)] = [str(value)]
        qs = urllib.parse.urlencode(
            [(k, v) for k, values in query.items() for v in values]
        )
        url = UPSTREAM + parts.path + (f"?{qs}" if qs else "")
        headers = request_headers(
            {k.lower(): v for k, v in self.headers.items()}, extra_headers
        )
        data = raw if self.command in ("POST", "PUT", "PATCH") else None
        try:
            status, ctype, body = upstream_request(self.command, url, headers, data)
        except Exception as exc:  # noqa: BLE001 — relay as a 502
            log.warning("upstream request failed: %s: %s", type(exc).__name__, exc)
            self.reply(
                502,
                json.dumps(
                    {
                        "type": "error",
                        "error": {
                            "type": "api_error",
                            "message": "AI provider unreachable",
                        },
                    }
                ).encode("utf-8"),
            )
            return
        self.reply(status, body, ctype)

    do_GET = handle_any
    do_HEAD = handle_any
    do_POST = handle_any
    do_PUT = handle_any
    do_PATCH = handle_any
    do_DELETE = handle_any


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    log.info(
        "listening on 127.0.0.1:%d, upstream %s, Claude Code %s",
        PORT,
        UPSTREAM,
        VERSION,
    )
    Server(("127.0.0.1", PORT), Handler).serve_forever()
