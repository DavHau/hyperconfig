"""Who may command the Zulip bot, and what a command's own message said.

hyperhermes' addition to the upstream plugin (../default.nix lists every
change). Allowed = the seed ids in ZULIP_ALLOWED_USERS (set by Nix, never
removable here) plus the runtime list in $HERMES_HOME/zulip/allowlist.json,
which the `zulip_allowlist` tool extends. The adapter checks a sender here
before it does anything for a message (history, attachments, the agent
turn); the gateway's own authorization reads the same union (the seed
through ZULIP_ALLOWED_USERS, the runtime list through the adapter's
``resolved_allowlist_user_ids``).

The adapter also keeps the raw text of each triggering message here, by
Zulip message id: the allowlist tool changes the list only for a user the
allowed sender @-mentioned in that very message, never for one named in
content the agent merely read.
"""

from __future__ import annotations

import json
import logging
import re
import threading
import time
from collections import OrderedDict
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Optional

logger = logging.getLogger(__name__)

SEED_ENV = "ZULIP_ALLOWED_USERS"
_LOCK = threading.RLock()

# Zulip mention markup: @**Full Name**, @**Full Name|42**, silent @_**Full Name|42**.
# Wildcards (@**all**, @**topic**, ...) never name a user; group mentions are @*group*.
MENTION_RE = re.compile(r"@_?\*\*([^*|\n]+?)(?:\|(\d+))?\*\*")
_WILDCARDS = {"all", "everyone", "stream", "channel", "topic"}


def _secret(name: str) -> str:
    from gateway.platforms._shared import get_scoped_secret
    return str(get_scoped_secret(name, "") or "")


def parse_ids(raw: object) -> set[str]:
    """Numeric ids from a comma/space separated string or an iterable."""
    items: Iterable = raw if isinstance(raw, (list, tuple, set, frozenset)) else re.split(r"[,\s]+", str(raw or ""))
    return {str(int(i)) for i in (str(x).strip() for x in items) if i.isdigit()}


def seed_ids() -> set[str]:
    return parse_ids(_secret(SEED_ENV))


def store_path() -> Path:
    from hermes_constants import get_hermes_home
    return get_hermes_home() / "zulip" / "allowlist.json"


def _load() -> dict:
    try:
        data = json.loads(store_path().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    users = data.get("users") if isinstance(data, dict) else None
    return {str(k): v for k, v in users.items() if str(k).isdigit()} if isinstance(users, dict) else {}


def runtime_users() -> dict:
    """{user id: {"name", "added_by", "added_at"}} added at runtime."""
    with _LOCK:
        return _load()


def runtime_ids() -> set[str]:
    return set(runtime_users())


def allowed_ids() -> set[str]:
    return seed_ids() | runtime_ids()


def is_allowed(user_id: object) -> bool:
    uid = str(user_id or "").strip()
    return bool(uid) and uid in allowed_ids()


def _save(users: dict) -> None:
    from utils import atomic_json_write
    path = store_path()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    atomic_json_write(path, {"users": users}, mode=0o600)


def add(user_id: object, name: str, actor_id: object) -> bool:
    """Add a user; False when already allowed."""
    uid = str(user_id)
    with _LOCK:
        if uid in seed_ids():
            return False
        users = _load()
        if uid in users:
            return False
        users[uid] = {"name": name, "added_by": str(actor_id), "added_at": int(time.time())}
        _save(users)
    logger.info("[zulip] allowlist: user %s added by user %s", uid, actor_id)
    return True


def remove(user_id: object, actor_id: object) -> bool:
    """Remove a runtime-added user; False when not on the runtime list. Seeds raise ValueError."""
    uid = str(user_id)
    with _LOCK:
        if uid in seed_ids():
            raise ValueError("a seed user (set in the deployment) cannot be removed at runtime")
        users = _load()
        if uid not in users:
            return False
        del users[uid]
        _save(users)
    logger.info("[zulip] allowlist: user %s removed by user %s", uid, actor_id)
    return True


def mentions(text: str) -> list[tuple[str, Optional[str]]]:
    """[(full name, id or None)] of the users @-mentioned in Zulip markup, wildcards excluded."""
    out = []
    for name, uid in MENTION_RE.findall(text or ""):
        name = name.strip()
        if not uid and name.lower() in _WILDCARDS:
            continue
        out.append((name, uid or None))
    return out


@dataclass(frozen=True)
class Trigger:
    message_id: str
    sender_id: str
    text: str


_TRIGGERS: "OrderedDict[str, Trigger]" = OrderedDict()
_TRIGGER_CAP = 512


def remember_trigger(message_id: object, sender_id: object, text: str) -> None:
    """Keep the raw text of a message the adapter hands to the agent."""
    trig = Trigger(str(message_id), str(sender_id), text or "")
    with _LOCK:
        _TRIGGERS[trig.message_id] = trig
        _TRIGGERS.move_to_end(trig.message_id)
        while len(_TRIGGERS) > _TRIGGER_CAP:
            _TRIGGERS.popitem(last=False)


def trigger_for(message_id: object) -> Optional[Trigger]:
    with _LOCK:
        return _TRIGGERS.get(str(message_id or ""))
