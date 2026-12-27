"""The vault broker of one agent account (./vault-broker.nix): owns the agent's hermes vault.

Runs as a dynamic user of its own with its state in /var/lib/private (0700 root): the agent's
uid cannot read the key or the ciphertext. Socket-activated on /run/hermes-vault/<agent>.sock
(root's directory and socket, 0666: any uid may connect, this server decides). Requests are one
JSON line per connection, `{op, home, ...}`; the reply is one JSON object.

Who may do what (SO_PEERCRED, checked on every request, never the socket's mode):
  - only the agent's uid, anything else is refused;
  - list_items, get_meta, has_items, add_item, remove_item: any process of the agent (the CLI,
    the vault-request page, the desktop app's methods, browser_vault create_login);
  - resolve_secret (the values): only the main process of the agent's gateway or dashboard unit
    (or another unit the host names in BROKER_FILL_UNITS), checked against systemd's MainPID per
    request, and the connecting process pinned with a pidfd so a recycled pid cannot pass. A
    terminal command, a script, a kernel, a cron worker is another process and is refused.
  - preapproval_consume (an owner pre-approval root recorded with hermes-vault-preapprove, in place of a
    card fill's confirmation): only the fill's process, like resolve_secret; matched and used up here
    (agent/vault_preapproval.py), never created or listed through this socket.
  - no operation returns the key or exports the store.
  - generic secrets (./vault_secrets.py: an API key, a token; name, description, the hosts it may
    be sent to, whether a command may get it): secret_put, secret_list, secret_remove for any
    process of the agent (a put replaces value and uses together, so nobody widens where an
    existing value may go without entering the value again); secret_resolve only for the fill
    processes above, and only for a use the record allows (an https request to one of its hosts,
    or a command's environment when exec is allowed), capped per hour, every one logged; root's
    secret_import (moving a hand-kept token in). The owner page lists, renames and removes them.
    secret_create (a value the agent's gateway generated or captured) only from the gateway's or
    dashboard's main process, create-only under the store's lock, repeatable by its put_id when a
    reply was lost; secret_check asks, from the same processes, whether a name is free. Of these, and only these, the owner
    page may read the value (owner_secret_reveal: audited, in the hourly cap of the reveals); a
    secret the owner gave is never shown, and a put never replaces one the agent made.
  - owner_list, owner_reveal, owner_remove (the owner's vault page, ../vault-request/owner.py):
    only the main process of BROKER_OWNER_UNIT (a unit of its own with a dynamic uid, behind the
    front door's sign-in), checked and pinned like a fill. Never any process of the agent. The
    list shows metadata and a card's brand and last 4 only; a reveal gives a login's name and
    password, nothing of a card or address; every reveal and remove is an audit line in this
    unit's journal (ids, never a value), and reveals are capped per hour.

`home` names whose vault: the agent's home (BROKER_AGENT_HOME), one of its profiles/<name>, or
another home of the account (kept apart, at most MAX_HOMES). The store per home is hermes' own
VaultStore (agent/vault_store.py) on files under $STATE_DIRECTORY, same format as before.

Every resolve, add and remove is logged (op, item id, kind, label, the peer's unit); never a value.
Resolves are capped per hour (logins and cards+addresses separately), so a harvest is slow and
visible. Each request has 10 s from connect to reply; at most 4 open requests per process, 32 in all
(a deliberate flood from many processes of the agent can still delay its own fills: visible, and
nothing leaks).
"""
from __future__ import annotations

import collections
import hashlib
import json
import os
import re
import socket
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

STATE = Path(os.environ["STATE_DIRECTORY"].split(":")[0])
AGENT = os.environ["BROKER_AGENT"]
AGENT_UID = int(os.environ["BROKER_AGENT_UID"])
AGENT_HOME = os.path.normpath(os.environ["BROKER_AGENT_HOME"])
FILL_UNITS = [u for u in os.environ.get("BROKER_FILL_UNITS", "").split() if u]
OWNER_UNIT = os.environ.get("BROKER_OWNER_UNIT", "").strip()
SYSTEMCTL = os.environ.get("BROKER_SYSTEMCTL", "systemctl")
LIMITS = {"login": int(os.environ.get("BROKER_LOGIN_RESOLVES_PER_HOUR", "60")),
          "card": int(os.environ.get("BROKER_CARD_RESOLVES_PER_HOUR", "30")),
          # an API token is used per request: a script paging through statements makes hundreds
          "secret": int(os.environ.get("BROKER_SECRET_RESOLVES_PER_HOUR", "600")),
          "owner": int(os.environ.get("BROKER_OWNER_REVEALS_PER_HOUR", "30"))}
MAX_REQUEST = 64 * 1024
MAX_IMPORT = 8 * 1024 * 1024  # root's migration request
MAX_SECRET = 8 * 1024
MAX_ITEMS = 1000
MAX_HOMES = 32
MAX_CONNECTIONS = 32
MAX_PER_PID = 4  # a slow or flooding process cannot take every slot from the gateway
TIMEOUT = 10.0  # per request, start to reply
SO_PEERPIDFD = getattr(socket, "SO_PEERPIDFD", 77)
PROFILE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")

# hermes' config loader reads $HERMES_HOME/config.yaml (vault.key_storage): an empty home of ours.
os.environ["HERMES_HOME"] = str(STATE / "config-home")

from agent.vault_store import VaultError, VaultStore  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
import vault_items  # noqa: E402
import vault_secrets  # noqa: E402
from agent import vault_preapproval  # noqa: E402  (hermes-vault-owner-preapproval.patch)


class Refused(Exception):
    """A refusal the client may see (no values, no paths of ours)."""


def log(msg: str, level: int = 6) -> None:
    print(f"<{level}>{msg}", flush=True)


def home_key(home: str) -> str:
    """The store directory for a home: `home`, `profiles/<name>`, or `other/<digest>`."""
    if not isinstance(home, str) or not home.startswith("/") or "\0" in home or len(home) > 4096:
        raise Refused("bad home")
    home = os.path.normpath(home)
    if home == AGENT_HOME:
        return "home"
    parent, name = os.path.split(home)
    if parent == os.path.join(AGENT_HOME, "profiles") and PROFILE_RE.match(name):
        return f"profiles/{name}"
    key = "other/" + hashlib.sha256(home.encode()).hexdigest()[:32]
    if not (STATE / key).exists():
        others = STATE / "other"
        if others.is_dir() and sum(1 for _ in others.iterdir()) >= MAX_HOMES:
            raise Refused("too many vault homes for this account")
    return key


def store_for(home: str) -> tuple[str, VaultStore]:
    key = home_key(home)
    return key, VaultStore(base_dir=STATE / key / "vault", direct=True)


def peer_of(conn: socket.socket) -> tuple[int, int]:
    pid, uid, _gid = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED,
                                                        struct.calcsize("3i")))
    return pid, uid


def main_pid(unit: str) -> int:
    try:
        out = subprocess.run([SYSTEMCTL, "show", "-P", "MainPID", unit], capture_output=True, text=True,
                             timeout=5, check=False)
        return int(out.stdout.strip() or 0)
    except (OSError, subprocess.SubprocessError, ValueError):
        return 0


def pidfd_pid(fd: int) -> int:
    """The pid a pidfd refers to now: -1 once that process is gone (its pid may be reused)."""
    with open(f"/proc/self/fdinfo/{fd}") as f:
        for line in f:
            if line.startswith("Pid:"):
                return int(line.split()[1])
    return -1


def main_process_of(conn: socket.socket, pid: int, units: list[str], refusal: str) -> str:
    """The unit (of `units`) whose main process this peer is, or Refused(refusal). Pinned by a
    pidfd taken from the connection: the pid is compared with systemd's MainPID, then the pidfd
    must still name that pid (the connecting process is alive, so the pid was not recycled in
    between)."""
    try:
        pidfd = struct.unpack("i", conn.getsockopt(socket.SOL_SOCKET, SO_PEERPIDFD, 4))[0]
    except OSError:
        raise Refused("this kernel gives no peer pidfd; values are not handed out") from None
    try:
        unit = next((u for u in units if u and pid > 0 and main_pid(u) == pid), None)
        if unit is None or pidfd_pid(pidfd) != pid:
            raise Refused(refusal)
        return unit
    finally:
        os.close(pidfd)


def filling_unit(conn: socket.socket, pid: int) -> str:
    return main_process_of(
        conn, pid, [f"hermes-agent-{AGENT}.service", f"hermes-dashboard-{AGENT}.service", *FILL_UNITS],
        "values go only to the agent's gateway or dashboard process, for a fill; "
        "not to a terminal command, a script or a worker")


_rate_lock = threading.Lock()
_resolves: dict[str, collections.deque] = {g: collections.deque() for g in LIMITS}


def take_resolve(kind: str, group: str | None = None) -> None:
    group = group or ("login" if kind == "login" else "card")
    now = time.monotonic()
    with _rate_lock:
        q = _resolves[group]
        while q and now - q[0] > 3600:
            q.popleft()
        if len(q) >= LIMITS[group]:
            what = "password reveals" if group == "owner" else f"{group} fills"
            raise Refused(f"too many {what} this hour ({LIMITS[group]}); try again later")
        q.append(now)


def import_items(key: str, store: VaultStore, items: object) -> list[str]:
    """The migration's merge (root only): legacy records whose ids the store lacks, ids and
    fields kept as they were. Returns every id the store holds afterwards."""
    if not isinstance(items, list) or len(items) > MAX_ITEMS:
        raise Refused("bad import")
    with store._locked():
        have = store._read_all()
        ids = {r.get("id") for r in have}
        # the same shape and quotas as add_item: the agent can plant a legacy vault
        added = [r for r in items if isinstance(r, dict) and isinstance(r.get("id"), str)
                 and re.fullmatch(r"vault_[0-9a-f]{1,32}", r["id"])
                 and r.get("kind") in ("login", "payment", "address") and r["id"] not in ids
                 and isinstance(r.get("secret"), dict) and len(json.dumps(r)) <= MAX_SECRET + 1024]
        if len(have) + len(added) > MAX_ITEMS:
            raise Refused(f"the vault would hold more than {MAX_ITEMS} items")
        if added:
            store._write_all(have + added)
        held = [r.get("id") for r in store._read_all()]
    log(f"import home={key} added={len(added)} held={len(held)}")
    return held


def owner_store(key: object) -> tuple[str, VaultStore]:
    """An existing store by its key (`home`, `profiles/<p>`, `other/<digest>`); never makes one."""
    key = str(key or "")
    if not vault_items.STORE_RE.match(key) or key not in vault_items.store_keys(STATE):
        raise Refused("no such vault")
    return key, VaultStore(base_dir=STATE / key / "vault", direct=True)


def secrets_of(key: str) -> vault_secrets.SecretStore:
    return vault_secrets.SecretStore(STATE / key / "secrets")


def _put_origin(conn: socket.socket, pid: int, claimed: str) -> str:
    """Who entered a secret, as far as the broker can tell (the audit trail, the owner page): "chat"
    only from the gateway/dashboard main process, "link" only from the vault-request page's unit;
    any other process of the agent is "agent", whatever it claims."""
    units = {"chat": [f"hermes-agent-{AGENT}.service", f"hermes-dashboard-{AGENT}.service"],
             "link": [f"hermes-vault-request-{AGENT}.service"]}
    if claimed in units:
        try:
            main_process_of(conn, pid, units[claimed], "")
            return claimed
        except Refused:
            pass
    return "agent"


def handle_secret(conn: socket.socket, req: dict, pid: int, uid: int) -> object:
    """Generic secrets (./vault_secrets.py). The caller's uid is checked by handle() first."""
    op = req["op"]
    if op == "secret_import":  # root names the store: the agent's home or one of its profiles (by name)
        key = str(req.get("store") or "")
        if key != "home" and not (key.startswith("profiles/") and PROFILE_RE.match(key.split("/", 1)[1])):
            raise Refused("store: home or profiles/<name>")
    else:
        key = home_key(str(req.get("home") or ""))
    store = secrets_of(key)
    if op in ("secret_check", "secret_create"):
        # secret_check too: whoever may not store must learn it before a service has issued the key
        main_process_of(conn, pid, [f"hermes-agent-{AGENT}.service", f"hermes-dashboard-{AGENT}.service"],
                        "only the agent's gateway or dashboard process may do this")
    if op == "secret_check":
        return store.check_new(str(req.get("name") or ""), vault_secrets.check_hosts(req.get("hosts")), req.get("exec"))
    if op == "secret_create":
        via = str(req.get("via") or "")
        if via not in vault_secrets.REVEALABLE:
            raise Refused("via: generated or captured")
        name = vault_secrets.check_name(req.get("name"))
        try:
            meta = store.create(name, req.get("value"), str(req.get("description") or ""),
                                vault_secrets.check_hosts(req.get("hosts")), req.get("exec"), via, req.get("put_id"))
        except vault_secrets.SecretError as exc:
            log(f"REFUSED secret-create {name} home={key} via={via} pid={pid}: {vault_items.safe(str(exc)[:60])}", 4)
            raise
        log(f"secret-create {meta['name']} home={key} hosts={vault_items.safe(','.join(meta['hosts']) or '-')} "
            f"exec={int(meta['exec'])} via={via} pid={pid} uid={uid}", 5)
        return meta
    if op in ("secret_put", "secret_import"):
        via = "import" if op == "secret_import" else _put_origin(conn, pid, str(req.get("via") or ""))
        meta = store.put(str(req.get("name") or ""), req.get("value"), str(req.get("description") or ""),
                         vault_secrets.check_hosts(req.get("hosts")), req.get("exec"), via)
        log(f"secret-put {vault_secrets.check_name(meta['name'])} home={key} hosts="
            f"{vault_items.safe(','.join(meta['hosts']) or '-')} exec={int(meta['exec'])} "
            f"via={vault_items.safe(meta['via'])} pid={pid} uid={uid}", 5)
        return meta
    if op == "secret_list":
        return store.list()
    if op == "secret_remove":
        name = vault_secrets.check_name(req.get("name"))
        removed = store.remove(name)
        log(f"secret-remove {name} home={key} pid={pid} removed={removed}", 5)
        return removed
    # secret_resolve: the value, into the gateway's own request or command only
    name = vault_secrets.check_name(req.get("name"))
    use = str(req.get("use") or "")
    host = str(req.get("host") or "").lower()
    try:
        # only the agent's own gateway or dashboard: not the browser-fill helpers (BROKER_FILL_UNITS)
        unit = main_process_of(conn, pid, [f"hermes-agent-{AGENT}.service", f"hermes-dashboard-{AGENT}.service"],
                               "secrets go only to the agent's gateway or dashboard process")
    except Refused:
        global _refusal_logged
        if time.monotonic() - _refusal_logged > 10:
            _refusal_logged = time.monotonic()
            log(f"REFUSED secret-resolve {name} home={key} pid={pid} (not the gateway or dashboard)", 4)
        raise
    take_resolve("secret", "secret")
    try:
        value, meta = store.resolve(name, use, host)
    except vault_secrets.SecretError as exc:
        log(f"REFUSED secret-resolve {name} use={vault_items.safe(use)} host={vault_items.safe(host or '-')} "
            f"home={key} unit={unit}: {vault_items.safe(str(exc)[:60])}", 4)
        raise
    log(f"secret-resolve {name} use={vault_items.safe(use)} host={vault_items.safe(host or '-')} home={key} "
        f"unit={unit} uses={meta.get('uses')}")
    return {"value": value, "meta": meta}


def owner_secrets() -> list[dict]:
    out = []
    for key in vault_items.store_keys(STATE, "secrets"):
        try:
            secrets = secrets_of(key).list()
        except (vault_secrets.SecretError, ValueError, OSError):
            log(f"owner-list secrets store={key}: could not be read", 4)
            out.append({"store": key, "title": vault_items.store_title(key), "error": "could not be read"})
            continue
        out.append({"store": key, "title": vault_items.store_title(key),
                    "secrets": [vault_items.secret_view(s) for s in secrets]})
    return out


def owner_record(store: VaultStore, item_id: str) -> dict:
    with store._locked():
        rec = next((r for r in store._read_all() if r.get("id") == item_id), None)
    if rec is None:
        raise Refused(f"no vault item with id {item_id!r}")
    return rec


def handle_owner(conn: socket.socket, req: dict, pid: int) -> object:
    """The owner page's operations (the header). The peer is checked before anything is read."""
    op = req["op"]
    main_process_of(conn, pid, [OWNER_UNIT], "only the owner's vault page may do this")
    account = str(req.get("account") or "")
    if not vault_items.ACCOUNT_RE.match(account):
        raise Refused("the owner's account is missing")
    if op == "owner_list":
        out = []
        for key in vault_items.store_keys(STATE):
            store = VaultStore(base_dir=STATE / key / "vault", direct=True)
            entry = {"store": key, "title": vault_items.store_title(key), "items": []}
            try:
                with store._locked():
                    records = store._read_all()
            except VaultError:  # one broken store hides no other
                log(f"owner-list store={key}: could not be read", 4)
                out.append(entry | {"error": "could not be read"})
                continue
            for r in records:
                meta = VaultStore._meta(r)
                entry["items"].append(vault_items.owner_view(
                    meta.to_dict() | {"identifier_type": meta.identifier_type}, r))
            out.append(entry)
        return out
    if op == "owner_secrets":
        return owner_secrets()
    if op in ("owner_secret_rename", "owner_secret_remove", "owner_secret_reveal"):
        key = str(req.get("store") or "")
        if not vault_items.STORE_RE.match(key) or key not in vault_items.store_keys(STATE, "secrets"):
            raise Refused("no such vault")
        name = vault_secrets.check_name(req.get("name"))
        if op == "owner_secret_reveal":
            value, meta = secrets_of(key).reveal(name)
            take_resolve("secret", "owner")
            log(vault_items.audit_line("secret-reveal", name, "secret", key, account, "page"), 5)
            return vault_items.secret_view(meta) | {"value": value}
        if op == "owner_secret_remove":
            removed = secrets_of(key).remove(name)
            log(vault_items.audit_line("secret-delete", name, "secret", key, account, "page") + f" removed={removed}", 5)
            return removed
        meta = secrets_of(key).rename(name, str(req.get("new_name") or ""))
        log(vault_items.audit_line("secret-rename", name, "secret", key, account, "page") + f" to={meta['name']}", 5)
        return vault_items.secret_view(meta)
    key, store = owner_store(req.get("store"))
    item_id = str(req.get("item_id", ""))
    rec = owner_record(store, item_id)
    kind = str(rec.get("kind", ""))
    if op == "owner_reveal":
        if kind != "login":
            raise Refused("only a login's password can be shown; a card shows its last 4 digits only")
        take_resolve(kind, "owner")
        log(vault_items.audit_line("reveal", item_id, kind, key, account, "page"), 5)
        meta = VaultStore._meta(rec)
        return {"id": item_id, "label": meta.label, "origin": meta.origin, "identifier": meta.identifier,
                "identifier_type": meta.identifier_type,
                "password": str((rec.get("secret") or {}).get("password") or "")}
    # owner_remove
    removed = store.remove_item(item_id)
    log(vault_items.audit_line("delete", item_id, kind, key, account, "page") + f" removed={removed}", 5)
    return removed


def handle(conn: socket.socket, req: dict, pid: int, uid: int) -> object:
    op = req.get("op")
    if uid == 0 and op == "import":
        key, store = store_for(str(req.get("home") or ""))
        return import_items(key, store, req.get("items"))
    if uid == 0 and op == "secret_import":
        return handle_secret(conn, req, pid, uid)
    if op in ("owner_list", "owner_reveal", "owner_remove", "owner_secrets", "owner_secret_rename",
              "owner_secret_remove", "owner_secret_reveal"):
        try:
            if not OWNER_UNIT or uid in (AGENT_UID, 0):
                raise Refused("only the owner's vault page may do this")
            return handle_owner(conn, req, pid)
        except Refused as e:
            global _owner_refusal_logged
            if str(e).startswith("only the owner's") and time.monotonic() - _owner_refusal_logged > 10:
                _owner_refusal_logged = time.monotonic()  # at most one line per 10 s
                log(f"REFUSED {op} uid={uid} pid={pid} (not the owner's vault page)", 4)
            raise
    if uid != AGENT_UID:
        raise Refused("this vault belongs to another account")
    if op in ("secret_put", "secret_create", "secret_check", "secret_list", "secret_remove", "secret_resolve"):
        return handle_secret(conn, req, pid, uid)
    key, store = store_for(str(req.get("home") or ""))
    if op == "list_items":
        return [m.to_dict() | {"identifier_type": m.identifier_type} for m in store.list_items()]
    if op == "has_items":
        return store.has_items()
    if op == "get_meta":
        meta = store.get_meta(str(req.get("item_id", "")))
        return meta.to_dict() | {"identifier_type": meta.identifier_type} if meta else None
    if op == "add_item":
        secret = req.get("secret")
        if not isinstance(secret, dict) or len(json.dumps(secret)) > MAX_SECRET:
            raise Refused("bad or oversized item")
        if len(store.list_items()) >= MAX_ITEMS:
            raise Refused(f"the vault holds {MAX_ITEMS} items; remove some first")
        meta = store.add_item(str(req.get("kind", "")), str(req.get("label", "")), secret,
                              origin=req.get("origin") or None)
        log(f"add {meta.id} kind={meta.kind} label={vault_items.safe(meta.label)} home={key} pid={pid}")
        return meta.to_dict() | {"identifier_type": meta.identifier_type}
    if op == "remove_item":
        item_id = str(req.get("item_id", ""))
        removed = store.remove_item(item_id)
        log(f"remove {vault_items.safe(item_id)} home={key} pid={pid} removed={removed}")
        return removed
    if op == "resolve_secret":
        item_id = str(req.get("item_id", ""))
        try:
            unit = filling_unit(conn, pid)
        except Refused:
            global _refusal_logged
            if time.monotonic() - _refusal_logged > 10:  # at most one line per 10 s
                _refusal_logged = time.monotonic()
                log(f"REFUSED resolve {vault_items.safe(item_id)} home={key} pid={pid} (not the gateway or dashboard)", 4)
            raise
        meta = store.get_meta(item_id)
        if meta is None:
            raise Refused(f"no vault item with id {item_id!r}")
        take_resolve(meta.kind)
        log(f"resolve {vault_items.safe(item_id)} kind={vault_items.safe(meta.kind)} label={vault_items.safe(meta.label)} home={key} unit={unit}")
        return store.resolve_secret(item_id)
    if op == "preapproval_consume":
        # An owner pre-approval in place of the card fill's confirmation (agent/vault_preapproval.py,
        # ./vault-preapprove-cli.py): only
        # the process that fills may take one, for an item of this store, matched here (the item's kind
        # and label are the store's, not the caller's).
        item_id = str(req.get("item_id", ""))
        unit = filling_unit(conn, pid)
        meta = store.get_meta(item_id)
        if meta is None:
            raise Refused(f"no vault item with id {item_id!r}")
        frames = req.get("frames") if isinstance(req.get("frames"), list) else []
        unknown = req.get("unknown_frames") if isinstance(req.get("unknown_frames"), list) else []
        amount = req.get("amount")
        rec = vault_preapproval.consume(
            STATE / "preapproval", agent=AGENT, store=key, item_id=item_id, label=meta.label, kind=meta.kind,
            # one past the matcher's cap, so a longer list is refused there, never cut to a passing one
            origin=str(req.get("origin") or "")[:300], frames=[str(f)[:300] for f in frames[:17]],
            unknown_frames=[str(f)[:300] for f in unknown[:17]],
            amount=str(amount)[:40] if isinstance(amount, str) else None,
            targeted=bool(req.get("targeted")), log=lambda m: log(f"{m} unit={unit}", 5))
        if rec is None:
            return None
        return {"id": rec["id"], "note": vault_preapproval.note(rec)}
    raise Refused("unknown operation")


_per_pid: collections.Counter = collections.Counter()
_per_pid_lock = threading.Lock()
_refusal_logged = 0.0
_owner_refusal_logged = 0.0


def serve_one(conn: socket.socket, slots: threading.Semaphore) -> None:
    pid = -1
    try:
        deadline = time.monotonic() + TIMEOUT
        pid, uid = peer_of(conn)
        with _per_pid_lock:
            _per_pid[pid] += 1
            busy = _per_pid[pid] > MAX_PER_PID
        if busy:
            raise Refused("too many open requests from this process")
        limit = MAX_IMPORT if uid == 0 else MAX_REQUEST
        data = b""
        while b"\n" not in data:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise Refused("request too slow")
            conn.settimeout(remaining)
            chunk = conn.recv(65536)
            if not chunk:
                break
            data += chunk
            if len(data) > limit:
                raise Refused("request too large")
        try:
            req = json.loads(data.split(b"\n", 1)[0].decode("utf-8"))
            if not isinstance(req, dict):
                raise ValueError
        except ValueError:
            raise Refused("bad request") from None
        reply = {"ok": True, "result": handle(conn, req, pid, uid)}
    except (Refused, TimeoutError) as exc:
        reply = {"ok": False, "error": str(exc) or "request too slow"}
    except (VaultError, vault_secrets.SecretError) as exc:
        reply = {"ok": False, "error": str(exc)[:300]}
    except Exception as exc:  # never a value: log the type only
        log(f"error {type(exc).__name__}", 3)
        reply = {"ok": False, "error": "the vault broker failed"}
    try:
        conn.settimeout(TIMEOUT)
        conn.sendall(json.dumps(reply).encode("utf-8"))
    except OSError:
        pass
    finally:
        conn.close()
        with _per_pid_lock:
            _per_pid[pid] -= 1
            if _per_pid[pid] <= 0:
                del _per_pid[pid]
        slots.release()


def main() -> None:
    if os.environ.get("LISTEN_FDS") != "1":
        sys.exit("hermes-vault-broker: socket activation only")
    os.umask(0o077)
    listener = socket.socket(fileno=3)
    slots = threading.Semaphore(MAX_CONNECTIONS)
    log(f"vault broker of {AGENT} ready")
    while True:
        slots.acquire()
        conn, _ = listener.accept()
        threading.Thread(target=serve_one, args=(conn, slots), daemon=True).start()


if __name__ == "__main__":
    main()
