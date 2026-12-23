# The day's spend on images (./ai-proxy.py), kept in a file so a restart does
# not reset it. Days are UTC, like OpenRouter's own daily limits.
# A request books RESERVE before it is sent and is settled to the cost the
# provider reports, so parallel requests or a crash cannot pass the limit.
import datetime
import json
import math
import os
import threading

# Above what one image costs (about $0.06 at the sizes the shim allows).
RESERVE = 0.25


def today():
    return datetime.datetime.now(datetime.timezone.utc).date().isoformat()


class Budget:
    def __init__(self, path, limit):
        self.path = path
        self.limit = limit
        self.lock = threading.Lock()
        self.day, self.spent = today(), 0.0
        try:
            with open(path, encoding="utf-8") as handle:
                state = json.load(handle)
            day, spent = str(state["day"]), float(state["spent"])
            if not math.isfinite(spent) or spent < 0:
                raise ValueError("bad amount")
            self.day, self.spent = day, spent
        except FileNotFoundError:
            pass
        except (ValueError, KeyError, TypeError):
            self.spent = limit  # unreadable: nothing more today

    def _store(self, day, spent):
        """Raises OSError, leaving the state as it was, if it can't be kept."""
        tmp = self.path + ".new"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump({"day": day, "spent": round(spent, 6)}, handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, self.path)
        self.day, self.spent = day, spent

    def reserve(self):
        """The booking's day, or None when the limit leaves no room."""
        with self.lock:
            day = today()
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
    cost = usage.get("cost") if isinstance(usage, dict) else None
    if isinstance(cost, bool) or not isinstance(cost, (int, float)):
        return None
    return float(cost) if math.isfinite(cost) and cost >= 0 else None
