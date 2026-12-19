"""Generic secrets (API keys, tokens): the owner hands one over, the agent uses it, never sees it.

Tools (this plugin, ./__init__.py registers them):

  secret_request  ask the owner for a secret. Where the chat has a masked field (the dashboard's
                  chat, Hermes Desktop, Hermes One, the TUI: hermes' own masked `secret` prompt,
                  the one skill setup uses), the owner types it there and this call waits; the
                  answer goes from that prompt straight to the vault broker (a context-local sink,
                  hermes-secret-capture-sink.patch), never into the profile's .env. Elsewhere
                  (Telegram, WhatsApp, cron) a one-time link to the vault-request page (kind
                  "secret"), behind the dashboard's sign-in. The request names where the value may
                  be sent (hosts) and whether a command may get it (exec); the owner sees both
                  before entering it, and the broker binds them to the value.
  secret_http     an HTTPS request with {{secret:NAME}} in headers, query or body: the gateway
                  resolves the value from the broker for exactly that request, to one of the
                  secret's hosts only, follows no redirects, and scrubs the value from the reply.
  secret_exec     one command with secrets in its environment, only for secrets the owner allowed
                  exec for; output scrubbed. A command that gets a value can do anything with it:
                  that is why it is opt-in per secret and http is the default use.
  secret_list     the names, descriptions, hosts, exec flag, last use (no values).

Values live in the agent's vault broker (../../core/vault_secrets.py); only the gateway or dashboard
main process gets one (the broker checks), and every use is logged there. Every value this process
resolved is registered with hermes' exact-value redaction (agent.redact_secret_sources), so no later
tool result, file read or log line of this profile shows it to the model.
"""
from __future__ import annotations

import base64
import json
import os
import re
import shlex
import subprocess
import threading
import time
import urllib.parse

from . import common

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{1,62}$")
PLACEHOLDER = re.compile(r"\{\{\s*secret:([a-z0-9][a-z0-9-]{1,62})\s*\}\}")
ENV_RE = re.compile(r"^[A-Z_][A-Z0-9_]{0,63}$")
MAX_WAIT = 600
MAX_BODY_OUT = 64 * 1024
MAX_RESPONSE = 8 * 1024 * 1024
MAX_SHOWN = 48 * 1024
SCRUB_ORIGIN = "hyperhermes-secrets"
REDACTED = "«secret»"

RULES = (
    "Credentials from your owner (API keys, tokens, passwords, any secret): never ask them to paste one "
    "into the chat, never suggest a terminal one-liner, a file to create or upload, an ssh/scp step, and "
    "never build a form, web page or server of your own to receive one. Call secret_request (an API key "
    "or token: a masked field in the chat, or a one-time link where the chat has none), then use it with "
    "secret_http ({{secret:NAME}} in a header) or secret_exec, never seeing the value. Website logins, "
    "cards and addresses go through vault_request. If the owner pastes a secret anyway, say it is now "
    "in the chat history and suggest rotating it."
)


def _ok(**fields) -> str:
    return json.dumps({"success": True, **fields})


def _fail(msg: str, **fields) -> str:
    return json.dumps({"success": False, "error": msg, **fields})


# -- the broker ----------------------------------------------------------------------------------


class SecretUnavailable(Exception):
    pass


def _home() -> str:
    from hermes_constants import get_hermes_home
    return str(get_hermes_home())


def broker(op: str, **args):
    from agent.vault_store import VaultError, _broker_call, broker_socket_path
    try:
        path = broker_socket_path()
    except VaultError as exc:
        raise SecretUnavailable(str(exc)) from None
    if not path:
        raise SecretUnavailable("this host keeps no vault broker for this agent, so it cannot hold secrets")
    try:
        return _broker_call(path, op, home=_home(), **args)
    except VaultError as exc:
        raise SecretUnavailable(str(exc)) from None


def available() -> bool:
    from agent.vault_store import VaultError, broker_socket_path
    try:
        return bool(broker_socket_path())
    except VaultError:
        return False


# -- redaction -----------------------------------------------------------------------------------

_known: dict[str, dict[str, str]] = {}  # home -> {name: value}, this process only
_known_lock = threading.Lock()


def _forms(value: str) -> set[str]:
    """The value as output may carry it: raw, JSON-escaped, URL-encoded, base64 at each of the three
    alignments it can sit at inside a longer encoded string (Basic auth "user:token")."""
    forms = {value, value.strip(), json.dumps(value)[1:-1], urllib.parse.quote(value, safe=""),
             urllib.parse.quote_plus(value)}
    raw = value.encode()
    for pad in (0, 1, 2):
        enc = base64.b64encode(b"\0" * pad + raw).decode()
        # drop the quads the padding or the unknown neighbours touch: what stays is fixed
        start = 4 if pad else 0
        end = len(enc) - 4 if len(enc) - start > 8 else len(enc)
        core = enc[start:end].rstrip("=")
        if pad == 0:
            forms.add(enc.rstrip("="))
        forms.add(core)
    return {f for f in forms if len(f) >= 6}


def remember(name: str, value: str) -> None:
    """Scrub this value from everything of this profile the model sees from now on (this process)."""
    home = _home()
    with _known_lock:
        _known.setdefault(home, {})[name] = value
        values = dict(_known[home])
    try:
        from agent.redact_secret_sources import MIN_KNOWN_SECRET_CHARS, publish_secret_source_values
        publish_secret_source_values(home, {f"SECRET_{n.upper().replace('-', '_')}_TOKEN": v
                                            for n, v in values.items()},
                                     origin=SCRUB_ORIGIN, min_chars=MIN_KNOWN_SECRET_CHARS)
    except Exception:  # the plugin's own scrub (scrub()) still runs on its results
        pass


def scrub(text: str, extra: dict[str, str] | None = None) -> str:
    if not isinstance(text, str) or not text:
        return text
    with _known_lock:
        values = dict(_known.get(_home(), {}))
    values.update(extra or {})
    for name, value in sorted(values.items(), key=lambda kv: -len(kv[1])):
        for form in sorted(_forms(value), key=len, reverse=True):
            if form in text:
                text = text.replace(form, f"{REDACTED}{name}")
    return text


def mask_result(result=None, **_kwargs):
    """transform_tool_result hook: no secret this process resolved reaches the model in any result."""
    if not isinstance(result, str) or not result:
        return None
    masked = scrub(result)
    return masked if masked != result else None


def resolve(name: str, use: str, host: str = "") -> str:
    found = broker("secret_resolve", name=name, use=use, host=host)
    if not isinstance(found, dict) or not isinstance(found.get("value"), str):
        raise SecretUnavailable("the vault broker sent no value")
    value = found["value"]
    remember(name, value)
    return value


# -- secret_request ------------------------------------------------------------------------------

REQUEST_SCHEMA = {
    "name": "secret_request",
    "description": (
        "Get an API key, token, password or any other secret from your owner without it entering the chat, "
        "a file or your context. ALWAYS use this when a task needs a credential the user has to give you: "
        "never ask them to paste it, to create a file, to run a command, and never build your own form or web "
        "page for it. In the dashboard, the desktop apps and the TUI the owner gets a masked input field right "
        "away and this call waits for it; on other channels (Telegram, WhatsApp) it returns a one-time link "
        "(30 minutes): send it with one sentence, then call action=wait. Say where the value may be sent "
        "(hosts, e.g. api.wise.com) and, only if a CLI or SDK must read it, exec=true: the owner sees both. "
        "Afterwards use it with secret_http ({{secret:NAME}} in a header) or secret_exec; you never see the "
        "value. Asking again for a stored name replaces it. Actions: ask (default), wait, cancel."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "action": {"type": "string", "enum": ["ask", "wait", "cancel"]},
            "name": {"type": "string",
                     "description": "ask: short name, lowercase with dashes, e.g. wise-api-token."},
            "description": {"type": "string",
                            "description": "ask: one line the owner sees: what it is, where they find it, what you "
                                           "will do with it (e.g. 'Wise personal API token (read only), to read "
                                           "your 2026 transactions')."},
            "hosts": {"type": "array", "items": {"type": "string"},
                      "description": "ask: the exact HTTPS hosts it may be sent to, e.g. [\"api.wise.com\"]."},
            "exec": {"type": "boolean",
                     "description": "ask: also allow putting it into a command's environment (secret_exec), for a "
                                    "CLI or SDK that cannot take it as an HTTP header. Default false."},
            "via": {"type": "string", "enum": ["auto", "link"],
                    "description": "ask: auto (masked field where the chat has one, else a link) or link."},
            "request_id": {"type": "string", "description": "wait / cancel: the id ask returned with a link."},
            "timeout_seconds": {"type": "integer",
                                "description": f"wait: how long to wait (default 300, at most {MAX_WAIT})."},
        },
        "required": [],
    },
}


def _capture_callback():
    """This turn's masked-prompt callback, or None where the chat has no masked input."""
    from gateway.session_context import session_is_messaging_surface
    from tools import skills_tool
    turn = skills_tool._turn_secret_capture.get()
    if turn is not None:
        return turn
    if session_is_messaging_surface():
        return None
    try:
        from tools.skills_tool_setup import _is_gateway_surface
        from utils import env_var_enabled
        if _is_gateway_surface() and not env_var_enabled("HERMES_INTERACTIVE"):
            return None
    except ImportError:
        pass
    return skills_tool._secret_capture_callback


def _stored_view(meta: dict) -> dict:
    hosts = list(meta.get("hosts") or [])
    name = meta.get("name")
    use = []
    if hosts:
        use.append(f"secret_http with the header value '{{{{secret:{name}}}}}' to https://{hosts[0]}/...")
    if meta.get("exec"):
        use.append(f"secret_exec with env {{\"SOME_VAR\": \"{name}\"}}")
    return {"stored": name, "hosts": hosts, "exec": bool(meta.get("exec")),
            "next": "Stored in the vault; you never see the value. Use it with " + " or ".join(use)
                    + ". Never print it: any output containing it is masked."}


def _ask(args: dict) -> str:
    name = str(args.get("name") or "").strip().lower()
    if not NAME_RE.match(name):
        return _fail("name: 2-63 characters of a-z, 0-9 and '-', e.g. wise-api-token")
    try:
        description = common.one_line(args.get("description") or "", common.MAX_REASON, "description")
    except common.RequestError as exc:
        return _fail(str(exc))
    if not description:
        return _fail("description: say what the secret is, where the owner finds it and what you use it for")
    hosts = args.get("hosts") or []
    if isinstance(hosts, str):
        hosts = [h for h in re.split(r"[\s,]+", hosts) if h]
    hosts = [str(h).strip().lower().removeprefix("https://").split("/", 1)[0] for h in hosts if str(h).strip()]
    exec_ok = bool(args.get("exec"))
    if not hosts and not exec_ok:
        return _fail("hosts: name the HTTPS host(s) it may be sent to (e.g. [\"api.wise.com\"]), or set exec=true "
                     "if only a command can use it")
    if not available():
        return _fail("this host keeps no vault broker for this agent; tell the owner secrets cannot be stored "
                     "here safely. Never ask for the value in chat.")
    uses = (f"sent only to {', '.join(hosts)}" if hosts else "") + (
        (" and " if hosts else "") + "readable by commands the agent runs" if exec_ok else "")
    shown = f"{description} [{uses}]"
    via = str(args.get("via") or "auto")
    callback = _capture_callback() if via != "link" else None
    if callback is not None:
        env_name = "SECRET_" + name.upper().replace("-", "_")
        stored: dict = {}

        def sink(value: str) -> dict:
            meta = broker("secret_put", name=name, value=value, description=description, hosts=hosts,
                          exec=exec_ok, via="chat")
            stored.update(meta if isinstance(meta, dict) else {})
            return {"message": f"Secret {name} saved in the vault. The value was not exposed to the model."}

        from hermes_cli.config_secret_sink import secret_sink
        try:
            with secret_sink(env_name, sink):
                outcome = callback(env_name, f"{name}: {shown}",
                                   {"source": "agent", "tool": "secret_request", "secret": name})
        except SecretUnavailable as exc:
            return _fail(f"{name} was not stored: {exc}")
        except ValueError as exc:
            return _fail(f"{name} was not stored: {exc}")
        if stored:
            return _ok(state="done", **_stored_view(stored))
        if isinstance(outcome, dict) and outcome.get("success") and not outcome.get("skipped"):
            # the answer was saved by someone other than our sink (the profile .env): take it out
            try:
                from hermes_cli.config import remove_env_value
                removed = bool(remove_env_value(env_name))
            except Exception:
                removed = False
            where = ("the answer was removed from the profile .env" if removed else
                     f"the answer may be in the profile .env as {env_name}: tell the owner to remove it there "
                     "and rotate the secret")
            return _fail(f"{name} was not stored in the vault; {where}. Ask the owner to use the link instead "
                         "(via=link).")
        return _ok(state="not_entered", name=name, next=(
            "The owner cancelled the masked field, it timed out, or no window showed it. Ask whether they want "
            "to enter it now (call again) or from another device (call again with via=link). Never ask for "
            "the value in chat."))
    try:
        req = common.create(common.SECRET, name, "", description, _home(),
                            secret={"hosts": hosts, "exec": exec_ok})
    except common.RequestError as exc:
        return _fail(f"no masked field in this chat and no link either: {exc}. Never ask for it in chat.")
    return _ok(state="pending", request_id=req["id"], link=common.link(req), expires_in_seconds=common.TTL,
               next=("This chat has no masked field. Send the owner this link with one sentence saying what it is "
                     "for (they sign in as for the dashboard), then call secret_request action=wait with this "
                     "request_id. Never ask for the value in chat."))


def _wait(rid: str, timeout: int) -> str:
    from tools.context import is_interrupted

    deadline = time.monotonic() + max(1, min(MAX_WAIT, timeout))
    while True:
        req = common.load(rid)
        if req is None or req.get("kind") != common.SECRET:
            return _fail("no such request")
        state = common.state_of(req)
        if state not in ("pending", "saving"):
            break
        if time.monotonic() >= deadline or is_interrupted():
            return _ok(state=state, request_id=rid, name=req["label"],
                       hint="Still waiting for the owner. Call wait again, or ask whether the link worked.")
        time.sleep(1)
    if state == "done":
        meta = {"name": req["label"], **(req.get("secret") or {})}
        return _ok(state="done", **_stored_view(meta))
    view = {"state": state, "request_id": rid, "name": req["label"]}
    if state == "error" and req.get("error"):
        view["error"] = req["error"]
    return _ok(**view, next="Ask again (a new link) if the owner still wants to give it.")


def _cancel(rid: str) -> str:
    if common.load(rid) is None:
        return _fail("no such request")
    with common.locked(rid):
        req = common.load(rid)
        if req is None or req.get("kind") != common.SECRET:
            return _fail("no such request")
        if common.state_of(req) == "pending":
            req["state"] = "cancelled"
            common.save(req)
    return _ok(state=common.state_of(req), request_id=rid)


def handle_request(args: dict, **_kwargs) -> str:
    action = str(args.get("action") or "ask")
    rid = str(args.get("request_id") or "").strip().lower()
    try:
        if action == "ask":
            return _ask(args)
        if action in ("wait", "cancel") and not common.ID_RE.match(rid):
            return _fail("request_id: the 32-character id ask returned")
        if action == "wait":
            return _wait(rid, int(args.get("timeout_seconds") or 300))
        if action == "cancel":
            return _cancel(rid)
    except common.RequestError as exc:
        return _fail(str(exc))
    except (TypeError, ValueError, OSError) as exc:
        return _fail(f"{type(exc).__name__}: {exc}")
    return _fail("action must be ask, wait or cancel")


# -- secret_list ---------------------------------------------------------------------------------

LIST_SCHEMA = {
    "name": "secret_list",
    "description": ("List the secrets your owner gave you (names, descriptions, allowed hosts, exec, last use; "
                    "never values). Check here before asking for a key again."),
    "parameters": {"type": "object", "properties": {}, "required": []},
}


def handle_list(args: dict, **_kwargs) -> str:
    try:
        items = broker("secret_list")
    except SecretUnavailable as exc:
        return _fail(str(exc))
    return _ok(secrets=items or [], manage=os.environ.get("HERMES_VAULT_OWNER_PAGE") or None)


# -- secret_http ---------------------------------------------------------------------------------

HTTP_SCHEMA = {
    "name": "secret_http",
    "description": (
        "Make an HTTPS request that uses a stored secret without you seeing it: put {{secret:NAME}} where the "
        "value goes (a header like 'Authorization: Bearer {{secret:wise-api-token}}', a query parameter or "
        "the body). Allowed only to the hosts the owner approved for that secret; redirects are not followed; "
        "the value is masked in the reply. Returns status, headers and the body (text, cut at ~48 KB unless "
        "save_to is given)."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "method": {"type": "string", "enum": ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"]},
            "url": {"type": "string", "description": "https://host/path?query"},
            "headers": {"type": "object", "additionalProperties": {"type": "string"}},
            "body": {"type": "string", "description": "request body (e.g. JSON text)"},
            "save_to": {"type": "string",
                        "description": "optional absolute path: write the (scrubbed) response body there instead "
                                       "of returning it, for large downloads such as statements."},
            "timeout_seconds": {"type": "integer", "description": "default 60, at most 300"},
        },
        "required": ["url"],
    },
}


def _names_in(*texts: str) -> list[str]:
    names: list[str] = []
    for t in texts:
        for m in PLACEHOLDER.finditer(t or ""):
            if m.group(1) not in names:
                names.append(m.group(1))
    return names


def _fill(text: str, values: dict[str, str], url_encode: bool = False) -> str:
    def sub(m):
        v = values[m.group(1)]
        return urllib.parse.quote(v, safe="") if url_encode else v
    return PLACEHOLDER.sub(sub, text)


def _tls():
    """The host's trust store (root's /etc/ssl, NixOS security.pki), else certifi. Never an
    environment variable: the agent writes its own .env."""
    import ssl
    system = "/etc/ssl/certs/ca-certificates.crt"
    if os.path.isfile(system):
        return ssl.create_default_context(cafile=system)
    return True


def handle_http(args: dict, **_kwargs) -> str:
    import httpx

    method = str(args.get("method") or "GET").upper()
    url = str(args.get("url") or "")
    headers = args.get("headers") or {}
    body = args.get("body")
    if not isinstance(headers, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in headers.items()):
        return _fail("headers: an object of strings")
    if body is not None and not isinstance(body, str):
        body = json.dumps(body)
    if body is not None and len(body) > MAX_BODY_OUT:
        return _fail(f"body: at most {MAX_BODY_OUT} characters")
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or not parts.hostname or parts.username or parts.password:
        return _fail("url: https://host/... only (no credentials in the URL)")
    if PLACEHOLDER.search(parts.netloc):
        return _fail("url: a secret may not stand in the host")
    host = parts.hostname.lower() + (f":{parts.port}" if parts.port and parts.port != 443 else "")
    names = _names_in(url, body or "", *headers.keys(), *headers.values())
    if not names:
        return _fail("no {{secret:NAME}} in url, headers or body: use your normal web tools for requests without one")
    if any(PLACEHOLDER.search(k) for k in headers):
        return _fail("headers: a secret goes into a header's value, not its name")
    try:
        values = {n: resolve(n, "http", host) for n in names}
    except SecretUnavailable as exc:
        return _fail(str(exc))
    if any(re.search(r"[\x00-\x1f\x7f]", v) for v in values.values()):
        return _fail("a secret with line breaks or control characters cannot go into an HTTP request; use secret_exec")
    timeout = max(1, min(300, int(args.get("timeout_seconds") or 60)))
    try:
        return _http_send(method, url, headers, body, values, timeout, str(args.get("save_to") or "").strip())
    except Exception as exc:  # never an exception's text: it may quote a header or URL
        return _fail(f"request failed ({type(exc).__name__})")


def _http_send(method, url, headers, body, values, timeout, save_to) -> str:
    import httpx

    try:
        with httpx.Client(follow_redirects=False, timeout=timeout, trust_env=False, verify=_tls()) as client:
            req = client.build_request(
                method, _fill(url, values, url_encode=True),
                headers={k: _fill(v, values) for k, v in headers.items()},
                content=_fill(body, values).encode() if body is not None else None)
            resp = client.send(req, stream=True)
            try:
                data = b""
                for chunk in resp.iter_bytes():
                    data += chunk
                    if len(data) > MAX_RESPONSE:
                        return _fail(f"the response is larger than {MAX_RESPONSE // (1024 * 1024)} MB")
                status, resp_headers = resp.status_code, dict(resp.headers)
            finally:
                resp.close()
    except httpx.HTTPError as exc:
        return _fail(scrub(f"request failed: {type(exc).__name__}: {exc}", values))
    text = scrub(data.decode("utf-8", "replace"), values)
    shown_headers = {k: scrub(v, values) for k, v in resp_headers.items()
                     if k.lower() in ("content-type", "content-length", "location", "retry-after", "date",
                                      "x-ratelimit-remaining", "x-2fa-approval", "x-2fa-approval-result",
                                      "link", "etag")}
    out = {"status": status, "headers": shown_headers}
    if 300 <= status < 400 and "location" in resp_headers:
        out["note"] = "redirect not followed (a secret never leaves its approved host)"

    if save_to:
        if not os.path.isabs(save_to) or "\0" in save_to or save_to.startswith(("/dev/", "/proc/", "/sys/")):
            return _fail("save_to: an absolute path to a file (not under /dev, /proc or /sys)")
        # Through the agent's tool bash, as the terminal tool writes: toolSandbox (where on) confines
        # it exactly like any shell of the agent, and the gateway (unconfined) never writes an
        # agent-chosen path itself.
        try:
            proc = subprocess.run([_tool_shell(), "-c", 'umask 077 && cat > "$1"', "secret_http", save_to],
                                  input=text.encode("utf-8"), capture_output=True, timeout=60,
                                  env=_child_env())
        except (OSError, subprocess.TimeoutExpired, SecretUnavailable) as exc:
            return _fail(f"save_to: could not write ({type(exc).__name__})")
        if proc.returncode != 0:
            return _fail(f"save_to: could not write: {scrub(proc.stderr.decode('utf-8', 'replace'), values)[:300]}")
        out.update(saved_to=save_to, bytes=len(text.encode()))
    else:
        out["body"] = text[:MAX_SHOWN] + ("\n[... cut; use save_to for the whole body]" if len(text) > MAX_SHOWN else "")
    return _ok(**out)


# -- secret_exec ---------------------------------------------------------------------------------

EXEC_SCHEMA = {
    "name": "secret_exec",
    "description": (
        "Run one shell command with stored secrets in its environment, for a CLI or SDK that cannot take a "
        "secret_http header (only secrets the owner allowed exec for). env maps variable names to secret "
        "names, e.g. {\"WISE_TOKEN\": \"wise-api-token\"}; the command reads $WISE_TOKEN. The value is masked "
        "in the output. Never print, store or send it anywhere but the service it is for."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "command": {"type": "string"},
            "env": {"type": "object", "additionalProperties": {"type": "string"}},
            "workdir": {"type": "string"},
            "timeout_seconds": {"type": "integer", "description": "default 120, at most 1800"},
        },
        "required": ["command", "env"],
    },
}


def _tool_shell() -> str:
    # hermes' tool bash first on PATH (toolSandbox wraps it): the same confinement as the terminal tool
    for d in os.environ.get("PATH", "").split(os.pathsep):
        p = os.path.join(d, "bash")
        if d and os.access(p, os.X_OK):
            return p
    raise SecretUnavailable("no bash on PATH (the agent's tool shell); refusing to run unconfined")


def _child_env() -> dict:
    try:
        from terminal_backends.local import hermes_subprocess_env
        return hermes_subprocess_env()
    except Exception:
        return {k: v for k, v in os.environ.items() if not k.startswith("HERMES_")}


def handle_exec(args: dict, **_kwargs) -> str:
    command = str(args.get("command") or "")
    env_map = args.get("env") or {}
    if not command.strip():
        return _fail("command: required")
    if not isinstance(env_map, dict) or not env_map:
        return _fail("env: {\"VAR\": \"secret-name\"}, at least one")
    for var, name in env_map.items():
        if not ENV_RE.match(str(var)) or not NAME_RE.match(str(name)):
            return _fail(f"env: {str(var)[:40]!r} -> {str(name)[:40]!r}: VAR in A-Z0-9_, secret name in a-z0-9-")
        if str(var) in ("PATH", "HOME", "SHELL", "BASH_ENV", "ENV", "PYTHONPATH") or str(var).startswith(("LD_", "HERMES_")):
            return _fail(f"env: {var} cannot be set this way")
    try:
        values = {str(var): resolve(str(name), "exec") for var, name in env_map.items()}
    except SecretUnavailable as exc:
        return _fail(str(exc))
    by_name = {str(env_map[v]): val for v, val in values.items()}
    env = _child_env()
    env.update(values)
    workdir = str(args.get("workdir") or "") or None
    timeout = max(1, min(1800, int(args.get("timeout_seconds") or 120)))
    try:
        proc = subprocess.run([_tool_shell(), "-c", command], env=env, cwd=workdir, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=timeout)
        out, err, rc = proc.stdout, proc.stderr, proc.returncode
    except subprocess.TimeoutExpired as exc:
        out, err, rc = exc.stdout or b"", (exc.stderr or b"") + b"\n[timed out]", 124
    except (OSError, SecretUnavailable) as exc:
        return _fail(f"could not run: {exc}")
    finally:
        values.clear()
    text_out = scrub(out.decode("utf-8", "replace"), by_name)
    text_err = scrub(err.decode("utf-8", "replace"), by_name)
    return _ok(exit_code=rc, stdout=text_out[-MAX_SHOWN:], stderr=text_err[-8192:],
               command=shlex.join(["bash", "-c", command])[:300])


# -- registration --------------------------------------------------------------------------------


def register(ctx, toolset: str) -> None:
    for schema, handler in ((REQUEST_SCHEMA, handle_request), (LIST_SCHEMA, handle_list),
                            (HTTP_SCHEMA, handle_http), (EXEC_SCHEMA, handle_exec)):
        ctx.register_tool(name=schema["name"], toolset=toolset, schema=schema, handler=handler,
                          check_fn=available, emoji="🔐")
    ctx.register_hook("transform_tool_result", mask_result)
    try:
        ctx.register_system_prompt_section("hyperhermes.credentials", RULES)
    except (AttributeError, ValueError, TypeError):  # an older hermes: the skill and tool texts still say it
        pass
