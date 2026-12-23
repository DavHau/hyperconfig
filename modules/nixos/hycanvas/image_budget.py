# The day's spend on images (./ai-proxy.py), kept in a file so a restart does
# not reset it. Days are UTC, like OpenRouter's own daily limits.
# A request books RESERVE before it is sent and is settled to the cost the
# provider reports, so parallel requests or a crash cannot pass the limit.
# The booking is released only when surely nothing was billed (billed()). A
# file that can't be read leaves the day's spend unknown: no images until the
# UTC day after the start that found it, which begins at 0 anyway.
import datetime
import json
import math
import os
import threading

# Above what one image costs (about $0.06 at the sizes the shim allows).
RESERVE = 0.25

# Cloudflare, in front of the provider, never reached it.
NOT_REACHED = (521, 523, 525, 526)
# Gave up waiting: the image may still be made, and billed.
TIMEOUTS = (408, 504, 524)


def today():
    return datetime.datetime.now(datetime.timezone.utc).date().isoformat()


class Budget:
    def __init__(self, path, limit):
        self.path = path
        self.limit = limit
        self.lock = threading.Lock()
        self.day, self.spent = today(), 0.0
        self.broken = None  # why the file can't be used
        try:
            with open(path, encoding="utf-8") as handle:
                state = json.load(handle)
            day, spent = state["day"], float(state["spent"])
            if datetime.date.fromisoformat(day).isoformat() != day:
                raise ValueError("bad day")
            if not math.isfinite(spent) or spent < 0:
                raise ValueError("bad amount")
            self.day, self.spent = day, spent
        except FileNotFoundError:
            pass
        except Exception as exc:  # noqa: BLE001 (text AI runs in this process too)
            self.broken = f"{path}: {type(exc).__name__}: {exc}"

    def _store(self, day, spent):
        """Raises OSError, leaving the state as it was, if it can't be kept."""
        tmp = self.path + ".new"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump({"day": day, "spent": round(spent, 6)}, handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, self.path)
        self.day, self.spent, self.broken = day, spent, None

    def reserve(self):
        """The booking's day, or None when the limit leaves no room.

        Raises OSError while the day's spend is unknown or can't be stored.
        """
        with self.lock:
            day = today()
            if self.broken and day <= self.day:
                raise OSError(self.broken)
            spent = self.spent if day == self.day else 0.0
            if spent + RESERVE > self.limit:
                return None
            self._store(day, spent + RESERVE)
            return day

    def settle(self, booked, cost):
        """Replace a booking by its cost; None (unknown) keeps the booking."""
        with self.lock:
            if cost is None:
                return self.spent
            if booked == self.day:
                spent = max(0.0, self.spent - RESERVE + cost)
            else:  # midnight passed: the old booking is gone already
                spent = self.spent + cost
            self._store(self.day, spent)
            return spent


def reported_cost(payload):
    """usage.cost of a response in USD, None if it has none."""
    usage = payload.get("usage") if isinstance(payload, dict) else None
    if not isinstance(usage, dict) or usage.get("is_byok"):
        return None  # with an own provider key, cost is only OpenRouter's fee
    cost = usage.get("cost")
    if isinstance(cost, bool) or not isinstance(cost, (int, float)):
        return None
    return float(cost) if math.isfinite(cost) and cost >= 0 else None


def billed(status, body):
    """What an answer cost in USD, None if that is unknown."""
    try:
        payload = json.loads(body)
    except (ValueError, RecursionError):
        payload = None
    cost = reported_cost(payload)
    if cost is not None or status in TIMEOUTS:
        return cost
    if isinstance(payload, dict) and "usage" in payload:
        return None  # used something, but not what it cost
    if 400 <= status < 500 or status in NOT_REACHED:
        return 0.0
    # The provider's own error. Without one it is a gateway's page, e.g. a 502
    # for a connection cut after the request was passed on.
    if status >= 500 and isinstance(payload, dict) and isinstance(payload.get("error"), dict):
        return 0.0
    return None
