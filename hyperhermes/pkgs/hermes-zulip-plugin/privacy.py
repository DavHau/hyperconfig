"""Private (invite-only) streams: which of their topics the bot may read and answer.

hyperhermes' addition to the upstream plugin (../default.nix lists every
change). ZULIP_PRIVATE_STREAMS picks the policy:

  on-mention  (default) a topic of a private stream is unlocked when an
              allowlisted user @-mentions the bot in it; before that the
              adapter drops the stream's other messages unseen, fetches no
              history there, and the Zulip tools neither read, search, list
              nor post in it. Unlocked topics persist in
              $HERMES_HOME/zulip/private-topics.json (atomic, 0600).
  all         no gating: every private stream the bot is in is readable.
  none        private streams are never read or answered.

A stream counts as private when Zulip says ``invite_only``, and when its
privacy is unknown. This is a policy inside the agent, not a boundary: the
bot's API key itself reads every stream the bot is subscribed to.

Unlocks are keyed by stream id + topic name (lower-cased, as Zulip
compares topics), not by message: messages a member moves into an
unlocked topic, or a topic renamed to an unlocked name, become readable.
"""

from __future__ import annotations

import json
import logging
import threading
from pathlib import Path

logger = logging.getLogger(__name__)

ENV = "ZULIP_PRIVATE_STREAMS"
MODES = ("on-mention", "all", "none")
DEFAULT_MODE = "on-mention"
_LOCK = threading.RLock()


def parse_mode(raw: object) -> str:
    """A valid mode; an unknown value falls back to the default (logged)."""
    value = str(raw or "").strip().lower() or DEFAULT_MODE
    if value not in MODES:
        logger.warning("[zulip] unknown %s=%r, using %s", ENV, value, DEFAULT_MODE)
        return DEFAULT_MODE
    return value


def mode() -> str:
    from . import access
    return parse_mode(access._secret(ENV))


def store_path() -> Path:
    from hermes_constants import get_hermes_home
    return get_hermes_home() / "zulip" / "private-topics.json"


def _key(topic: object) -> str:
    # Zulip compares topic names case-insensitively (lower()).
    return str(topic or "").strip().lower()


def _load() -> dict:
    try:
        data = json.loads(store_path().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    streams = data.get("streams") if isinstance(data, dict) else None
    if not isinstance(streams, dict):
        return {}
    return {str(k): [str(t) for t in v] for k, v in streams.items()
            if str(k).isdigit() and isinstance(v, list)}


def unlocked_topics(stream_id: object) -> set[str]:
    """The unlocked topics of a stream (casefolded)."""
    with _LOCK:
        return set(_load().get(str(stream_id), []))


def is_unlocked(stream_id: object, topic: object) -> bool:
    return _key(topic) in unlocked_topics(stream_id)


def unlock(stream_id: object, topic: object) -> bool:
    """Unlock a topic; False when it already was."""
    from utils import atomic_json_write
    sid, key = str(int(stream_id)), _key(topic)
    with _LOCK:
        streams = _load()
        topics = streams.setdefault(sid, [])
        if key in topics:
            return False
        topics.append(key)
        path = store_path()
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        atomic_json_write(path, {"streams": streams}, mode=0o600)
    logger.info("[zulip] private stream %s: a topic was unlocked by an allowlisted mention", sid)
    return True


def readable(stream_id: object, topic: object, private: bool, policy: str) -> bool:
    """May the bot read (and post in) this stream topic under ``policy``?"""
    if not private or policy == "all":
        return True
    if policy == "none":
        return False
    return is_unlocked(stream_id, topic)
