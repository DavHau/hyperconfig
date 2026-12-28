"""The declared watch: compares one file with the watch and applies the differences.

Three values decide about every item: the declared one, the one on the watch, and the one of the last
apply. If only the declaration moved, it is applied. If the watch moved, somebody changed it by hand:
that is reported and left alone until the file follows or --overwrite names it.

Only one run at a time: pebblectl holds the daemon's lock around apply and reapply.

The daemon on som keeps the last apply and the private part (body data, notification apps), which must
not be in the file: the repository is public. There is no firmware here, on purpose.
"""

import hashlib
import json
import random
import struct
import time
import zipfile
from pathlib import Path

import preset

SECTIONS = {"apps", "face", "settings", "health", "healthConnect", "phone"}
APP_KEYS = {"pbw", "network", "location", "settings", "preset"}
PRIVATE_SECTIONS = {"health", "notifications", "presets"}
# Any other health setting counts as body data: a misspelt one must not slip through.
PUBLIC_HEALTH = {
    "imperialUnits", "trackingEnabled", "activityInsightsEnabled", "sleepInsightsEnabled",
    "hrmEnabled", "hrmMeasurementInterval", "hrmActivityTrackingEnabled",
}
PRIVATE_HEALTH = {
    "heightMm", "weightDag", "ageYears", "gender", "restingHr", "elevatedHr", "maxHr",
    "hrZone1Threshold", "hrZone2Threshold", "hrZone3Threshold",
}

# Settings of the firmware that only say "this first-use hint was shown". On the watch they mark it as set
# up by us; a reset wipes them. One the phone has learned is no use: the phone would restore it.
MARKERS = ("timelineSettingsOpened", "qlSetupOpened", "alarmsAppOpened", "activityWorkoutAppOpened")

SETTLE_SECONDS = 60  # after a connection the watch and the phone still exchange their settings
LOOK_SECONDS = 6 * 3600
MAX_REAPPLIES = 3  # in 24 hours

OK, FAILED, BY_HAND, PENDING = 0, 1, 3, 4  # exit codes; argparse owns 2


class Wrong(Exception):
    pass


# --- the file


def load(path):
    """Reads and checks a declaration; everything needed from the .pbw files goes into the result."""
    try:
        doc = json.loads(Path(path).read_text())
    except (OSError, ValueError) as e:
        raise Wrong(f"{path}: {e}")
    if unknown := set(doc) - SECTIONS:
        raise Wrong(f"unknown section {sorted(unknown)}; known: {sorted(SECTIONS)}")
    if private := set(doc.get("health", {})) - PUBLIC_HEALTH:
        raise Wrong(f"health.{sorted(private)}: body data does not belong into the public file, use `pebblectl private`; "
                    f"allowed here: {sorted(PUBLIC_HEALTH)}")
    apps, uuids = {}, {}
    for name, app in doc.get("apps", {}).items():
        if "." in name:
            raise Wrong(f"apps.{name}: no dots in names")
        if unknown := set(app) - APP_KEYS:
            raise Wrong(f"apps.{name}: unknown {sorted(unknown)}; known: {sorted(APP_KEYS)}")
        try:
            with zipfile.ZipFile(app["pbw"]) as z:
                info = json.loads(z.read("appinfo.json"))
            uuid = info["uuid"].lower()
        except (KeyError, OSError, ValueError, zipfile.BadZipFile) as e:
            raise Wrong(f"apps.{name}: no usable .pbw ({type(e).__name__}: {e})")
        if uuid in uuids:
            raise Wrong(f"apps.{name} and apps.{uuids[uuid]} have the same uuid: only one can be installed")
        uuids[uuid] = name
        out = {k: app[k] for k in ("pbw", "network", "location", "preset") if k in app}
        out |= {"uuid": uuid, "sha256": hashlib.sha256(Path(app["pbw"]).read_bytes()).hexdigest()}
        if app.get("settings"):
            ids = info.get("appKeys", {})
            if unknown := set(app["settings"]) - set(ids):
                raise Wrong(f"apps.{name}.settings: the app has no {sorted(unknown)}; it has {sorted(ids)}")
            out["message"] = {str(ids[k]): v for k, v in sorted(app["settings"].items())}
            try:
                tuples(out["message"])
            except (struct.error, ValueError) as e:
                raise Wrong(f"apps.{name}.settings: {e}")
        apps[name] = out
    return {**doc, "apps": apps}


def check_private(doc):
    if unknown := set(doc) - PRIVATE_SECTIONS:
        raise Wrong(f"unknown section {sorted(unknown)}; known: {sorted(PRIVATE_SECTIONS)}")
    if unknown := set(doc.get("health", {})) - PRIVATE_HEALTH:
        raise Wrong(f"unknown body data {sorted(unknown)}; known: {sorted(PRIVATE_HEALTH)}")
    presets = doc.get("presets", {})
    if not isinstance(presets, dict):
        raise Wrong("presets: {name: {...}} expected")
    for name, values in presets.items():
        if not isinstance(values, dict) or set(values) != {"favourites"}:
            raise Wrong(f"presets.{name}: only `favourites` is known")
        try:
            preset.check_favourites(values["favourites"])
        except ValueError as e:
            raise Wrong(f"presets.{name}: {e}")


def flat(prefix, value):
    if isinstance(value, dict):
        for k, v in value.items():
            yield from flat(f"{prefix}.{k}", v)
    else:
        yield prefix, value


# --- Pebble Protocol


def frame(endpoint, payload):
    return struct.pack(">HH", len(payload), endpoint) + payload


def tuples(message):
    """An app message's dictionary as Clay sends it: numbers and booleans as int32, text as a C string."""
    out = bytes([len(message)])
    for key, v in message.items():
        if isinstance(v, (bool, int)):
            kind, data = 3, struct.pack("<i", v)
        elif isinstance(v, str):
            kind, data = 1, v.encode() + b"\0"
        elif isinstance(v, list):
            kind, data = 0, bytes(v)
        else:
            raise Wrong(f"app setting {key}: {v!r} is no number, boolean, text or list of bytes")
        out += struct.pack("<IBH", int(key), kind, len(data)) + data
    return out


# --- the watch


def same(a, b):
    """The phone shows settings as text; enum names are accepted in any case. Apps' own settings are exact."""
    return a == b or not isinstance(a, dict) and str(a).lower() == str(b).lower()


def is_message(key):
    return key.startswith("apps.") and key.endswith(".settings")


class Watch:
    """One run. `call`, `upload` and `api` are pebblectl's; a refused command ends in SystemExit there."""

    def __init__(self, call, upload, api, say=lambda text: None):
        self.call, self.upload, self.api, self.say = call, upload, api, say
        self.state = api("GET", "/declared")
        self.private = api("GET", "/private")
        connected = [w for w in call("status")["watches"] if w["state"] == "connected"]
        if len(connected) != 1:
            raise Wrong("the watch is not connected" if not connected else "several watches are connected")
        self.watch = connected[0]
        # Another watch or phone starts from nothing: what was applied elsewhere says nothing about it.
        target = f"{self.watch['serial']}/{api('GET', '/devices')['key']}"
        if self.state.get("target") != target:
            self.state = {"revision": self.state.get("revision", 0), "target": target}
        self.base = self.state.setdefault("base", {})
        self.by_hand = self.state.setdefault("byHand", {})
        # What an apply tried to write and could not confirm: if it is there, it was us, not a hand.
        self.written = self.state.setdefault("written", {})
        # What a reset wiped and is still to be put back: True for everything, or a list of items.
        self.reset = False
        self.restoring = False  # the timer's reapply, not an apply by hand

    def lost(self, key):
        return self.reset is True or bool(self.reset) and key in self.reset

    def save(self):
        self.state["revision"] = self.api("PUT", "/declared", self.state)["revision"]

    # --- what is there

    def find(self, name, doc):
        """The uuid of a declared app, or of an installed one by name or uuid."""
        if name in doc["apps"]:
            return doc["apps"][name]["uuid"]
        hits = [a["uuid"].lower() for a in self.apps if name.lower() in (a["uuid"].lower(), a["name"].lower())]
        if len(hits) != 1:
            raise Wrong(f"{name}: {len(hits)} apps have that name")
        return hits[0]

    def wanted(self, doc):
        out, self.referred = {}, {a["uuid"] for a in doc["apps"].values()}
        for name, app in doc["apps"].items():
            out[f"apps.{name}"] = self.digest(name, app)
            for p in ("network", "location"):
                if p in app:
                    out[f"apps.{name}.{p}"] = app[p]
            if "message" in app:
                out[f"apps.{name}.settings"] = app["message"]
        launch = {r["id"] for r in self.settings if r["accepts"] == "off|<app uuid>"}
        for k, v in doc.get("settings", {}).items():
            if k in launch and v != "off":
                v = self.find(v, doc)
                self.referred.add(v)
            out[f"settings.{k}"] = v
        for source in (doc, self.private):
            out |= {f"health.{k}": v for k, v in source.get("health", {}).items()}
        out |= {f"notifications.{k}": v for k, v in self.private.get("notifications", {}).items()}
        for k, v in doc.get("phone", {}).items():
            out |= dict(flat(f"phone.{k}", v))
        if "healthConnect" in doc:
            out["healthConnect"] = doc["healthConnect"]
        if "face" in doc:
            out["face"] = self.find(doc["face"], doc)
            self.referred.add(out["face"])
        return out

    def read(self, doc):
        self.apps = self.call("apps")
        self.settings = self.call("settings.get")
        # Each part is asked for only if something of it is declared.
        now = {f"settings.{r['id']}": r["value"] for r in self.settings}
        installed = {a["uuid"].lower(): a for a in self.apps}
        for name, app in doc["apps"].items():
            there = installed.get(app["uuid"])
            now[f"apps.{name}"] = there and (there["sha256"] or "unknown build")
            if there and ("network" in app or "location" in app):
                now |= {f"apps.{name}.{k}": v for k, v in self.call("app.permissions", uuid=app["uuid"]).items()}
            # Apps keep their settings to themselves: what they took last is all there is to know.
            if there and not self.lost(f"apps.{name}.settings"):
                now[f"apps.{name}.settings"] = self.base.get(f"apps.{name}.settings")
        if doc.get("health") or self.private.get("health"):
            now |= {f"health.{k}": v for k, v in self.call("health.settings").items()}
        if self.private.get("notifications"):
            now |= {f"notifications.{a['package']}": a["mute"] for a in self.call("notification.apps")}
        if doc.get("phone"):
            now |= dict(flat("phone", self.call("config")))
        if "healthConnect" in doc:
            now["healthConnect"] = self.call("health.connect")["enabled"]
        # The phone's idea of the active face is a memory; a face that is running is a fact.
        status = self.call("status")
        running = next((w.get("runningApp") for w in status["watches"] if w["id"] == self.watch["id"]), None)
        face = installed.get((running or "").lower(), {})
        face = face["uuid"] if face.get("type") == "watchface" else (status["activeFace"] or {}).get("uuid")
        now["face"] = face and face.lower()
        return now

    def undeclared(self):
        """Installed apps the file does not mention and that are not part of the firmware (those have no developer)."""
        return [a for a in self.apps if a["uuid"].lower() not in self.referred and (a["developer"] or a["sha256"])]

    # --- was it reset?

    def insert(self, mark, timestamp):
        """Offers the watch a mark: "01" stored, "08" refused (it has a newer one, or no such setting), None no answer."""
        token, key = random.randrange(1, 1 << 16), mark.encode() + b"\0"
        data = struct.pack("<BHBIB", 0x0D, token, 12, timestamp, len(key)) + key + b"\1\0\1"
        head = "0003b1db" + struct.pack("<H", token).hex()
        replies = self.call("protocol", send=[frame(0xB1DB, data).hex()], seconds=2)["replies"]
        return next((r[len(head):] for r in replies if r.startswith(head)), None)

    def look_for_reset(self):
        """Notes in the state whether the watch was reset: `unfinished` (it was; what is still to be restored) or `suspected`.

        A mark dated 1970 is refused while the watch has one, and stored after a reset, so the question itself
        sets the mark again. If its answer gets lost, only the other mark can still tell: hence two, and `asked`.
        """
        state, learned = self.state, {r["id"] for r in self.call("settings.get")}
        had, asked = state.get("marks", []), state.setdefault("asked", [])
        marks = [m for m in had if m not in learned]
        # Marks that may or may not be there prove nothing, unless the watch never went away since.
        here = state.get("connection") == self.watch["lastConnected"]
        reset = None if had or state.get("marksUnknown") and not here else False
        for m in sorted(marks, key=lambda m: m in asked):
            doubtful = m in asked
            if not doubtful:
                asked.append(m)
                self.save()
            answer = self.insert(m, 1)
            if answer == "01":
                reset, state["marks"], state["asked"] = True, [m], []
                break
            if answer == "08" and not doubtful:
                reset = False
                asked.remove(m)
                break
        if reset:
            state["unfinished"] = True
        elif reset is None and not state.get("unfinished"):
            state["suspected"] = True
        self.save()
        self.set_marks()

    def set_marks(self):
        state, learned = self.state, {r["id"] for r in self.call("settings.get")}
        had, marks, unknown = state.get("marks", []), [], False
        for m in sorted(MARKERS, key=lambda m: m not in had):
            if m in learned or len(marks) == 2:
                continue
            # Dated ahead, and later each time, it is always stored, unless the firmware does not know the setting.
            answer = "01" if m in had and m not in state["asked"] else self.insert(m, int(time.time()) + 86400)
            unknown |= answer is None
            if answer == "01":
                marks.append(m)
        state |= {"marks": marks, "marksUnknown": unknown and not marks, "asked": []}
        self.save()

    # --- plan and apply

    def names(self):
        """What items are called in output and journal: the packages of notification apps are private."""
        packages = sorted(k for k in self.target if k.startswith("notifications."))
        return {k: f"notifications.#{packages.index(k) + 1}" if k in packages else k for k in self.target}

    def compare(self, doc, overwrite=()):
        """Fills self.now and returns item -> (action, target). Items in sync are left out."""
        self.now = self.read(doc)
        self.target = self.wanted(doc)
        self.name = self.names()
        if unknown := set(overwrite) - set(self.name.values()) - {"all"}:
            raise Wrong(f"--overwrite: not declared: {sorted(unknown)}")
        self.free = {k for k in self.target if "all" in overwrite or self.name[k] in overwrite}
        out = {}
        for key, want in self.target.items():
            now, free = self.now.get(key), key in self.free
            if is_message(key):
                app = key.removesuffix(".settings")
                removed = self.lost(app) and self.by_hand.get(app, 1) is None and app not in self.free
                if removed or out.get(app, ("",))[0] == "by hand" and now is None:  # nothing to send it to
                    out[key] = ("by hand", want)
                elif free or now != want:
                    out[key] = ("change", want)
            elif self.lost(key):
                # A reset is nobody's change: back to how it was, changes by hand included.
                if not free and key in self.by_hand:
                    want = self.by_hand[key]
                if want is not None and (key == "face" or not same(now, want)):
                    out[key] = ("change", want)
                elif not same(want, self.target[key]):
                    out[key] = ("by hand", want)
            elif not same(now, want):
                ours = [*([self.base[key]] if key in self.base else []), *self.written.get(key, [])]
                moved = key in self.base and not free and not any(same(now, v) for v in ours)
                out[key] = ("by hand" if moved else "change", want)
        return out

    def digest(self, name, app):
        """The hash the app has on the watch. With a preset it is made by the daemon, from its host's build or ours."""
        if "preset" not in app:
            return app["sha256"]
        key = f"apps.{name}"
        now = next((a["sha256"] for a in self.apps if a["uuid"].lower() == app["uuid"]), None)
        if self.restoring and now and now in (self.base.get(key), *self.written.get(key, [])):
            return now  # it is there, put back by the phone or by us; a newer build waits for an apply
        try:
            made = self.made(app, "?hash")
        except SystemExit as e:
            if out_of_reach(e):
                raise
            return "refused"  # one bad app must not stop the others: writing it says why
        # A lost app comes back as the host's build, because the applied one may be gone.
        return made["sha256"] if self.restoring or made["source"] == app["sha256"] else "another build"

    def made(self, app, query=""):
        """Our build goes along; a daemon whose host names the build does not read it and answers for its own."""
        ours = Path(app["pbw"])
        return self.api("POST", f"/preset/{app['preset']}{query}", ours.read_bytes() if ours.exists() else None)

    def blob(self, app):
        if "preset" not in app:
            return self.upload(self.there(app))
        # Asked first, so that no file with a token is left behind.
        if not self.restoring and self.made(app, "?hash")["source"] != app["sha256"]:
            raise Wrong("the host has another build of this app with a preset: deploy it first")
        made = self.made(app)
        return {k: made[k] for k in ("id", "size", "sha256")}

    @staticmethod
    def there(app):
        if not Path(app["pbw"]).exists():
            raise Wrong(f"{app['pbw']} is gone: build the declaration again and apply it")
        return app["pbw"]

    def write(self, doc, key, want):
        section, _, rest = key.partition(".")
        call = self.call
        if section == "apps":
            name, _, what = rest.partition(".")
            app = doc["apps"][name]
            if what == "settings":
                self.send_message(app)
            elif what:
                call("app.permissions", uuid=app["uuid"], **{what: want})
            else:
                extra = {p: app[p] for p in ("network", "location") if p in app}
                call("app.install", timeout=300, blob=self.blob(app), **extra)
        elif section == "settings":
            text = str(want).lower() if isinstance(want, bool) else str(want)
            if not call("settings.set", values={rest: text})["onWatch"]:
                raise Wrong("stored on the phone, but the watch did not confirm it")
        elif section == "health":
            call("health.settings", values={rest: want})
        elif section == "notifications":
            call("notification.apps", package=rest, mute=want)
        elif section == "healthConnect":
            call("health.connect", timeout=600, enabled=want)
        elif section == "phone":
            for part in reversed(rest.split(".")):
                want = {part: want}
            call("config", values=want)

    def send_message(self, app):
        """The app has to run; right after its start it may not listen yet."""
        self.call("app.start", uuid=app["uuid"])
        for _ in range(5):
            tid = random.randrange(256)
            payload = bytes([1, tid]) + bytes.fromhex(app["uuid"].replace("-", "")) + tuples(app["message"])
            replies = self.call("protocol", send=[frame(48, payload).hex()], seconds=3)["replies"]
            if f"00020030ff{tid:02x}" in replies:
                return
        raise Wrong("the app did not take the settings")

    def failure(self, key, e):
        """The phone's messages quote what they refuse."""
        if out_of_reach(e) or not self.is_private(key):
            return str(e)
        return "refused or not stored; check the value in `pebblectl private`"

    def apply(self, doc, overwrite=(), remove_undeclared=False):
        out = self.compare(doc, overwrite)
        face_before = self.now["face"]
        errors, gone = {}, None
        todo = [k for k, (action, _) in out.items() if action == "change"]
        # Noted first: if this run dies, the next one knows whose values these are.
        for k in todo:
            if same(out[k][1], self.target[k]):  # not what goes back to a value chosen by hand
                self.written.setdefault(k, []).append(out[k][1])
        self.save()
        # Starting an app replaces the face on the screen, so the face comes last.
        for key in sorted((k for k in todo if k != "face"), key=lambda k: (is_message(k), k)):
            if gone:
                errors[key] = gone
                continue
            self.say(f"{self.name[key]} ...")
            try:
                self.write(doc, key, out[key][1])
            except (Wrong, SystemExit) as e:
                errors[key] = self.failure(key, e)
                if out_of_reach(e):
                    gone = str(e)
        face = out["face"][1] if "face" in todo else face_before
        if face and ("face" in todo or any(k.startswith("apps.") for k in todo) or self.lost("face")):
            self.say("face ...")
            try:
                if gone:
                    raise Wrong(gone)
                self.call("face.set", uuid=face)
            except (Wrong, SystemExit) as e:
                errors["face"] = str(e)
        removed = []
        for app in self.undeclared() if remove_undeclared else []:
            try:
                if same(app["uuid"], face):
                    raise Wrong("it is the active face; declare another one first")
                if errors:
                    raise Wrong("skipped, because something else failed")
                self.call("app.remove", uuid=app["uuid"])
                removed.append(app["name"])
            except (Wrong, SystemExit) as e:
                errors[f"remove {app['name']}"] = str(e)
        if todo or removed:
            self.verify(doc, {k: out[k][1] for k in todo if k not in errors}, errors)
        self.remember(doc, out, errors)
        report = self.report(out, errors)
        if removed:
            report["removed"] = removed
        return report, errors, out

    def verify(self, doc, wrote, errors):
        """Reads back what was written; some of the phone's stores need a moment. App settings cannot be read."""
        wrote = {k: v for k, v in wrote.items() if not is_message(k)}
        for attempt in range(10):
            try:
                now = self.read(doc)
            except (Wrong, SystemExit) as e:
                errors |= {k: f"written, but not read back: {self.failure(k, e)}" for k in wrote}
                return
            wrong = [k for k, v in wrote.items() if not same(now.get(k), v)]
            if not wrong:
                return
            time.sleep(1)
        errors |= {k: f"written, but it reads {self.show(k, now.get(k))}" for k in wrong}

    def remember(self, doc, out, errors):
        base, by_hand = {}, {}
        for key, want in self.target.items():
            action, _ = out.get(key, (None, want))
            source = self.now if action == "by hand" else self.by_hand if self.lost(key) and key not in self.free else {}
            hand = not is_message(key) and (action == "by hand" or key in source)
            if hand and not same(source.get(key), want):  # None: an app that was removed
                by_hand[key] = source.get(key)
            elif key not in errors and action != "by hand":
                base[key] = want
                continue
            # A value that failed keeps its old base. For app settings that would claim they are there.
            if key in self.base and not is_message(key):
                base[key] = self.base[key]
        written = {k: self.written[k] for k in errors if k in self.written}
        self.base, self.by_hand, self.written = base, by_hand, written
        self.state |= {"applied": doc, "private": self.private, "base": base, "byHand": by_hand, "written": written}
        # Only what failed is still lost: the rest is back, and a change to it from now on is one by hand.
        self.state["unfinished"] = [k for k in errors if k in self.target] if self.reset else False

    @staticmethod
    def is_private(key):
        return key.startswith("notifications.") or key.startswith("health.") and key[7:] not in PUBLIC_HEALTH

    def show(self, key, value):
        return "(private)" if self.is_private(key) else "nothing" if value is None else value

    def report(self, out, errors):
        items = []
        for key, (action, want) in out.items():
            item = {"item": self.name[key], "action": "error" if key in errors else action}
            if key in errors:
                item["error"] = errors[key]
            item |= {"was": self.show(key, self.now.get(key)), "declared": self.show(key, self.target[key])}
            if not same(want, self.target[key]):
                item["kept"] = self.show(key, want)
            items.append(item)
        items += [{"item": k, "action": "error", "error": e} for k, e in errors.items() if k not in out]
        result = {"items": items, "inSync": len(self.target) - len(out)}
        if others := [a["name"] for a in self.undeclared()]:
            result["undeclaredApps"] = others
        return result


def out_of_reach(e):
    return any(x in str(e) for x in ("is not connected", "does not answer", "is not reachable"))


def attention(state):
    if state.get("suspected"):
        return "unclear whether the watch was reset: look at it, then `pebblectl apply --watch-was-reset yes` (or no)"
    if state.get("gaveUp"):
        return f"the watch was reset, and {MAX_REAPPLIES} automatic restores a day are the limit: look at it, then `pebblectl apply`"
    if state.get("unfinished"):
        return "the watch was reset and is not fully restored yet"
    if state.get("marksUnknown"):
        return "the watch did not confirm its mark: until it does, a reset may stay unclear"
    if state.get("marks") == []:
        return "no mark can be set on this watch: a reset would go unnoticed"


def plan(watch, doc, overwrite=()):
    state = watch.state
    watch.reset = state.get("unfinished", False)
    out = watch.compare(doc, overwrite)
    report = watch.report(out, {})
    if last := state.get("reapplied"):
        report["lastReapply"] = last
    if text := attention(state):
        report["attention"] = text
    elif "applied" in state and state.get("connection") != watch.watch["lastConnected"]:
        report["attention"] = "new connection since the last look: `by hand` may also mean that the watch was reset"
    actions = {action for action, _ in out.values()}
    return report, PENDING if "change" in actions else BY_HAND if actions else OK


def apply(watch, doc, overwrite=(), remove_undeclared=False, was_reset=None):
    """was_reset: "yes" or "no" from somebody who looked at the watch."""
    state = watch.state
    if not state.get("suspected"):
        watch.look_for_reset()
    elif was_reset:
        watch.set_marks()
    if was_reset:
        state |= {"unfinished": was_reset == "yes", "suspected": False}
    elif state.get("suspected"):
        raise Wrong(attention(state))
    state |= {"gaveUp": False, "connection": watch.watch["lastConnected"], "looked": int(time.time())}
    watch.save()
    reset = watch.reset = state.get("unfinished", False)
    report, errors, _ = watch.apply(doc, overwrite, remove_undeclared)
    watch.save()
    if reset:
        report["watchWasReset"] = True
    if text := attention(state):
        report["attention"] = text
    return report, FAILED if errors else BY_HAND if watch.by_hand else OK


def reapply(make_watch, api, now=time.time):
    """For the timer: puts the last apply back after a reset of the watch, and does nothing else.

    It cannot loop: a reset is reported once, and there are at most MAX_REAPPLIES attempts a day.
    """
    if not api("GET", "/devices")["connected"]:
        return {"skipped": "the phone is not connected"}, OK
    if "applied" not in api("GET", "/declared"):
        return {"skipped": "nothing was applied yet"}, OK
    try:
        watch = make_watch()
    except (Wrong, SystemExit) as e:  # out of reach: normal, the timer comes again
        return {"skipped": str(e)}, OK
    state, connection = watch.state, watch.watch["lastConnected"]
    if "applied" not in state:
        return {"skipped": "another watch or phone than at the last apply: run pebblectl apply"}, OK
    if now() - connection < SETTLE_SECONDS:
        return {"skipped": "just connected"}, OK
    if state.get("suspected") or state.get("gaveUp"):
        return {"skipped": attention(state)}, OK
    looked = state.get("connection") == connection and now() - state.get("looked", 0) < LOOK_SECONDS
    if looked and not state.get("unfinished") and not state.get("marksUnknown"):
        return {"skipped": "same connection as at the last look"}, OK
    watch.private = state.get("private", {})
    try:
        watch.look_for_reset()
        if not state.get("unfinished") and not state.get("suspected"):
            # Known before a reset, a change by hand survives it.
            out = watch.compare(state["applied"])
            state["byHand"] = {k: watch.now.get(k) for k, (action, _) in out.items() if action == "by hand" and not is_message(k)}
    except (Wrong, SystemExit) as e:
        return {"skipped": str(e)}, OK
    state |= {"connection": connection, "looked": int(now())}
    recent = [t for t in state.get("reapplies", []) if now() - t < 86400]
    if state.get("unfinished") and len(recent) >= MAX_REAPPLIES:
        state["gaveUp"] = True
    if state.get("suspected") or state.get("gaveUp"):
        watch.save()
        return {"attention": attention(state)}, FAILED
    if not state.get("unfinished"):
        watch.save()
        return {"reset": False, "byHand": len(state["byHand"])}, OK
    state |= {"reapplies": [*recent, int(now())]}
    watch.save()
    watch.reset, watch.restoring = state["unfinished"], True
    _, errors, out = watch.apply(state["applied"])
    # Counts per section: this goes to the journal and to the watch, app names of notifications do not.
    counts = {}
    for key, (action, _) in out.items():
        if action == "change" and key not in errors:
            section = key.partition(".")[0]
            counts[section] = counts.get(section, 0) + 1
    result = {"time": int(now()), "restored": counts, "failed": len(errors)}
    state["reapplied"] = result
    watch.save()
    text = ", ".join(f"{n} {section}" for section, n in counts.items()) or "nothing"
    try:
        watch.call("notify", title="Watch was reset", body=f"Restored: {text}." + (f" Failed: {len(errors)}." if errors else ""))
    except SystemExit as e:
        watch.say(str(e))
    return {"reset": True, **result}, FAILED if errors else OK
