"""hermes-vault: root's look into an agent's vault, read the way its broker reads it (./vault-broker.nix).

usage: hermes-vault <agent> [--profile P] list
       hermes-vault <agent> [--profile P] show <label-or-id | secret name | secret:NAME>

`list`: every item of the agent's main vault (or profile P's): id, kind, label, site, login name,
created; a card's brand and last 4 digits; then the generic secrets (name, hosts, where each came
from). `show`: a login's name and password; of a card only its brand and last 4 digits; the value of
a secret the agent generated or captured, never of one its owner gave. Every value shown writes the owner page's audit line (ids, no values)
to the journal under the broker's identifier, as root: `journalctl -t hermes-vault-<agent> _UID=0`
(any uid may log under a tag; the _UID field is the kernel's).

Root only. Reads hermes' VaultStore(direct=True) on /var/lib/private/hermes-vault/<agent>/...; never
creates a file there (a root-owned key or lock would lock the broker out): a store without
ciphertext is empty.
"""
from __future__ import annotations

import atexit
import os
import shutil
import sys
import syslog
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ.get("HERMES_VAULT_STATE_ROOT", "/var/lib/private/hermes-vault"))
AGENT_RE_CHARS = set("abcdefghijklmnopqrstuvwxyz0123456789-_")
USAGE = ("usage: hermes-vault <agent> [--profile P] list | show <label-or-id|secret:NAME> | "
         "secret-import NAME --host H [--host H2] [--exec] [--description TEXT] < value")


sys.path.insert(0, str(Path(__file__).resolve().parent))
import vault_items  # noqa: E402
import vault_secrets  # noqa: E402


def clean(value: object, cap: int = 200) -> str:
    """An agent-written field, printed to root's terminal: no control bytes (no ESC/OSC sequence
    that writes the clipboard or rewrites the screen), valid UTF-8, capped (vault_items.printable)."""
    return vault_items.printable(value, cap)


def fail(msg: str, code: int = 1) -> None:
    print(f"hermes-vault: {msg}", file=sys.stderr)
    sys.exit(code)


def audit(agent: str, action: str, item: str, kind: str, key: str) -> None:
    user = os.environ.get("SUDO_USER") or "root"
    syslog.openlog(f"hermes-vault-{agent}", 0, syslog.LOG_AUTH)
    syslog.syslog(syslog.LOG_NOTICE, vault_items.audit_line(action, item, kind, key, user, "cli"))


def secret_store(base: Path) -> vault_secrets.SecretStore | None:
    """The secrets beside a vault, or None. Only when every file exists: reading must create none."""
    if all((base / n).is_file() for n in ("secrets.json.enc", "secrets.key", ".lock")):
        return vault_secrets.SecretStore(base)
    return None


def secret_list(store: vault_secrets.SecretStore | None) -> list[dict]:
    """Its entries. A damaged store is reported and must not keep root from the logins."""
    try:
        return store.list() if store else []
    except Exception as exc:  # noqa: BLE001  (a bad key, file or JSON; no text: it may quote the file)
        print(f"hermes-vault: the secrets could not be read ({type(exc).__name__})", file=sys.stderr)
        return []


def show_secret(agent: str, key: str, store: vault_secrets.SecretStore, name: str) -> None:
    try:
        value, meta = store.reveal(name)
    except vault_secrets.SecretError as exc:
        fail(clean(exc))
    audit(agent, "secret-reveal", name, "secret", key)
    print(f"secret:   {clean(name)}")
    print(f"what:     {clean(meta.get('description'), 300)}")
    print(f"used:     hosts={clean(','.join(meta.get('hosts') or []) or '-', 2100)} exec={bool(meta.get('exec'))} "
          f"via={clean(meta.get('via'))}")
    lines = value.split("\n")  # a key file keeps its lines; every other control byte is replaced
    shown = [clean(line, vault_secrets.MAX_VALUE) for line in lines]
    print("value:    " + "\n".join(shown))
    if shown != lines:
        print("hermes-vault: the value has characters a terminal cannot show; they are printed as '?'", file=sys.stderr)


def secret_import(agent: str, profile: str | None, args: list[str]) -> None:
    """`secret-import NAME --host H [--host H2] [--exec] [--description TEXT]`: the value from stdin
    (never argv), into the agent's broker over its socket (root's secret_import op); nothing printed
    of it. For moving a token an agent was handed the wrong way (a file) into the vault."""
    import json
    import socket

    if not args or not args[0] or args[0].startswith("-"):
        fail("usage: hermes-vault <agent> [--profile P] secret-import NAME --host H [--exec] [--description T] < value", 64)
    name, rest = args[0], args[1:]
    hosts, exec_ok, description = [], False, "imported by root"
    while rest:
        flag = rest.pop(0)
        if flag == "--exec":
            exec_ok = True
        elif flag in ("--host", "--description") and rest:
            value = rest.pop(0)
            if flag == "--host":
                hosts.append(value)
            else:
                description = value
        else:
            fail(f"unknown argument {clean(flag)!r}", 64)
    value = sys.stdin.read()
    if not value.strip():
        fail("no value on stdin")
    store = "home" if profile is None else f"profiles/{profile}"
    data = b""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_CLOEXEC)
    try:
        sock.settimeout(15)
        sock.connect(f"/run/hermes-vault/{agent}.sock")
        sock.sendall(json.dumps({"op": "secret_import", "store": store, "name": name, "value": value,
                                 "hosts": hosts, "exec": exec_ok, "description": description}).encode() + b"\n")
        sock.shutdown(socket.SHUT_WR)
        while chunk := sock.recv(65536):
            data += chunk
    except OSError as exc:
        fail(f"the vault broker of {agent} is not reachable ({type(exc).__name__})")
    finally:
        sock.close()
        value = ""
    reply = json.loads(data or b"{}")
    if not reply.get("ok"):
        fail(clean(reply.get("error") or "refused"))
    meta = reply.get("result") or {}
    print(f"stored {clean(meta.get('name'))} in {vault_items.store_title('home' if profile is None else 'profiles/' + profile)}"
          f" of {agent}: hosts={clean(','.join(meta.get('hosts') or []) or '-')} exec={bool(meta.get('exec'))}")


def main(argv: list[str]) -> None:
    if os.geteuid() != 0:
        fail("root only", 77)
    args = list(argv)
    profile = None
    if "--profile" in args:
        i = args.index("--profile")
        if i + 1 >= len(args):
            fail(USAGE, 64)
        profile = args[i + 1]
        del args[i:i + 2]
    if len(args) >= 2 and args[1] == "secret-import":
        if not args[0] or set(args[0]) - AGENT_RE_CHARS:
            fail("bad agent name", 64)
        if profile is not None and not vault_items.PROFILE_RE.match(profile):
            fail("bad profile name", 64)
        secret_import(args[0], profile, args[2:])
        return
    if len(args) < 2 or args[1] not in ("list", "show") or (args[1] == "show") != (len(args) == 3):
        fail(USAGE, 64)
    agent, cmd = args[0], args[1]
    if not agent or set(agent) - AGENT_RE_CHARS:
        fail("bad agent name", 64)

    if profile is not None and not vault_items.PROFILE_RE.match(profile):
        fail("bad profile name", 64)
    key = "home" if profile is None else f"profiles/{profile}"
    base = ROOT / agent / key / "vault"
    if not (ROOT / agent).is_dir():
        fail(f"no vault broker state for {agent!r} on this host")
    # hermes reads $HERMES_HOME/config.yaml for new keys only; an empty home, as the broker's
    home = tempfile.mkdtemp(prefix="hermes-vault-")
    atexit.register(shutil.rmtree, home, True)
    for name in [n for n in os.environ if n.startswith("HERMES_")]:  # root's HERMES_UID & co. would
        del os.environ[name]  # make hermes chown/chmod the broker's store
    os.environ["HERMES_HOME"] = home
    from agent.vault_store import VaultStore

    secrets = secret_store(ROOT / agent / key / "secrets")
    records: list[dict] = []
    if (base / "vault.json.enc").is_file() and (base / "vault.key").is_file() and (base / ".vault.lock").is_file():
        store = VaultStore(base_dir=base, direct=True)
        with store._locked():
            records = store._read_all()
    elif cmd == "list" and secrets is None:
        others = ", ".join(k for k in vault_items.store_keys(ROOT / agent) if k != key)
        print(f"(no items in {vault_items.store_title(key)}{'; also: ' + others if others else ''})")
        return

    def view(rec: dict) -> dict:
        meta = VaultStore._meta(rec)
        return vault_items.owner_view(meta.to_dict() | {"identifier_type": meta.identifier_type}, rec)

    if cmd == "list":
        for rec in records:
            v = view(rec)
            extra = (f"{v.get('brand')} ****{v.get('last4')}" if v.get("kind") == "payment"
                     else v.get("identifier") or "")
            print("\t".join(clean(x) for x in (v.get("id"), v.get("kind"), v.get("label"), v.get("origin") or "-",
                                              extra or "-", (v.get("created_at") or "")[:10])))
        for s in secret_list(secrets):
            uses = ",".join(s.get("hosts") or []) + (" +commands" if s.get("exec") else "")
            print("\t".join(clean(x) for x in ("secret", s.get("name"), s.get("description"), uses.strip(),
                                              f"via={s.get('via')}",
                                              time.strftime("%Y-%m-%d", time.localtime(s.get("created") or 0)))))
        return

    wanted = args[2]
    if wanted.startswith("secret:"):
        if wanted[len("secret:"):] not in {s["name"] for s in secret_list(secrets)}:
            fail(f"no secret {clean(wanted)!r} in {vault_items.store_title(key)} of {agent}")
        show_secret(agent, key, secrets, wanted[len("secret:"):])
        return
    hits = [r for r in records if r.get("id") == wanted] or [r for r in records if r.get("label") == wanted]
    if not hits:
        hits = [r for r in records if wanted.lower() in str(r.get("label", "")).lower()]
    if not hits and wanted in {s["name"] for s in secret_list(secrets)}:
        show_secret(agent, key, secrets, wanted)
        return
    if not hits:
        fail(f"no item {clean(wanted)!r} in {vault_items.store_title(key)} of {agent}")
    if len(hits) > 1:
        print("several items match; give the id:", file=sys.stderr)
        for r in hits:
            print(f"  {clean(r.get('id'))}\t{clean(r.get('kind'))}\t{clean(r.get('label'))}", file=sys.stderr)
        sys.exit(2)
    rec = hits[0]
    v = view(rec)
    if v["kind"] == "login":  # the only kind whose secret `show` prints
        audit(agent, "reveal", v["id"], v["kind"], key)
    print(f"label:    {clean(v.get('label'))}")
    print(f"kind:     {clean(v.get('kind'))}")
    print(f"site:     {clean(v.get('origin') or 'any site')}")
    if v["kind"] == "login":
        print(f"{clean(v.get('identifier_type') or 'login', 20) + ':':9} {clean(v.get('identifier'))}")
        print(f"password: {clean((rec.get('secret') or {}).get('password'), 4096)}")
    elif v["kind"] == "payment":
        print(f"card:     {clean(v.get('brand'), 40)} ****{clean(v.get('last4'), 4)} (the full number is never shown)")
    else:
        print("(address fields are not shown)")


if __name__ == "__main__":
    main(sys.argv[1:])
