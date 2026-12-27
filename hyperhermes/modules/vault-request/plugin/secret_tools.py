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
                  before entering it, and the broker binds them to the value. action=generate: a
                  credential the agent itself sets (the admin password of a service it installs)
                  is made here and stored under a new name, so it never stands in a chat or file;
                  here the agent chose hosts and exec, nobody approved them.
  secret_http     an HTTPS request with {{secret:NAME}} in headers, query or body: the gateway
                  resolves the value from the broker for exactly that request, to one of the
                  secret's hosts only, follows no redirects, and scrubs the value from the reply.
  secret_exec     one command with secrets in its environment, only for secrets stored with
                  exec; output scrubbed. A command that gets a value can do anything with it:
                  that is why it is opt-in per secret and http is the default use.
  store=...       on secret_exec and secret_http: a key a service issues goes from the command's
                  output or the reply into the vault under a new name; the output is not shown.
  secret_list     the names, descriptions, hosts, exec flag, last use (no values).

Values live in the agent's vault broker (../../core/vault_secrets.py); only the gateway or dashboard
main process gets one (the broker checks), and every use is logged there. Every value this process
resolved is registered with hermes' exact-value redaction (agent.redact_secret_sources), so no later
tool result, file read or log line of this profile shows it to the model. All of this stops
accidents. It does not stop an agent that was taken over: code it writes gets every exec secret.
"""
from __future__ import annotations

import base64
import json
import os
import re
import secrets
import shlex
import string
import subprocess
import threading
import time
import urllib.parse

from . import common

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{1,62}$")
PLACEHOLDER = re.compile(r"\{\{\s*secret:([a-z0-9][a-z0-9-]{1,62})\s*\}\}")
ENV_RE = re.compile(r"^[A-Z_][A-Z0-9_]{0,63}$")
MAX_WAIT = 600
MAX_VALUE = 8 * 1024  # the broker's limit (../../core/vault_secrets.py)
GENERATED_CHARS = 40
MAX_GENERATED = 128
# charset -> (its classes, each present at least once; the fewest characters allowed)
CHARSETS = {
    # the default: no quoting trouble in a config, URL or shell
    "alphanumeric": ((string.ascii_lowercase, string.ascii_uppercase, string.digits), 16),
    "symbols": ((string.ascii_lowercase, string.ascii_uppercase, string.digits, "!@#%+=_.-"), 16),
    "hex": (("0123456789abcdef",), 32),
}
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
    "in the chat history and suggest rotating it. "
    "Credentials you set yourself (the admin password of a service you install, a database user): never "
    "make one up, and never write one into a chat, a file, a skill or a command. "
    "Call secret_request action=generate and set it with secret_exec; on a website's sign-up page use "
    "browser_vault create_login. A key or token a service issues to you: never print it, make the call "
    "that creates it with secret_exec or secret_http and their store option, which puts it into the vault."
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
        "value. Asking again for a name the owner gave replaces it. action=generate needs no owner: it makes a strong "
        "random password for something YOU set up (a self-hosted service's admin user, a database user) and "
        "stores it under name, for the hosts and exec you choose; it refuses a name that exists. The owner can "
        "read it on the vault page. Never invent such a password yourself. "
        "Actions: ask (default), generate, wait, cancel."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "action": {"type": "string", "enum": ["ask", "generate", "wait", "cancel"]},
            "name": {"type": "string",
                     "description": "ask / generate: short name, lowercase with dashes, e.g. wise-api-token."},
            "description": {"type": "string",
                            "description": "ask / generate: one line the owner sees: what it is, where they find it, what you "
                                           "will do with it (e.g. 'Wise personal API token (read only), to read "
                                           "your 2026 transactions')."},
            "hosts": {"type": "array", "items": {"type": "string"},
                      "description": "ask / generate: the exact HTTPS hosts it may be sent to, e.g. [\"api.wise.com\"]."},
            "exec": {"type": "boolean",
                     "description": "ask / generate: also allow putting it into a command's environment (secret_exec), for a "
                                    "CLI or SDK that cannot take it as an HTTP header. Default false."},
            "length": {"type": "integer",
                       "description": f"generate: characters, default {GENERATED_CHARS}, 16 to {MAX_GENERATED} (hex: at "
                                      "least 32). Set it only if the service has a limit; never cut the value yourself."},
            "charset": {"type": "string", "enum": list(CHARSETS),
                        "description": "generate: alphanumeric (default), symbols (a service that demands one) or hex."},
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


class _Bad(Exception):
    """An argument the agent has to correct; the text goes back to it."""


def _entry(args: dict) -> tuple[str, str, list[str], bool]:
    """name, description, hosts, exec of a secret to be stored."""
    name = str(args.get("name") or "").strip().lower()
    if not NAME_RE.match(name):
        raise _Bad("name: 2-63 characters of a-z, 0-9 and '-', e.g. wise-api-token")
    try:
        description = common.one_line(args.get("description") or "", common.MAX_REASON, "description")
    except common.RequestError as exc:
        raise _Bad(str(exc)) from None
    if not description:
        raise _Bad("description: say what the secret is, where it comes from and what you use it for")
    hosts = args.get("hosts") or []
    if isinstance(hosts, str):
        hosts = [h for h in re.split(r"[\s,]+", hosts) if h]
    if not isinstance(hosts, list):
        raise _Bad("hosts: a list of host names")
    hosts = [str(h).strip().lower().removeprefix("https://").split("/", 1)[0] for h in hosts if str(h).strip()]
    exec_ok = args.get("exec")
    if exec_ok is not None and not isinstance(exec_ok, bool):
        raise _Bad("exec: true or false (a boolean, not text)")
    exec_ok = exec_ok is True
    if not hosts and not exec_ok:
        raise _Bad("hosts: name the HTTPS host(s) it may be sent to (e.g. [\"api.wise.com\"]), or set exec=true "
                   "if only a command can use it")
    if not available():
        raise _Bad("this host keeps no vault broker for this agent; tell the owner secrets cannot be stored "
                   "here safely. Never ask for the value in chat.")
    return name, description, hosts, exec_ok


class _Unsure(Exception):
    """The broker did not answer, asked again and again: the value may be stored or not."""


# What the broker client (hermes-vault-broker-client.patch) and the broker say when a request may have
# been carried out although no usable reply came. Everything else is a refusal: nothing was stored.
_NO_REPLY = ("is not reachable", "sent no valid reply", "reply is too large", "the vault broker failed")
# Refused for now, before anything was done: worth another try, an issued key may exist only here.
# The last one too: on a loaded host the broker's question to systemd can fail once.
_BUSY = ("too many open requests", "request too slow", "timed out", "only the agent's gateway or dashboard")


def _create(name: str, value: str, description: str, hosts: list[str], exec_ok: bool, via: str) -> dict:
    """Store a new secret, create-only. A lost reply is settled by the broker: the same put_id again
    returns the record it made, or makes it."""
    put_id, unsure, refusal = secrets.token_hex(16), False, None
    for pause in (0, 1, 3):
        time.sleep(pause)
        try:
            meta = broker("secret_create", name=name, value=value, description=description, hosts=hosts,
                          exec=exec_ok, via=via, put_id=put_id)
        except SecretUnavailable as exc:
            # after a lost reply only "exists already" settles it (our own record would have come
            # back by its put_id); a busy broker's refusal says nothing about the first try
            lost = any(m in str(exc) for m in _NO_REPLY)
            if "exists already" in str(exc) or not (unsure or lost or any(m in str(exc) for m in _BUSY)):
                raise
            unsure, refusal = unsure or lost, exc
            continue
        remember(name, value)  # not before: a refused name keeps the value it has masked
        return meta
    if unsure:
        raise _Unsure
    raise refusal


def _random(charset: str, length: int) -> str:
    classes = CHARSETS[charset][0]
    alphabet = "".join(classes)
    while True:  # drawn again as a whole, so every allowed value stays equally likely
        value = "".join(secrets.choice(alphabet) for _ in range(length))
        # starts with a letter or digit: a leading - or # is an option or a comment to many programs
        if value[0].isalnum() and all(any(c in value for c in cls) for cls in classes):
            return value


def _generate(args: dict) -> str:
    """A credential the agent sets itself: made here, stored in the broker, never returned."""
    charset = str(args.get("charset") or "alphanumeric")
    if charset not in CHARSETS:
        return _fail(f"charset: {', '.join(CHARSETS)}")
    least = CHARSETS[charset][1]
    length = GENERATED_CHARS if args.get("length") is None else args["length"]
    if isinstance(length, bool) or not isinstance(length, int) or not least <= length <= MAX_GENERATED:
        return _fail(f"length: a number from {least} to {MAX_GENERATED} for {charset}")
    name, description, hosts, exec_ok = _entry(args)
    try:
        meta = _create(name, _random(charset, length), description, hosts, exec_ok, "generated")
    except SecretUnavailable as exc:
        more = (". To change a password, generate the new one under a new name, set it with secret_exec (old and "
                "new in env), check it, then switch to the new name" if "exists already" in str(exc) else "")
        return _fail(f"{name} was not stored: {exc}{more}")
    except _Unsure:
        return _fail(f"the vault did not answer, so {name} may be stored or not. Call secret_list: if it is listed, "
                     "use it; if not, generate it again.", state="unknown")
    return _ok(state="done", length=length, **_stored_view(meta))


# -- store: a value a service issues --------------------------------------------------------------

STORE_SCHEMA = {
    "type": "object",
    "description": (
        "Put a key or token the service issues straight into the vault under a new name; stdout or the reply is "
        "not shown. When a command fails, its stderr is: the key must be on stdout only. name, description, hosts, exec as in secret_request."),
    "properties": {
        "name": {"type": "string", "description": "a new name; an existing one is refused before anything runs"},
        "description": {"type": "string", "description": "what it is and how to revoke it"},
        "hosts": {"type": "array", "items": {"type": "string"}},
        "exec": {"type": "boolean"},
        "json_pointer": {"type": "string",
                         "description": "where the value stands in JSON output, e.g. /AccessToken or /data/0/key. "
                                        "Without it the whole output is the value."},
    },
    "required": ["name", "description"],
}


def _store_spec(args: dict) -> dict | None:
    """The checked `store` argument, or None. Asks the broker now whether the name is free: after the
    service has issued a key it is too late."""
    spec = args.get("store")
    if spec is None:
        return None
    if not isinstance(spec, dict):
        raise _Bad("store: an object with name, description, hosts and/or exec")
    name, description, hosts, exec_ok = _entry(spec)
    pointer = spec.get("json_pointer")
    if pointer is not None and (not isinstance(pointer, str) or not pointer.startswith("/")):
        raise _Bad("store.json_pointer: starts with /, e.g. /AccessToken")
    try:
        broker("secret_check", name=name, hosts=hosts, exec=exec_ok)
    except SecretUnavailable as exc:
        raise _Bad(f"nothing was run: {name} cannot be stored: {exc}") from None
    return {"name": name, "description": description, "hosts": hosts, "exec": exec_ok, "pointer": pointer}


def _at(text: str, pointer: str) -> str:
    try:
        node = json.loads(text)
    except ValueError:
        raise _Bad("the output is not JSON") from None
    except RecursionError:
        raise _Bad("the output is JSON nested too deeply") from None
    for part in pointer.split("/")[1:]:
        part = part.replace("~1", "/").replace("~0", "~")
        if isinstance(node, dict) and part in node:
            node = node[part]
        elif isinstance(node, list) and part.isascii() and part.isdigit() and len(part) < 10 and int(part) < len(node):
            node = node[int(part)]
        else:
            raise _Bad("the output has nothing at that json_pointer")
    if not isinstance(node, str):
        raise _Bad("the json_pointer does not lead to a string")
    return node


_MAYBE_ISSUED = ". Nothing was stored. If the service issued a credential, revoke it there before you repeat this."


def _store_output(spec: dict, raw: bytes, used: dict[str, str]) -> tuple[dict, str]:
    """Store what `raw` holds. The result's fields and the value (to scrub other output with)."""
    lost = " Nothing was stored. If the service issued a credential, revoke it there and repeat."
    try:
        text = raw.decode("utf-8")
        value = (_at(text, spec["pointer"]) if spec["pointer"] else text).strip("\r\n")
        if len(value.encode("utf-8", "replace")) > MAX_VALUE:
            raise _Bad(f"the value is larger than {MAX_VALUE} bytes")
        if any("\ud800" <= c <= "\udfff" for c in value) or "\0" in value:
            raise _Bad("the value has characters that are not text")
        with _known_lock:
            stored = dict(_known.get(_home(), {}))
        try:  # what this process masks, less the entries deleted since: those may come back
            listed = {s.get("name") for s in broker("secret_list") or []}
            stored = {n: v for n, v in stored.items() if n in listed}
        except SecretUnavailable:
            pass  # then all of them: an issued key is not lost over a list
        if any(form in value for v in (stored | used).values() for form in _forms(v)):
            # an echo of a stored secret, in a form the masking knows: it would get a second name with other uses
            raise _Bad("the output contains a secret that is stored already")
        meta = _create(spec["name"], value, spec["description"], spec["hosts"], spec["exec"], "captured")
    except UnicodeDecodeError:
        return {"success": False, "error": "the output is not text." + lost}, ""
    except (_Bad, SecretUnavailable) as exc:
        return {"success": False, "error": f"{exc}." + lost}, ""
    except _Unsure:
        return {"success": False, "state": "unknown", "error": (
            f"the vault did not answer, so {spec['name']} may be stored or not. Call secret_list: if it is listed, use "
            "it; if not, revoke the credential at the service and repeat.")}, value
    # the size, so a wrong capture (a usage text, two lines) shows without showing the value
    return {"success": True, "characters": len(value), "lines": value.count("\n") + 1, **_stored_view(meta)}, value


def _without(text: str, hidden: bytes) -> str:
    """`text` without the lines that share 8 characters in a row with `hidden` (what a command printed
    for the vault), wherever a trace or a curl -v repeats them."""
    if len(hidden) > 1024 * 1024:
        return "[not shown: stdout was too large to compare it with]"
    body = hidden.decode("utf-8", "replace")
    parts = {body[i:i + 8] for i in range(len(body) - 7)}
    return "\n".join("[line not shown: it repeats a part of stdout]"
                     if any(line[i:i + 8] in parts for i in range(len(line) - 7)) else line
                     for line in text.split("\n"))


def _ask(args: dict) -> str:
    name, description, hosts, exec_ok = _entry(args)
    try:  # before the owner types anything: the broker would refuse it afterwards
        made = any(s.get("name") == name and s.get("via") in ("generated", "captured") for s in broker("secret_list") or [])
    except SecretUnavailable as exc:
        return _fail(str(exc))
    if made:
        return _fail(f"{name} is a secret you made, and the vault holds its only copy; ask under another name")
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
        if action == "generate":
            return _generate(args)
        if action in ("wait", "cancel") and not common.ID_RE.match(rid):
            return _fail("request_id: the 32-character id ask returned")
        if action == "wait":
            return _wait(rid, int(args.get("timeout_seconds") or 300))
        if action == "cancel":
            return _cancel(rid)
    except (common.RequestError, _Bad) as exc:
        return _fail(str(exc))
    except (TypeError, ValueError, OSError) as exc:
        return _fail(f"{type(exc).__name__}: {exc}")
    return _fail("action must be ask, generate, wait or cancel")


# -- secret_list ---------------------------------------------------------------------------------

LIST_SCHEMA = {
    "name": "secret_list",
    "description": ("List the secrets in your vault (names, descriptions, allowed hosts, exec, last use; never values). "
                    "via: chat or link = your owner gave it; generated or captured = you made or stored it; agent = "
                    "a program of yours stored it; import = root did. Check here before asking for a key again."),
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
        "the body). Allowed only to the hosts stored with that secret; redirects are not followed; "
        "the value is masked in the reply. Returns status, headers and the body (text, cut at ~48 KB unless "
        "save_to is given). store: put a key the reply issues into the vault instead of showing the reply; "
        "an error reply (4xx, 5xx) stores nothing and is shown."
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
            "store": STORE_SCHEMA,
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
    save_to = str(args.get("save_to") or "").strip()
    try:
        store = _store_spec(args)
    except _Bad as exc:
        return _fail(str(exc))
    if store and save_to:
        return _fail("store and save_to exclude each other: with store the reply is not written anywhere")
    try:
        values = {n: resolve(n, "http", host) for n in names}
    except SecretUnavailable as exc:
        return _fail(str(exc))
    if any(re.search(r"[\x00-\x1f\x7f]", v) for v in values.values()):
        return _fail("a secret with line breaks or control characters cannot go into an HTTP request; use secret_exec")
    timeout = max(1, min(300, int(args.get("timeout_seconds") or 60)))
    try:
        return _http_send(method, url, headers, body, values, timeout, save_to, store)
    except Exception as exc:  # never an exception's text: it may quote a header or URL
        return _fail(f"request failed ({type(exc).__name__})" + (_MAYBE_ISSUED if store else ""))


def _http_send(method, url, headers, body, values, timeout, save_to, store) -> str:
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
                        return _fail(f"the response is larger than {MAX_RESPONSE // (1024 * 1024)} MB"
                                     + (_MAYBE_ISSUED if store else ""))
                status, resp_headers = resp.status_code, dict(resp.headers)
            finally:
                resp.close()
    except httpx.HTTPError as exc:
        return _fail(scrub(f"request failed: {type(exc).__name__}: {exc}", values) + (_MAYBE_ISSUED if store else ""))
    if store and 200 <= status < 300:
        fields, _value = _store_output(store, data, values)
        # no body and no headers: they may carry the value, or another one next to it
        return json.dumps({"status": status, **fields, "body": "[not shown: store was set]"})
    text = scrub(data.decode("utf-8", "replace"), values)
    shown_headers = {k: scrub(v, values) for k, v in resp_headers.items()
                     if k.lower() in ("content-type", "content-length", "location", "retry-after", "date",
                                      "x-ratelimit-remaining", "x-2fa-approval", "x-2fa-approval-result",
                                      "link", "etag")}
    out = {"status": status, "headers": shown_headers}
    if 300 <= status < 400 and "location" in resp_headers:
        out["note"] = "redirect not followed (a secret never leaves its approved host)"
    if store:
        out["not_stored"] = f"nothing was stored: status {status}"
        if status < 400:  # a redirect often carries the token itself
            shown_headers.pop("link", None)
            if "location" in shown_headers:
                to = urllib.parse.urlsplit(resp_headers["location"])
                shown_headers["location"] = f"{to.scheme}://{to.hostname}/..." if to.hostname else "[a path, not shown]"
            text = "[not shown: store was set]"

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
        "secret_http header (only secrets stored with exec). env maps variable names to secret "
        "names, e.g. {\"WISE_TOKEN\": \"wise-api-token\"}; the command reads $WISE_TOKEN. The value is masked "
        "in the output. Never print it or send it anywhere but the service it is for. store: the command prints "
        "a key the service just issued, and stdout goes into the vault instead of to you (env may then be empty)."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "command": {"type": "string"},
            "env": {"type": "object", "additionalProperties": {"type": "string"}},
            "store": STORE_SCHEMA,
            "workdir": {"type": "string"},
            "timeout_seconds": {"type": "integer", "description": "default 120, at most 1800"},
        },
        "required": ["command"],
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


def _denied(command: str) -> str | None:
    """The terminal tool's own command check (hardline floor, approvals mode); why not, or None."""
    from approval.gate import check_all_command_guards
    from tools.terminal_tool import _get_approval_callback
    verdict = check_all_command_guards(command, "local", approval_callback=_get_approval_callback())
    if verdict.get("approved"):
        return None
    return str(verdict.get("message") or f"command not approved: {verdict.get('description') or 'flagged'}")[:600]


def handle_exec(args: dict, **_kwargs) -> str:
    command = str(args.get("command") or "")
    env_map = args.get("env") or {}
    if not command.strip():
        return _fail("command: required")
    if not isinstance(env_map, dict) or not (env_map or args.get("store")):
        return _fail("env: {\"VAR\": \"secret-name\"}, at least one")
    for var, name in env_map.items():
        if not ENV_RE.match(str(var)) or not NAME_RE.match(str(name)):
            return _fail(f"env: {str(var)[:40]!r} -> {str(name)[:40]!r}: VAR in A-Z0-9_, secret name in a-z0-9-")
        if str(var) in ("PATH", "HOME", "SHELL", "BASH_ENV", "ENV", "PYTHONPATH") or str(var).startswith(("LD_", "HERMES_")):
            return _fail(f"env: {var} cannot be set this way")
    # generate gives an agent an exec secret without its owner, so this must not be a way around the
    # approvals of the terminal tool: the same check
    denied = _denied(command)
    if denied:
        return _fail(denied)
    try:
        store = _store_spec(args)
    except _Bad as exc:
        return _fail(str(exc))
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
    if store:
        if rc == 0:
            fields, value = _store_output(store, out, by_name)
        else:
            value, fields = "", {"success": False, "error": (
                f"exit code {rc}: nothing was stored, and stdout is not shown because it may hold a credential. If the "
                "service issued one, revoke it there and repeat.")}
        if rc == 0:  # also when nothing was stored: the key may be on stderr instead
            text_err = f"[not shown: {len(err)} bytes]" if err else ""
        else:
            text_err = scrub(err.decode("utf-8", "replace"), by_name | ({store["name"]: value} if value else {}))
        return json.dumps({"exit_code": rc, **fields, "stdout": "[not shown: store was set]",
                           "stderr": _without(text_err[-8192:], out)})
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
