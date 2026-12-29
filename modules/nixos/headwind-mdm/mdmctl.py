"""mdmctl: what a phone in Headwind MDM reports, and the messages that setting up an app needs.

Talks to the server's database (MDMCTL_PSQL). The phone gets a message at its next poll, up to about
a minute later while it is online, otherwise when it is back. No command here locks, resets or wipes a phone."""

import argparse
import hashlib
import json
import os
import re
import secrets
import shlex
import subprocess
import sys

NUMBER = r"[A-Za-z0-9._-]+"
PACKAGE = r"[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+"
AGENT = "com.hmdm.launcher"
# Of the agent's report. Never shown: location, phone number, IMEI, SIM, serial number.
REPORTED = ("model", "androidVersion", "mdmMode", "batteryLevel", "defaultLauncher")


def shaped(pattern):
    def parse(text):
        if not re.fullmatch(pattern, text):
            raise argparse.ArgumentTypeError(f"{text!r} is not valid here")
        return text
    return parse


def sql(text, **values):
    """Values go in on stdin, quoted by psql; none is ever in an argument list."""
    for v in values.values():
        assert "\n" not in v and "\\" not in v
    sets = "".join("\\set {} '{}'\n".format(k, v.replace("'", "''")) for k, v in values.items())
    r = subprocess.run([*shlex.split(os.environ["MDMCTL_PSQL"]), "-v", "VERBOSITY=terse", "-tA", "-f", "-"], input=sets + text, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"database: {r.stderr.strip()[:300]}")
    return r.stdout.strip()


def known(number):
    if sql("SELECT count(*) FROM devices WHERE number = :'number';", number=number) != "1":
        sys.exit(f"{number}: no such phone")


def push(number, kind, payload=None):
    known(number)
    sql(
        """WITH m AS (INSERT INTO pushMessages (messageType, deviceId, payload)
             SELECT :'kind', id, NULLIF(:'payload', '') FROM devices WHERE number = :'number' RETURNING id)
           INSERT INTO pendingPushes (messageId, status, createTime)
             SELECT id, 0, (extract(epoch FROM clock_timestamp()) * 1000)::bigint FROM m;""",
        number=number, kind=kind, payload=json.dumps(payload) if payload else "",
    )
    return {"sent": kind, "to": number}


def show(number, kind, payload):
    """Something on the phone's screen. While the agent's own activity runs it ends a configuration update, installs
    included, by going to the home screen, and it gets all waiting messages at once: an update would cover this."""
    known(number)
    if sql(
        """SELECT count(*) FROM pendingPushes p JOIN pushMessages m ON m.id = p.messageId JOIN devices d ON d.id = m.deviceId
           WHERE d.number = :'number' AND p.status = 0 AND m.messageType = 'configUpdated';""", number=number) != "0":
        sys.exit("the phone has not fetched its last configuration update yet, which would cover this: try again when `status` shows waiting 0")
    return push(number, kind, payload)


def status(a):
    rows = sql(
        """SELECT json_build_object('number', d.number, 'configuration', c.name, 'lastUpdate', d.lastUpdate / 1000,
             'info', d.infojson, 'apps', (SELECT json_agg(json_build_object('pkg', a.pkg, 'want', v.versionCode,
                 'version', v.version, 'install', v.url IS NOT NULL) ORDER BY a.pkg)
               FROM configurationApplications ca JOIN applications a ON a.id = ca.applicationId
               JOIN applicationVersions v ON v.id = ca.applicationVersionId WHERE ca.configurationId = c.id),
             'waiting', (SELECT count(*) FROM pendingPushes p JOIN pushMessages m ON m.id = p.messageId
               WHERE m.deviceId = d.id AND p.status = 0))
           FROM devices d JOIN configurations c ON c.id = d.configurationId ORDER BY d.number;"""
    )
    phones = [json.loads(r) for r in rows.split("\n") if r]
    if a.number:
        phones = [p for p in phones if p["number"] == a.number] or sys.exit(f"{a.number}: no such phone")
    for p in phones:
        # Anybody can send a report in the phone's name: whatever is in it, this must not fail.
        info = p.pop("info")
        info = info if isinstance(info, dict) else {}
        p["reported"] = {k: info.get(k) for k in REPORTED}
        listed = info.get("applications")
        there = {x["pkg"]: x.get("version") for x in (listed if isinstance(listed, list) else [])
                 if isinstance(x, dict) and isinstance(x.get("pkg"), str)}
        apps = p.pop("apps") or []
        p["managed"] = {x["pkg"]: {"wanted": x["version"], "installed": there.get(x["pkg"])} for x in apps if x["install"]}
        p["present"] = {x["pkg"]: x["pkg"] in there for x in apps if not x["install"]}
    return phones


def expect(a):
    """A token that only this phone gets, for this app; prints its hash, never the token."""
    known(a.number)
    token = secrets.token_hex(32)
    done = sql(
        """BEGIN;
           SELECT FROM devices WHERE number = :'number' FOR UPDATE;  -- two at once would leave two rows
           DELETE FROM deviceApplicationSettings WHERE name = 'enrollToken'
             AND extRefId = (SELECT id FROM devices WHERE number = :'number')
             AND applicationId IN (SELECT id FROM applications WHERE pkg = :'pkg');
           INSERT INTO deviceApplicationSettings (applicationId, name, type, value, readonly, extRefId, lastUpdate)
             SELECT a.id, 'enrollToken', 'STRING', :'token', true, d.id, (extract(epoch FROM clock_timestamp()) * 1000)::bigint
             FROM applications a, devices d WHERE a.pkg = :'pkg' AND a.customerId = 1 AND d.number = :'number' RETURNING id;
           COMMIT;""",
        number=a.number, pkg=a.package, token=token,
    )
    if not done:
        sys.exit(f"{a.package}: the server does not know this app")
    push(a.number, "configUpdated")
    return {"sha256": hashlib.sha256(token.encode()).hexdigest(), "next": "pebblectl expect <sha256>"}


def forget(a):
    """An empty string in its place (the quotes are the agent's syntax): for an app without any setting the agent
    changes nothing, and the token would stay on the phone."""
    known(a.number)
    sql(
        """UPDATE deviceApplicationSettings SET value = '""' WHERE name = 'enrollToken'
             AND extRefId = (SELECT id FROM devices WHERE number = :'number')
             AND applicationId IN (SELECT id FROM applications WHERE pkg = :'pkg');""",
        number=a.number, pkg=a.package,
    )
    return push(a.number, "configUpdated")


def screen(a):
    """Opens a settings screen on the phone; the person decides there."""
    if a.what == "battery":
        intent = {"action": "android.settings.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS", "data": f"package:{a.package}"}
    elif a.what == "updates":
        intent = {"action": "android.settings.MANAGE_UNKNOWN_APP_SOURCES", "data": f"package:{a.package}"}
    else:
        if not a.listener:
            sys.exit("notifications: give --listener, the class of the app's listener service")
        intent = {
            "action": "android.settings.NOTIFICATION_LISTENER_DETAIL_SETTINGS",
            "extra": {"android.provider.extra.NOTIFICATION_LISTENER_COMPONENT_NAME": f"{a.package}/{a.listener}"},
        }
    return show(a.number, "intent", intent)


def uninstall(a):
    if a.package == AGENT:
        sys.exit("the agent manages the phone: without it nobody could any more")
    if not a.person_agreed:
        sys.exit("this deletes the app and its data on the phone: ask the person, then add --person-agreed")
    return push(a.number, "uninstallApp", {"pkg": a.package})


def main():
    p = argparse.ArgumentParser(prog="mdmctl", description=__doc__)
    sub = p.add_subparsers(dest="command", required=True, metavar="command")

    def cmd(name, text, run, package=True):
        s = sub.add_parser(name, help=text)
        s.add_argument("number", type=shaped(NUMBER), help="device number", **({} if name != "status" else {"nargs": "?"}))
        if package:
            s.add_argument("package", type=shaped(PACKAGE))
        s.set_defaults(run=run)
        return s

    cmd("status", "what the phone reported last, its apps and waiting messages", status, package=False)
    cmd("sync", "fetch the configuration now, installing what is missing", lambda a: push(a.number, "configUpdated"), package=False)
    cmd("start", "open an app on the phone's screen", lambda a: show(a.number, "runApp", {"pkg": a.package}))
    cmd("expect", "give the app on this phone a token that proves whose key it is", expect)
    cmd("forget", "take that token back", forget)
    s = cmd("screen", "open a settings screen for the person to decide on", screen)
    s.add_argument("what", choices=("battery", "notifications", "updates"))
    s.add_argument("--listener", type=shaped(PACKAGE), help="notifications: class of the listener service")
    s = cmd("uninstall", "remove an app and its data", uninstall)
    s.add_argument("--person-agreed", action="store_true")
    a = p.parse_args()
    json.dump(a.run(a), sys.stdout, indent=2)
    print()


if __name__ == "__main__":
    main()
