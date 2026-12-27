"""The generic-secret tools against the real SecretStore (./default.nix).

usage: test.py <modules/core> <modules/vault-request>
"""
import base64
import importlib
import json
import sys
import tempfile
import threading
import types
from pathlib import Path

core, pages = sys.argv[1:]
plugin = pages + "/plugin"
sys.path[:0] = [core, pages]
import vault_secrets as vs  # noqa: E402

package = types.ModuleType("plug")
package.__path__ = [plugin]
sys.modules["plug"] = package
tools = importlib.import_module("plug.secret_tools")

store = vs.SecretStore(Path(tempfile.mkdtemp()) / "secrets")
state = {"lost": 0, "busy": 0, "down": False, "nolist": False, "ops": [],
         "refusal": "too many open requests from this process"}


def broker(op, **a):
    """core/vault-broker.py's secret operations, without the socket and the peer checks."""
    state["ops"].append(op)
    if state["down"]:
        raise tools.SecretUnavailable("the vault broker is not reachable (ConnectionRefusedError)")
    try:
        if op == "secret_list":
            if state["nolist"]:
                raise tools.SecretUnavailable("the vault broker is not reachable (ConnectionResetError)")
            return store.list()
        if op == "secret_check":
            return store.check_new(a["name"], a["hosts"], a["exec"])
        if op == "secret_resolve":
            value, meta = store.resolve(a["name"], a["use"], a["host"])
            return {"value": value, "meta": meta}
        assert op == "secret_create", op
        if state["busy"] and state["lost"] == 0:
            state["busy"] -= 1
            raise tools.SecretUnavailable(state["refusal"])
        meta = store.create(a["name"], a["value"], a["description"], a["hosts"], a["exec"], a["via"], a["put_id"])
    except vs.SecretError as exc:
        raise tools.SecretUnavailable(str(exc)) from None
    if state["lost"]:
        state["lost"] -= 1
        raise tools.SecretUnavailable("the vault broker is not reachable (TimeoutError)")
    return meta


tools.broker, tools.available = broker, lambda: True
tools.time = types.SimpleNamespace(sleep=lambda s: None, monotonic=tools.time.monotonic)


def value_of(name):
    return next((r["value"] for r in store.read() if r["name"] == name), None)


def gen(**k):
    raw = tools.handle_request({"action": "generate", "description": "d", **k})
    value = value_of(str(k.get("name")))
    out = json.loads(raw)
    if out["success"]:
        assert value and value not in raw, "generate returned the value"
    return out


def run(command, **k):
    raw = tools.handle_exec({"command": command, **k})
    return json.loads(raw), raw


def refused(out, text):
    assert not out["success"] and text in out["error"], out


# -- generate
assert gen(name="plain", exec=True)["length"] == 40
assert len(value_of("plain")) == 40 and value_of("plain").isalnum()
for charset, length in (("alphanumeric", 16), ("symbols", 16), ("hex", 32), ("symbols", 128)):
    for i in range(20):
        name = f"g-{charset}-{length}-{i}"
        assert gen(name=name, exec=True, charset=charset, length=length)["success"]
        value = value_of(name)
        assert len(value) == length and value[0].isalnum(), (charset, length)
        assert all(any(c in value for c in cls) for cls in tools.CHARSETS[charset][0]), charset
        store.remove(name)
for bad in ({"length": 15}, {"length": 129}, {"length": "40"}, {"length": True}, {"length": 20.0},
            {"charset": "hex", "length": 31}, {"charset": "digits"}):
    assert not gen(name="bad", exec=True, **bad)["success"], bad
for bad in ("false", "true", 1, 0, []):
    refused(gen(name="bad", exec=bad, hosts=["api.test"]), "boolean")
refused(gen(name="bad"), "hosts")
assert value_of("bad") is None

# -- the limits hold, the owner's value and the first value stay
assert gen(name="web", hosts=["https://api.test/x"])["hosts"] == ["api.test"]
for use, host in (("exec", ""), ("http", "evil.test")):
    try:
        store.resolve("web", use, host)
        raise AssertionError((use, host))
    except vs.SecretError:
        pass
store.resolve("web", "http", "api.test")
store.put("owner-token", "OWNER-VALUE-123456", "d", ["api.test"], False, "chat")
before = value_of("plain")
refused(gen(name="plain", exec=True), "exists already")
refused(gen(name="owner-token", exec=True), "exists already")
assert value_of("plain") == before and value_of("owner-token") == "OWNER-VALUE-123456"
try:
    store.put("plain", "x" * 20, "d", [], True, "agent")
    raise AssertionError("a put replaced the only copy")
except vs.SecretError:
    pass

refused(json.loads(tools.handle_request({"action": "ask", "name": "plain", "description": "d", "exec": True})), "only copy")

# -- a race: one wins, the record is the winner's
for i in range(20):
    results, gate = [], threading.Barrier(4)

    def racer():
        gate.wait()
        results.append(json.loads(tools.handle_request(
            {"action": "generate", "name": f"race-{i}", "description": "d", "exec": True})))

    threads = [threading.Thread(target=racer) for _ in range(4)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    assert sorted(r["success"] for r in results) == [False, False, False, True], results
    assert tools._known[tools._home()][f"race-{i}"] == value_of(f"race-{i}"), "the masked value is not the stored one"

# -- a lost reply is settled by the broker; an unreachable one is not called "not stored"
state["lost"] = 2
assert gen(name="lost", exec=True)["success"] and state["ops"][-3:] == ["secret_create"] * 3
state["lost"] = 3
out = gen(name="lost-too", exec=True)
assert out["state"] == "unknown" and "secret_list" in out["error"] and "was not stored" not in out["error"], out
assert value_of("lost-too")
state.update(lost=1, busy=1)  # lost, then a refusal that says nothing about the first try
assert gen(name="lost-busy", exec=True)["success"]
state.update(lost=1, busy=9)
assert gen(name="lost-busier", exec=True)["state"] == "unknown" and value_of("lost-busier")
for i, refusal in enumerate(("too many open requests from this process", "request too slow", "timed out",
                             "only the agent's gateway or dashboard process may do this")):
    state.update(lost=0, busy=1, refusal=refusal)
    assert gen(name=f"busy-{i}", exec=True)["success"], refusal
state.update(busy=9)
refused(gen(name="busier", exec=True), "was not stored")
state.update(busy=0)
state["down"] = True
assert gen(name="down", exec=True)["state"] == "unknown"
state["down"] = False
assert value_of("down") is None
try:
    store.create("lost", "z" * 20, "d", [], True, "generated", "1" * 32)
    raise AssertionError("another put_id replaced a record")
except vs.SecretError:
    pass

# -- store on secret_exec
spec = {"name": "issued", "description": "d", "exec": True}
out, raw = run("printf 'issued-value-%s' 0123456789", store=spec)
assert out["success"] and out["characters"] == 23 and value_of("issued") == "issued-value-0123456789", out
assert "issued-value" not in raw
marker = Path(tempfile.mkdtemp()) / "ran"
out, _ = run(f"touch {marker}; echo another-value", store=spec)
refused(out, "nothing was run")
assert not marker.exists() and value_of("issued") == "issued-value-0123456789"
out, raw = run("""echo '{"data": [{"key": "json-value-0123456789"}], "other": "second-value-987654"}'; echo json-value-0123456789 >&2""",
               store={**spec, "name": "pointed", "json_pointer": "/data/0/key"})
assert out["success"] and value_of("pointed") == "json-value-0123456789", out
assert "json-value" not in raw and "second-value" not in raw
# a trace that repeats stdout in another shape, stored or not
for i, end in enumerate(("", "; exit 4")):
    out, raw = run("echo '{\"key\": \"trace-value-0123456789\", \"u\": \"access_token=other/value+98765\"}'; "
                   "echo '> token=trace-value-0123456789&x' >&2; echo other/value+98765 >&2; echo plain note >&2" + end,
                   store={**spec, "name": f"trace-{i}", "json_pointer": "/key"})
    assert out["success"] is (not end) and "trace-value" not in raw and "other/value" not in raw, raw
    assert ("plain note" in out["stderr"]) is bool(end), out
out, raw = run("echo id-0123456789; echo only-on-stderr-0123 >&2", store={**spec, "name": "trace-only"})
assert out["success"] and "only-on-stderr" not in raw, raw
for i, (command, pointer) in enumerate((
        ("echo '{\"key\": \"wrong-place-0123456789\"}'; echo wrong-place-0123456789 >&2", "/nope"),
        ("echo '{\"key\": 1234567890123}'", "/key"), ("echo wrong-place-0123456789", "/key"), ("echo '[\"wrong-place-0123456789\"]'", "/" + "9" * 5000),
        ("echo wrong-place-0123456789; echo wrong-place-0123456789 >&2; exit 3", None),
        ("printf '\\377\\376wrong-place'", None), ("head -c 300000 /dev/zero | tr '\\0' x", None),
        ("echo '{\"key\": \"wrong-place\\ud800-0123456789\"}'; echo note >&2", "/key"),
        ("head -c 200000 /dev/zero | tr '\\0' '['", "/key"), ("true", None), ("echo short", None))):
    out, raw = run(command, store={**spec, "name": f"none-{i}", **({"json_pointer": pointer} if pointer else {})})
    assert not out["success"] and "evoke" in out["error"], (command, out)
    assert "wrong-place" not in raw.replace("command", ""), raw
    assert value_of(f"none-{i}") is None
for bad in ({"exec": "false"}, {"exec": False}, {"name": "UPPER CASE"}, {"description": ""}, {"json_pointer": "key"}):
    out, _ = run(f"touch {marker}", store={**spec, "name": "bad-spec", **bad})
    assert not out["success"] and not marker.exists(), bad
refused(run("echo x")[0], "env")
# a stored secret gets no second name, in no encoding the masking knows
for command in ('printf %s "$PW"', 'printf "Bearer %s" "$PW"', 'printf %s "$PW" | base64 -w0'):
    refused(run(command, env={"PW": "plain"}, store={**spec, "name": "second"})[0], "stored already")
refused(run("printf %s xOWNER-VALUE-123456", store={**spec, "name": "second"})[0], "contains the stored secret")
assert value_of("second") is None
# a part of one is no refusal: it would let the agent guess a value piece by piece
assert run("printf OWNER-VALUE-1", store={**spec, "name": "part"})[0]["success"]
# exit code 0 but nothing to store: the key may be on stderr
for i, (command, pointer) in enumerate((("true", None), ("echo ok", None), ("echo '{\"key\": 1}'", "/key"))):
    out, raw = run(command + "; echo only-on-stderr-0123 >&2",
                   store={**spec, "name": f"empty-{i}", **({"json_pointer": pointer} if pointer else {})})
    assert not out["success"] and out["exit_code"] == 0 and "only-on-stderr" not in raw, raw
# a failed list does not lose an issued key
state["nolist"] = True
assert run("printf listless-0123456789", store={**spec, "name": "listless"})[0]["success"]
refused(run('printf %s "$PW" | base64 -w0', env={"PW": "plain"}, store={**spec, "name": "second"})[0], "stored already")
echo = base64.b64encode(before.encode()).decode()  # not in env: only the masking knows it
refused(run(f"printf %s {echo}", store={**spec, "name": "second"})[0], "stored already")
state["nolist"] = False
# an entry deleted since is not "stored already": a service may give the same key again
for i in range(2):
    assert run("printf again-value-0123456789", store={**spec, "name": "again"})[0]["success"], i
    assert store.remove("again")
# without store: as before
out, raw = run('echo "raw=$PW"', env={"PW": "plain"})
assert out["success"] and "raw=«secret»plain" in out["stdout"] and before not in raw, out

# -- secret_exec obeys the terminal tool's command check
tools._denied, denied = lambda command: "no: " + command, tools._denied
refused(run("true", env={"PW": "plain"})[0], "no: true")
tools._denied = denied
assert tools._denied("true") is None and tools._denied("rm -rf /"), "the hardline floor is not asked"

# -- store on secret_http
import httpx  # noqa: E402

replies = {"/keys": (201, {"key": "http-value-0123456789"}), "/no": (403, {"error": "denied"}),
           "/echo": (200, {"key": "OWNER-VALUE-123456"}), "/moved": (302, {"key": "http-moved-0123456789"})}


def answer(request):
    if request.url.path == "/slow":
        raise httpx.ReadTimeout("timed out")
    status, body = replies[request.url.path]
    return httpx.Response(status, json=body, headers={"location": "https://api.test/http-moved-0123456789?key=x#t",
                                                    "link": "<https://api.test/x?t=http-moved-0123456789>"})


client = httpx.Client
httpx.Client = lambda **k: client(transport=httpx.MockTransport(answer))


def http(path, name, **k):
    raw = tools.handle_http({"method": "POST", "url": "https://api.test" + path,
                             "headers": {"Authorization": "Bearer {{secret:owner-token}}"},
                             "store": {"name": name, "description": "d", "hosts": ["api.test"], "json_pointer": "/key"}, **k})
    return json.loads(raw), raw


out, raw = http("/keys", "from-http")
assert out["success"] and out["status"] == 201 and value_of("from-http") == "http-value-0123456789", out
assert "http-value" not in raw
refused(http("/keys", "from-http")[0], "nothing was run")
refused(http("/echo", "echoed")[0], "stored already")
out, _ = http("/no", "denied")
assert out["status"] == 403 and "nothing was stored" in out["not_stored"], out
out, raw = http("/moved", "moved")
assert out["status"] == 302 and "http-moved" not in raw and out["headers"]["location"] == "https://api.test/...", raw
refused(http("/slow", "slow")[0], "revoke it there")
refused(http("/keys", "both", save_to="/tmp/x")[0], "exclude")
assert value_of("echoed") is None and value_of("denied") is None and value_of("both") is None

# -- who may see what
for name, via in (("plain", "generated"), ("issued", "captured")):
    value, meta = store.reveal(name)
    assert value == value_of(name) and meta["via"] == via and "put_id" not in meta and "value" not in meta
try:
    store.reveal("owner-token")
    raise AssertionError("an owner's secret was shown")
except vs.SecretError:
    pass
for via in ("agent", "chat", "link", "import", ""):
    store.put("other-origin", "z" * 20, "d", [], True, via)
    try:
        store.reveal("other-origin")
        raise AssertionError(f"via={via!r} was shown")
    except vs.SecretError:
        pass

# -- the owner page: agent-chosen text and the value stay text
import os  # noqa: E402

os.environ.update(HERMES_VAULT_AGENT="alice", HERMES_VAULT_OWNER_URL="https://front.test",
                  HERMES_VAULT_BROKER_SOCKET="/nonexistent", STATE_DIRECTORY=tempfile.mkdtemp())
import owner  # noqa: E402

owner.FORM_KEY = b"k" * 32
evil = '"></textarea></td><script>alert(1)</script>'
for value in (evil, "line\n" + evil):
    body, nonce = owner.secret_reveal_page({"name": evil, "description": evil, "value": value})
    text = body.decode()
    assert "<script>alert" not in text and text.count("&lt;script&gt;alert(1)") == 3 and nonce in text, text
row = {"name": evil, "description": evil, "hosts": [evil], "exec": True, "via": evil, "revealable": True}
assert "<script>" not in owner.secrets_section("alice", [{"store": "home", "title": evil, "secrets": [row]}])
assert "<script>" not in owner.secret_confirm_page("alice", "home", evil, True).decode()
for only_copy in (True, False):
    assert ("only copy" in owner.secret_confirm_page("alice", "home", "x", only_copy).decode()) is only_copy

# -- the link page: what is stored with exec is what the owner was warned about
import service  # noqa: E402


def request(exec_ok):
    return {"label": "x", "reason": "r", "hermes_home": "/h", "secret": {"hosts": ["api.test"], "exec": exec_ok}}


assert "commands" in service._secret_uses(request(True))
for odd in (1, "false", "true", [1], None, False):
    assert "commands" not in service._secret_uses(request(odd)), odd
    assert service._shown(request(odd)) != service._shown(request(True)), f"exec={odd!r} can turn into true unseen"
print("secret-tools: ok")
