"""Unit tests of selfheal.py's tang peer override gate (decision D19).

Run by the flake check `self-heal-peer-gate` (flake.nix): python3 with
selfheal.py next to this file. No root, no network: query_peer and the
clocks are stubbed, state lives in a temporary directory.
"""

import errno
import hashlib
import io
import json
import os
import tempfile
import time
import unittest
from unittest import mock

import selfheal as sh

H = 3600
WINDOW = 1 * H
OVERRIDE = 6 * H
STAGGER = 1 * H
BOOT = "boot-now"


class Gate(unittest.TestCase):
    """peer_override_allowed(seen, began, up, wall_now, boot, window)"""

    def allowed(self, seen, incident_start, up, wall_now=1_000_000, boot=BOOT, began=None):
        if began is None:
            # our outage began this boot at uptime incident_start
            began = {"at": wall_now - (up - incident_start), "bootId": boot, "uptime": incident_start}
        return sh.peer_override_allowed(seen, began, up, wall_now, boot, WINDOW)[0]

    # same boot: the uptime clock
    def test_seen_shortly_before_outage(self):
        seen = {"at": 0, "bootId": BOOT, "uptime": 5000 - 300}
        self.assertTrue(self.allowed(seen, 5000, 5000 + 7 * H))

    def test_seen_exactly_window_before(self):
        seen = {"at": 0, "bootId": BOOT, "uptime": 5000}
        self.assertTrue(self.allowed(seen, 5000 + WINDOW, 5000 + WINDOW + 7 * H))

    def test_seen_just_over_window_before(self):
        seen = {"at": 0, "bootId": BOOT, "uptime": 5000}
        self.assertFalse(self.allowed(seen, 5000 + WINDOW + 1, 5000 + WINDOW + 7 * H))

    def test_seen_long_before(self):
        seen = {"at": 0, "bootId": BOOT, "uptime": 100}
        self.assertFalse(self.allowed(seen, 100 + 3 * H, 100 + 10 * H))

    def test_seen_during_outage(self):
        # the peer answered after our outage began (it then went away)
        seen = {"at": 0, "bootId": BOOT, "uptime": 9000}
        self.assertTrue(self.allowed(seen, 5000, 5000 + 7 * H))

    def test_no_record(self):
        self.assertFalse(self.allowed(None, 5000, 5000 + 7 * H))
        self.assertFalse(self.allowed({}, 5000, 5000 + 7 * H))
        self.assertFalse(self.allowed({"at": "garbage"}, 5000, 5000 + 7 * H))

    def test_same_boot_ignores_wall_clock_jump(self):
        # NTP stepped the wall clock by a day after the sighting: uptime decides
        seen = {"at": 1_000_000 - 86400 * 3, "bootId": BOOT, "uptime": 4900}
        self.assertTrue(self.allowed(seen, 5000, 5000 + 7 * H, wall_now=1_000_000))

    def test_same_boot_future_uptime(self):
        seen = {"at": 0, "bootId": BOOT, "uptime": 50 * H}
        self.assertFalse(self.allowed(seen, 5000, 5000 + 7 * H))

    # an earlier boot (state persisted across our reboot): the wall clock
    def test_previous_boot_seen_before_outage(self):
        wall_now, up, inc = 1_000_000, 2 * H, 1000   # outage began at wall 1_000_000 - 2h + 1000
        start_wall = wall_now - (up - inc)
        seen = {"at": start_wall - 30 * 60, "bootId": "old", "uptime": 99999}
        self.assertTrue(self.allowed(seen, inc, up, wall_now=wall_now))

    def test_previous_boot_seen_long_before(self):
        wall_now, up, inc = 1_000_000, 8 * H, 1000
        start_wall = wall_now - (up - inc)
        seen = {"at": start_wall - 2 * H, "bootId": "old", "uptime": 1}
        self.assertFalse(self.allowed(seen, inc, up, wall_now=wall_now))

    def test_previous_boot_future_stamp(self):
        # a bad RTC wrote a stamp in the future: unknown, never
        seen = {"at": 1_000_000 + 3 * 86400, "bootId": "old", "uptime": 1}
        self.assertFalse(self.allowed(seen, 1000, 8 * H, wall_now=1_000_000))

    def test_previous_boot_missing_uptime_uses_wall(self):
        seen = {"at": 1_000_000 - 7 * H - 600, "bootId": BOOT}
        self.assertTrue(self.allowed(seen, 1000, 1000 + 7 * H, wall_now=1_000_000))

    # the outage began in an earlier boot (lastReachable persisted)
    def test_outage_and_sighting_in_earlier_boot(self):
        # both stamps from boot "old": uptime comparison, wall clock ignored
        began = {"at": 5, "bootId": "old", "uptime": 10 * H}
        seen = {"at": 1, "bootId": "old", "uptime": 10 * H - 600}
        self.assertTrue(self.allowed(seen, 0, 3 * H, wall_now=1_000_000, began=began))
        seen = {"at": 1, "bootId": "old", "uptime": 10 * H - 2 * H}
        self.assertFalse(self.allowed(seen, 0, 3 * H, wall_now=1_000_000, began=began))

    def test_outage_earlier_boot_sighting_this_boot(self):
        # the peer answered after our reboot (during the outage): allowed
        began = {"at": 1_000_000 - 9 * H, "bootId": "old", "uptime": 10 * H}
        seen = {"at": 0, "bootId": BOOT, "uptime": 600}
        self.assertTrue(self.allowed(seen, 0, 3 * H, wall_now=1_000_000, began=began))

    def test_wall_clock_behind_after_reboot_same_boot_stamps(self):
        # both stamps from the previous boot, our wall clock now far behind
        # (no NTP while cut off): the uptime comparison still decides
        began = {"at": 5_000_000, "bootId": "old", "uptime": 10 * H}
        seen = {"at": 5_000_000 - 600, "bootId": "old", "uptime": 10 * H - 600}
        self.assertTrue(self.allowed(seen, 0, 3 * H, wall_now=1_000_000, began=began))


class Decide(unittest.TestCase):
    """peer_decide end to end with a stubbed peer and state dir."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.up = 0.0
        self.wall = 2_000_000.0
        self.boot = BOOT
        self.peer = None   # what query_peer returns
        sh.CFG.clear()
        sh.CFG.update({
            "stateDir": self.tmp.name, "metricsDir": os.path.join(self.tmp.name, "run"),
            "watchdog": {"tangPeer": "som", "peerOverride": OVERRIDE, "peerStagger": STAGGER,
                         "peerRecent": 30 * 60, "interval": 60, "peerSeenWindow": WINDOW,
                         "peerSeenRefresh": 300},
        })
        self.patches = [
            mock.patch.object(sh, "query_peer", lambda: self.peer),
            mock.patch.object(sh, "wd_uptime", lambda: self.up),
            mock.patch.object(sh, "wd_now", lambda: self.wall),
            mock.patch.object(sh, "boot_id", lambda: self.boot),
            mock.patch.object(sh, "host", lambda: self.me),
            mock.patch.object(sh, "log", lambda *a, **k: None),
            mock.patch.object(sh, "ensure_dirs", lambda: os.makedirs(self.tmp.name, exist_ok=True)),
        ]
        self.me = "vit"
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in self.patches:
            p.stop()
        self.tmp.cleanup()

    def advance(self, s):
        self.up += s
        self.wall += s

    def tick_idle(self, every=60, until=None, reachable=True):
        """Ticks without a reboot intent up to uptime `until`: peer_refresh,
        and while we are reachable (ok) the lastReachable stamp, as
        cmd_wd_tick does."""
        while self.up < until:
            if reachable:
                st = sh.wd_state()
                st["lastReachable"] = sh.stamp_now()
                sh.wd_save(st)
            sh.peer_refresh()
            self.advance(every)

    def reboot(self, up_after=60):
        """Our reboot: new boot id, uptime restarts, wall clock moves on;
        state in /var/lib survives."""
        self.boot = self.boot + "+"
        self.wall += up_after
        self.up = up_after

    def decide(self, incident_start):
        return sh.peer_decide(self.up - incident_start, 10 * H, self.wall - 10 * H)

    def test_single_wedged_machine_self_heals(self):
        # som answers while we're fine; our outage begins at 3 h; som
        # unreachable from then on (it is fine, WE are cut off)
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=3 * H)
        start = self.up
        self.peer = None
        self.advance(OVERRIDE + STAGGER - 60)
        self.assertEqual(self.decide(start)[0], "peer-down")
        self.advance(120)
        self.assertIsNone(self.decide(start))

    def test_lower_name_overrides_at_6h(self):
        self.me = "som"
        sh.CFG["watchdog"]["tangPeer"] = "vit"
        self.peer = {"host": "vit", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=1 * H)
        start = self.up
        self.peer = None
        self.advance(OVERRIDE - 1)
        self.assertEqual(self.decide(start)[0], "peer-down")
        self.advance(2)
        self.assertIsNone(self.decide(start))

    def test_peer_down_since_before_outage_never(self):
        # som last answered 2 h before our outage began (a LAN outage that
        # first cut som, then us): never overridden, not even after days
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=1 * H)
        self.peer = None
        self.tick_idle(until=3 * H)
        start = self.up
        for hours in (6, 7, 8, 24, 72):
            self.up = start + hours * H
            self.wall = 2_000_000 + self.up
            self.assertEqual(self.decide(start)[0], "peer-unseen", hours)

    def test_reboot_mid_outage_keeps_outage_start(self):
        # single wedged machine, peer healthy but unreachable from us: the
        # override reboot didn't fix it; after the reboot the outage still
        # began before it (lastReachable persisted): the next try (daily
        # cap permitting) is still allowed, never locked out
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=3 * H)
        self.peer = None
        start = self.up
        self.advance(OVERRIDE + STAGGER + 60)
        self.assertIsNone(self.decide(start))
        self.reboot()
        start2 = self.up   # this boot's incident starts now
        for hours in (7, 24, 48):
            self.up = start2 + hours * H
            self.wall += 1   # any wall clock: the two stamps share a boot
            self.assertIsNone(self.decide(start2), hours)

    def test_one_tick_flap_keeps_outage_start(self):
        # cut off 2 h, one tick of noroute/upstream (incidentStart reset,
        # not reachable), cut off again: the start stays at lastReachable
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=3 * H)
        self.peer = None
        self.tick_idle(until=5 * H, reachable=False)
        start2 = self.up
        self.advance(OVERRIDE + STAGGER + 60)
        self.assertIsNone(self.decide(start2))

    def test_brief_recovery_refreshes_at_once(self):
        # back to ok for one tick after a long outage: the probe stamp is
        # dropped by cmd_wd_tick, so this tick asks the peer
        calls = []
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        with mock.patch.object(sh, "query_peer", lambda: calls.append(1) or self.peer):
            sh.peer_refresh()
            self.advance(60)
            sh.peer_refresh()
            self.assertEqual(len(calls), 1)
            os.unlink(sh.wd_path("peer-probe.json"))
            sh.peer_refresh()
            self.assertEqual(len(calls), 2)

    def test_previous_boot_stamps_without_reachable_record(self):
        # upgraded machine: no lastReachable yet; falls back to this boot's
        # incident start
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=2 * H, reachable=False)
        self.peer = None
        start = self.up
        self.advance(OVERRIDE + STAGGER + 60)
        self.assertIsNone(self.decide(start))

    def test_unknown_peer_first_boot_never(self):
        # no history at all (fresh install, peer never answered)
        start = self.up
        self.advance(30 * H)
        self.assertEqual(self.decide(start)[0], "peer-unseen")
        self.assertFalse(os.path.exists(sh.peer_seen_path()))

    def test_staggered_outage_never_overrides(self):
        # The LAN fails in steps: the peer stopped answering 2 h before our
        # own outage began (failed refreshes meanwhile): never overridden.
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=2 * H)
        self.peer = None
        self.tick_idle(until=4 * H + 61)
        start = self.up
        self.advance(20 * H)
        self.assertEqual(self.decide(start)[0], "peer-unseen")

    def test_refresh_rate_limited_and_persisted(self):
        calls = []
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        with mock.patch.object(sh, "query_peer", lambda: calls.append(1) or self.peer):
            self.tick_idle(every=60, until=30 * 60)
        self.assertEqual(len(calls), 6)  # every 5 min over 30 min of 1 min ticks
        rec = json.load(open(sh.peer_seen_path()))
        self.assertEqual(rec["bootId"], BOOT)
        self.assertEqual(rec["peerBootId"], "x")

    def test_record_survives_our_reboot(self):
        # seen in the previous boot 20 min before it ended; we reboot and
        # are cut off 5 min after boot (reachable in between): wall clock
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=2 * H)
        self.peer = None
        self.advance(20 * 60)
        self.reboot(up_after=60)
        self.tick_idle(until=5 * 60)
        start = self.up
        self.advance(OVERRIDE + STAGGER + 60)
        self.assertIsNone(self.decide(start))

    def test_record_from_previous_boot_too_old(self):
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.tick_idle(until=2 * H)
        self.peer = None
        self.advance(2 * H)
        self.reboot(up_after=60)
        self.tick_idle(until=120)
        start = self.up
        self.advance(OVERRIDE + STAGGER + 60)
        self.assertEqual(self.decide(start)[0], "peer-unseen")

    def test_refresh_after_reboot_not_suppressed(self):
        # a probe stamp from the previous boot never suppresses the refresh
        calls = []
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        with mock.patch.object(sh, "query_peer", lambda: calls.append(1) or self.peer):
            sh.peer_refresh()
            self.boot, self.up = "boot-2", 60
            sh.peer_refresh()
            # the fake clock may move back (tests): a negative age refreshes
            self.up = 10
            sh.peer_refresh()
        self.assertEqual(len(calls), 3)

    def test_peer_reachable_gates_unchanged(self):
        self.peer = {"host": "som", "bootId": "x", "uptime": 60}
        self.assertEqual(self.decide(self.up)[0], "peer-recent")
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H, "rebooting": True}
        self.assertEqual(self.decide(self.up)[0], "peer-rebooting")
        self.peer = {"host": "som", "bootId": "x", "uptime": 99 * H}
        self.assertIsNone(self.decide(self.up))
        # each answer is recorded
        self.assertTrue(os.path.exists(sh.peer_seen_path()))

    def test_no_peer_configured(self):
        sh.CFG["watchdog"]["tangPeer"] = None
        self.assertIsNone(self.decide(self.up))
        sh.peer_refresh()
        self.assertFalse(os.path.exists(sh.peer_seen_path()))


class EmergencyActive(unittest.TestCase):
    def ask(self, units, rc=0):
        def run(cmd, **kw):
            state, job = units.get(cmd[-1], ("inactive", ""))
            out = f"ActiveState={state}\n" + (f"Job={job}\n" if job else "")
            return mock.Mock(returncode=rc, stdout=out if rc == 0 else "")
        with mock.patch.object(sh, "run", run):
            return sh.emergency_active()

    def test_queued_behind_the_units_it_stops(self):
        self.assertIs(self.ask({"emergency.target": ("inactive", "1234")}), True)
        self.assertIs(self.ask({"rescue.target": ("inactive", "7")}), True)

    def test_reached_left_unknown(self):
        self.assertIs(self.ask({"emergency.service": ("active", "")}), True)
        self.assertIs(self.ask({"emergency.target": ("activating", "3")}), True)
        self.assertIs(self.ask({}), False)
        self.assertIs(self.ask({"emergency.target": ("deactivating", "9")}), False)
        self.assertIsNone(self.ask({}, rc=1))


class BootGate(unittest.TestCase):
    """The boot gate's reachability items and decisions (part 3), with the
    probes stubbed: health("boot"), check_reach, upstream_boot,
    boot_peer_override, pin_running_default."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        os.makedirs(os.path.join(d, "boot", "loader", "entries"))
        sh.CFG.clear()
        sh.CFG.update({
            "stateDir": os.path.join(d, "state"), "metricsDir": os.path.join(d, "run"),
            "hostName": "vit", "sshUnit": "sshd.service", "sshPorts": [22],
            "meshUnits": ["yggdrasil.service"], "anchors": ["a1", "a2"], "anchorsPublic": ["p1"],
            "internetProbes": ["i1"], "roaming": False, "unattendedReboot": True,
            "bootCounting": True, "bootTries": 2, "bootRequireGateway": False, "bootRequireReach": True,
            "bootCoreUnits": ["dbus.service", "systemd-logind.service", "NetworkManager.service"],
            "bootMountPoint": os.path.join(d, "boot"), "bootTangPeers": [],
            "bootDefaultRoot": os.path.join(d, "gcroots", "selfheal-boot-default"),
            "watchdog": {"tangPeer": "som", "peerSeenWindow": 3600},
        })
        os.makedirs(sh.CFG["stateDir"])
        self.store = os.path.join(d, "store")
        os.makedirs(self.store)
        os.makedirs(os.path.join(d, "gcroots"))
        self.units = {u: True for u in sh.CFG["bootCoreUnits"] + ["sshd.service", "yggdrasil.service"]}
        self.anchors = set()
        self.inet = False
        self.gws = [("192.168.8.1", "wlo1")]
        self.boot = "boot-now"
        self.patches = [
            mock.patch.object(sh, "unit_active", lambda u: self.units.get(u, False)),
            mock.patch.object(sh, "listening_ports", lambda: {22} if self.units["sshd.service"] else set()),
            mock.patch.object(sh, "reachable", lambda a, **kw: ["tcp"] if a in self.anchors else []),
            mock.patch.object(sh, "reachable_set", lambda addrs, **kw: [a for a in addrs if (a in self.anchors) or (a.startswith("i") and self.inet)]),
            mock.patch.object(sh, "default_gateways", lambda: self.gws),
            mock.patch.object(sh, "gateway_answers", lambda g, d: True),
            mock.patch.object(sh, "boot_id", lambda: self.boot),
            mock.patch.object(sh, "STORE_DIR", self.store),
        ]
        for p in self.patches:
            p.start()

    def tearDown(self):
        for p in self.patches:
            p.stop()
        self.tmp.cleanup()

    def items(self):
        h = sh.health("boot")
        return h["healthy"], {i["name"]: i["ok"] for i in h["items"]}, h

    def test_healthy_needs_anchor(self):
        ok, items, _ = self.items()
        self.assertFalse(ok)
        self.assertFalse(items["reach"])
        self.anchors = {"a2"}
        ok, items, _ = self.items()
        self.assertTrue(ok, items)

    def test_broken_dbus_is_unhealthy_even_with_anchors(self):
        # the 2026-12-16 generation: sshd up, D-Bus and NetworkManager down
        self.anchors = {"a1"}
        self.units["dbus.service"] = False
        self.units["NetworkManager.service"] = False
        ok, items, h = self.items()
        self.assertFalse(ok)
        self.assertFalse(items["unit:dbus.service"])
        with mock.patch.object(sh, "unit_failed", lambda u: u == "dbus.service"):
            self.assertTrue(sh.own_units_failed(h))
        # merely inactive (still starting), not failed: no override
        with mock.patch.object(sh, "unit_failed", lambda u: False):
            self.assertFalse(sh.own_units_failed(h))

    def test_mesh_daemon_down_is_unhealthy(self):
        self.anchors = {"a1"}
        self.units["yggdrasil.service"] = False
        self.assertFalse(self.items()[0])

    def test_seen_from_outside_counts(self):
        sh.record_seen("selfheal confirm over ssh from 200::1")
        ok, items, _ = self.items()
        self.assertTrue(ok, items)
        # a token from an earlier boot does not
        self.boot = "boot-later"
        self.assertFalse(self.items()[0])

    def test_loopback_ssh_is_not_outside(self):
        sh_own = mock.patch.object(sh, "own_addresses", lambda: {"192.168.8.112"})
        sh_own.start()
        self.addCleanup(sh_own.stop)
        with mock.patch.dict(os.environ, {"SSH_CONNECTION": "192.168.8.112 4000 192.168.8.112 22"}):
            sh.record_seen_from_ssh("selfheal confirm")
        self.assertFalse(self.items()[0])
        with mock.patch.dict(os.environ, {"SSH_CONNECTION": "::1 4000 ::1 22"}):
            sh.record_seen_from_ssh("selfheal confirm")
        self.assertFalse(self.items()[0])
        with mock.patch.dict(os.environ, {"SSH_CONNECTION": "200:1b7::1 4000 200::2 22"}):
            sh.record_seen_from_ssh("selfheal confirm")
        self.assertTrue(self.items()[0])

    def test_reach_off_is_old_gate(self):
        sh.CFG["bootRequireReach"] = False
        ok, items, _ = self.items()
        self.assertTrue(ok)
        self.assertNotIn("reach", items)

    def test_roaming_offline_blessed(self):
        sh.CFG["roaming"] = True
        self.gws = []
        self.assertTrue(self.items()[0])
        # an uplink but no internet (captive portal): still fine
        self.gws = [("10.0.0.1", "wlan0")]
        self.assertTrue(self.items()[0])
        # internet up while no anchor answers: the overlays are broken
        self.inet = True
        ok, items, _ = self.items()
        self.assertFalse(ok)
        self.anchors = {"a1"}
        self.assertTrue(self.items()[0])

    def test_roaming_still_needs_core_units(self):
        sh.CFG["roaming"] = True
        self.gws = []
        self.units["dbus.service"] = False
        self.assertFalse(self.items()[0])

    def test_upstream_outage_detected(self):
        # gateway answers, internet and public anchors silent, only reach fails
        _, _, h = self.items()
        self.assertTrue(sh.upstream_boot(h))
        # internet up, anchors silent on their public addresses too: the
        # anchors are down = upstream (as upstream_only)
        self.inet = True
        self.assertTrue(sh.upstream_boot(h))
        self.anchors = {"p1"}  # internet up and the public address answers: our overlays are broken
        _, _, h = self.items()
        self.assertFalse(sh.upstream_boot(h))

    def test_upstream_not_when_units_down(self):
        self.units["NetworkManager.service"] = False
        _, _, h = self.items()
        self.assertFalse(sh.upstream_boot(h))

    def write_seen(self, seconds_before_boot):
        up = 300.0
        d = os.path.join(sh.CFG["stateDir"], "watchdog")
        os.makedirs(d, exist_ok=True)
        boot_wall = 1_000_000 - up
        with open(os.path.join(d, "peer-seen.json"), "w") as f:
            json.dump({"at": boot_wall - seconds_before_boot, "bootId": "boot-before", "uptime": 5000}, f)
        return up

    def peer_override(self, seconds_before_boot=None):
        up = self.write_seen(seconds_before_boot) if seconds_before_boot is not None else 300.0
        real_open = open

        def fake_open(p, *a, **kw):
            if p == "/proc/uptime":
                return io.StringIO(f"{up} 0")
            return real_open(p, *a, **kw)
        with mock.patch.object(sh, "now", lambda: 1_000_000), mock.patch("builtins.open", fake_open):
            return sh.boot_peer_override()

    def test_peer_override_recent_sighting(self):
        allowed, why = self.peer_override(10 * 60)
        self.assertTrue(allowed, why)

    def test_peer_override_old_sighting(self):
        allowed, why = self.peer_override(3 * H)
        self.assertFalse(allowed, why)

    def test_peer_override_no_record(self):
        allowed, _ = self.peer_override(None)
        self.assertFalse(allowed)

    def test_blocker_tang_override(self):
        sh.CFG["bootTangPeers"] = [{"address": "fe80::1", "dev": "wlo1"}]
        with mock.patch.object(sh, "tcp_answers", lambda *a, **k: False), \
             mock.patch.object(sh, "hold", lambda: None), \
             mock.patch.object(sh, "switch_running", lambda: None):
            c = ("nixos-x.conf", 1, 1)
            self.assertTrue(sh.boot_reboot_blocker(c, "indeterminate").startswith(sh.NO_TANG_PEER))
            self.assertIsNone(sh.boot_reboot_blocker(c, "indeterminate", tang_override=True))
            # the override lifts the Tang rule only: tries cap, blessed, laptops still win
            self.assertIsNotNone(sh.boot_reboot_blocker(("nixos-x.conf", 0, 3), "dirty", tang_override=True))
            self.assertIsNotNone(sh.boot_reboot_blocker(c, "good", tang_override=True))
            sh.CFG["unattendedReboot"] = False
            self.assertIsNotNone(sh.boot_reboot_blocker(c, "indeterminate", tang_override=True))

    def efivars(self, values):
        d = os.path.join(self.tmp.name, "efivars")
        os.makedirs(d, exist_ok=True)
        for k, v in values.items():
            with open(os.path.join(d, f"{k}-{sh.LOADER_GUID}"), "wb") as f:
                f.write(b"\x07\0\0\0" + (v + "\0").encode("utf-16-le"))
        return mock.patch.object(sh, "LOADER_VARS", d)

    def entry(self, name):
        open(os.path.join(sh.CFG["bootMountPoint"], "loader", "entries", name), "w").close()

    def run_pin(self, efi, status, after_bless=False):
        calls = []
        with self.efivars(efi), \
             mock.patch.object(sh, "bless_status", lambda: status), \
             mock.patch.object(sh, "run", lambda cmd, **kw: calls.append(cmd) or mock.Mock(returncode=0, stderr="")):
            sh.pin_running_default(after_bless=after_bless)
        return calls

    def test_pin_running_default_first_rollout(self):
        self.entry("nixos-old.conf")
        self.entry("nixos-new+2.conf")
        self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-old.conf"}, "clean"),
                         [["bootctl", "set-default", "nixos-old.conf"]])

    def test_pin_not_on_unblessed_boot(self):
        self.entry("nixos-new+1-1.conf")
        self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-new.conf"}, "indeterminate"), [])
        self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-new.conf"}, "indeterminate", True), [])

    def test_pin_never_names_a_counted_file(self):
        # bless status good but the rename did not happen (crash before
        # systemd-bless-boot): the default must not point at a counted file
        self.entry("nixos-new+1-1.conf")
        self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-new.conf"}, "good", True), [])

    def test_pin_keeps_existing_default(self):
        self.entry("nixos-old.conf")
        self.booting("nixos-older.conf", "older")
        self.entry("memtest.conf")  # not NixOS: someone's own choice
        for cur in ("nixos-older.conf", "memtest.conf"):
            self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-old.conf", "LoaderEntryDefault": cur}, "good"), [])

    def test_after_bless_moves_default(self):
        self.entry("nixos-new.conf")
        self.entry("nixos-older.conf")
        self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-new.conf", "LoaderEntryDefault": "nixos-older.conf"}, "good", True),
                         [["bootctl", "set-default", "nixos-new.conf"]])

    def test_pin_replaces_default_whose_entry_is_gone(self):
        self.entry("nixos-old.conf")
        self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-old.conf", "LoaderEntryDefault": "nixos-gc.conf"}, "good"),
                         [["bootctl", "set-default", "nixos-old.conf"]])

    def dated_entry(self, date, counter="", gen=7):
        """An entry file as the installer writes it (counter None: only its
        id); returns its id."""
        text = f"title X (Generation {gen} L, built on {date})\nversion {gen}\noptions init=/s/init quiet\nsort-key nixos"
        stem = f"nixos-{hashlib.sha256(text.encode()).hexdigest()}"
        if counter is not None:
            with open(os.path.join(sh.CFG["bootMountPoint"], "loader", "entries", f"{stem}{counter}.conf"), "w") as f:
                f.write(text)
        return f"{stem}.conf"

    def entry_names(self):
        return sorted(os.listdir(os.path.join(sh.CFG["bootMountPoint"], "loader", "entries")))

    def renamed(self, counted=True):
        """amy, 2026-12-31: booted and blessed as `gone`, now there as new+2."""
        gone = self.dated_entry("2026-12-30", None)
        new = self.dated_entry("2026-12-31", "+2")
        other = self.dated_entry("2026-12-31", "+2", gen=8)
        efi = {"LoaderEntrySelected": gone, "LoaderEntryDefault": gone}
        if counted:
            efi["LoaderBootCountPath"] = "\\loader\\entries\\" + gone.replace(".conf", "+0-2.conf")
        return efi, new, other.replace(".conf", "+2.conf")

    def test_renamed_running_entry_is_good_again(self):
        self.units["systemd-bless-boot.service"] = self.units["selfheal-boot-healthy.service"] = True
        efi, new, other = self.renamed()
        self.assertEqual(self.run_pin(efi, "unknown"), [["bootctl", "set-default", new]])
        self.assertEqual(self.entry_names(), sorted([new, other]))

    def test_renamed_entry_of_an_uncounted_boot(self):
        efi, new, other = self.renamed(counted=False)
        self.assertEqual(self.run_pin(efi, "unknown"), [["bootctl", "set-default", new]])
        self.assertEqual(self.entry_names(), sorted([new, other]))

    def test_renamed_entry_of_an_unblessed_boot_keeps_its_tries(self):
        efi, new, other = self.renamed()
        self.assertEqual(self.run_pin(efi, "unknown"), [])
        self.assertEqual(self.entry_names(), sorted([new.replace(".conf", "+2.conf"), other]))

    def test_never_booted_entry_is_not_blessed(self):
        gone = self.dated_entry("2026-12-30", None)
        other = self.dated_entry("2026-12-31", "+2", gen=8)
        self.assertEqual(self.run_pin({"LoaderEntrySelected": gone}, "unknown"), [])
        self.assertEqual(self.entry_names(), [other.replace(".conf", "+2.conf")])

    def test_unreadable_count_path_is_no_uncounted_boot(self):
        efi, new, other = self.renamed(counted=False)
        real_open = open

        def fake_open(p, *a, **kw):
            if "LoaderBootCountPath" in str(p):
                raise OSError(errno.EIO, "Input/output error")
            return real_open(p, *a, **kw)
        with mock.patch("builtins.open", fake_open):
            self.assertEqual(self.run_pin(efi, "unknown"), [])
            self.assertEqual(self.entry_names(), sorted([new.replace(".conf", "+2.conf"), other]))
            # the units say that it was blessed: that is enough
            self.units["systemd-bless-boot.service"] = self.units["selfheal-boot-healthy.service"] = True
            self.assertEqual(self.run_pin(efi, "unknown"), [["bootctl", "set-default", new]])

    # the GC root of the default's system
    ROOT = "selfheal-boot-default"

    def booting(self, name, system, there=True):
        """An entry that boots `system`; returns its store path."""
        top = os.path.join(self.store, system)
        if there:
            os.makedirs(top, exist_ok=True)
        with open(os.path.join(sh.CFG["bootMountPoint"], "loader", "entries", name), "w") as f:
            f.write(f"title t\nversion 7\noptions init={top}/init quiet\n")
        return top

    def roots(self):
        d = os.path.dirname(sh.CFG["bootDefaultRoot"])
        return {n: os.readlink(os.path.join(d, n)) for n in os.listdir(d)}

    def test_default_that_stays_is_rooted(self):
        old = self.booting("nixos-old.conf", "old")
        self.booting("nixos-run.conf", "run")
        efi = {"LoaderEntrySelected": "nixos-run.conf", "LoaderEntryDefault": "nixos-old.conf"}
        # on the paths that return early too
        for status, after in (("good", False), ("indeterminate", True)):
            self.assertEqual(self.run_pin(efi, status, after), [])
            self.assertEqual(self.roots(), {self.ROOT: old})
            os.remove(sh.CFG["bootDefaultRoot"])

    def test_root_moves_with_the_default_and_both_are_held_meanwhile(self):
        old, new = self.booting("nixos-old.conf", "old"), self.booting("nixos-new.conf", "new")
        seen = []
        for rc, after in ((1, {self.ROOT: old}), (0, {self.ROOT: new})):
            with self.efivars({"LoaderEntrySelected": "nixos-new.conf", "LoaderEntryDefault": "nixos-old.conf"}), \
                 mock.patch.object(sh, "bless_status", lambda: "good"), \
                 mock.patch.object(sh, "run", lambda cmd, **kw: seen.append(self.roots()) or mock.Mock(returncode=rc, stderr="")):
                sh.pin_running_default(after_bless=True)
            self.assertEqual(seen.pop(), {self.ROOT: old, self.ROOT + ".new": new})
            self.assertEqual(self.roots(), after)

    def test_root_left_over_from_a_crash(self):
        old = self.booting("nixos-old.conf", "old")
        for n in ("", ".new"):
            os.symlink(os.path.join(self.store, "other"), sh.CFG["bootDefaultRoot"] + n)
        for _ in range(2):
            self.run_pin({"LoaderEntrySelected": "nixos-old.conf", "LoaderEntryDefault": "nixos-old.conf"}, "good")
            self.assertEqual(self.roots(), {self.ROOT: old})
            os.symlink(old, sh.CFG["bootDefaultRoot"] + ".new")

    def test_root_never_names_nothing(self):
        # nor does a default stay that can't boot
        self.booting("nixos-old.conf", "old", there=False)
        run = self.booting("nixos-run.conf", "run")
        os.symlink(os.path.join(self.store, "old"), sh.CFG["bootDefaultRoot"])
        efi = {"LoaderEntrySelected": "nixos-run.conf", "LoaderEntryDefault": "nixos-old.conf"}
        self.assertEqual(self.run_pin(efi, "indeterminate"), [])
        self.assertEqual(self.roots(), {})
        self.assertEqual(self.run_pin(efi, "good"), [["bootctl", "set-default", "nixos-run.conf"]])
        self.assertEqual(self.roots(), {self.ROOT: run})

    def test_unreadable_default_is_replaced_by_the_running_blessed_entry(self):
        old, run = self.booting("nixos-old.conf", "old"), self.booting("nixos-run.conf", "run")
        os.symlink(old, sh.CFG["bootDefaultRoot"])
        efi = {"LoaderEntrySelected": "nixos-run.conf", "LoaderEntryDefault": "nixos-old.conf"}
        real_open = open

        def fake_open(p, *a, **kw):
            if str(p).endswith("nixos-old.conf"):
                raise OSError(errno.EIO, "Input/output error")
            return real_open(p, *a, **kw)
        with mock.patch("builtins.open", fake_open):
            # not by an unblessed one: then it and its root stay
            self.assertEqual(self.run_pin(efi, "indeterminate"), [])
            self.assertEqual(self.roots(), {self.ROOT: old})
            self.assertEqual(self.run_pin(efi, "good"), [["bootctl", "set-default", "nixos-run.conf"]])
            self.assertEqual(self.roots(), {self.ROOT: run})

    def test_damaged_default_is_replaced(self):
        self.entry("nixos-old.conf")  # empty
        self.booting("nixos-run.conf", "run")
        efi = {"LoaderEntrySelected": "nixos-run.conf", "LoaderEntryDefault": "nixos-old.conf"}
        self.assertEqual(self.run_pin(efi, "good"), [["bootctl", "set-default", "nixos-run.conf"]])

    def test_root_that_cannot_be_made_does_not_stop_the_default(self):
        self.booting("nixos-run.conf", "run")
        with mock.patch.object(sh.os, "symlink", side_effect=OSError(errno.ENOSPC, "full")):
            self.assertEqual(self.run_pin({"LoaderEntrySelected": "nixos-run.conf"}, "good"),
                             [["bootctl", "set-default", "nixos-run.conf"]])

    # fresh tries for the profile's entry
    def pre_switch(self, action, counter, top="/profile", booted="nixos-other+1-1.conf", gate="failed"):
        """Its entry's name after the pre-switch check of `top`."""
        d = os.path.join(sh.CFG["bootMountPoint"], "loader", "entries")
        for n in os.listdir(d):
            os.remove(os.path.join(d, n))
        self.entry(f"nixos-p{counter}.conf")
        path = os.path.join(d, f"nixos-p{counter}.conf")
        with self.efivars({"LoaderBootCountPath": f"\\loader\\entries\\{booted}"}), \
             mock.patch.object(sh, "profile_entry", lambda: (path, sh.parse_counter(path))), \
             mock.patch.object(sh, "realpath", lambda p: "/profile" if p == "/nix/var/nix/profiles/system" else p), \
             mock.patch.object(sh, "pin_running_default"), mock.patch.object(sh, "boot_fallback"), \
             mock.patch.object(sh, "arm") as arm, \
             mock.patch.object(sh, "run", lambda cmd, **kw: mock.Mock(returncode=0, stdout=gate + "\n", stderr="")):
            self.assertEqual(sh.cmd_pre_switch(mock.Mock(action=action, toplevel=top)), 0)
        self.assertEqual(arm.called, action == "switch")
        return self.entry_names()[0]

    def test_chosen_again_gives_fresh_tries(self):
        for action in ("switch", "boot"):
            self.assertEqual(self.pre_switch(action, "+0-2"), "nixos-p+2.conf")
            # tries left: nothing to give; another system: not chosen
            self.assertEqual(self.pre_switch(action, "+1-1"), "nixos-p+1-1.conf")
            self.assertEqual(self.pre_switch(action, "+0-2", top="/other"), "nixos-p+0-2.conf")
        for action in ("test", "dry-activate"):
            self.assertEqual(self.pre_switch(action, "+0-2"), "nixos-p+0-2.conf")

    def test_a_deploy_job_gives_no_fresh_tries(self):
        for value, boot in (("1", "+0-2"), ("0", "+2"), ("", "+2")):
            with mock.patch.dict(os.environ, {"SELFHEAL_NO_FRESH_TRIES": value}):
                self.assertEqual(self.pre_switch("boot", "+0-2"), f"nixos-p{boot}.conf")
                # a live switch is judged by the deploy guard
                self.assertEqual(self.pre_switch("switch", "+0-2"), "nixos-p+2.conf")

    def test_no_fresh_tries_while_the_last_one_is_undecided(self):
        for action in ("switch", "boot"):
            for gate, want in (("activating", "+0-2"), ("inactive", "+0-2"), ("active", "+0-2"), ("", "+0-2"), ("failed", "+2")):
                self.assertEqual(self.pre_switch(action, "+0-2", booted="nixos-p+0-2.conf", gate=gate), f"nixos-p{want}.conf")

    def test_profile_entry_both_version_formats(self):
        d = os.path.join(self.tmp.name, "prof")
        os.makedirs(d)
        top = os.path.join(self.tmp.name, "sys")
        os.makedirs(top)
        os.symlink(top, os.path.join(d, "system-7-link"))
        os.symlink("system-7-link", os.path.join(d, "system"))
        for name, ver in (("nixos-new+1-1.conf", "version 7"), ("nixos-old.conf", "version Generation 6 x")):
            with open(os.path.join(sh.CFG["bootMountPoint"], "loader", "entries", name), "w") as f:
                f.write(f"title t\n{ver}\noptions init={top}/init quiet\n")
        # a damaged entry, looked at before the right one, does not end the search
        with open(os.path.join(sh.CFG["bootMountPoint"], "loader", "entries", "nixos-a.conf"), "wb") as f:
            f.write(b"title \xff\xfe\nversion 7\n")
        real_readlink, real_realpath = os.readlink, sh.realpath
        with mock.patch.object(sh.os, "readlink", lambda p: real_readlink(os.path.join(d, "system")) if p == "/nix/var/nix/profiles/system" else real_readlink(p)), \
             mock.patch.object(sh, "realpath", lambda p: top if p == "/nix/var/nix/profiles/system" else real_realpath(p)):
            pe = sh.profile_entry()
        self.assertIsNotNone(pe)
        self.assertTrue(pe[0].endswith("nixos-new+1-1.conf"), pe)
        self.assertEqual(pe[1], ("nixos-new.conf", 1, 1))

    def test_bless_itself_never_sets_default(self):
        calls = []
        os.makedirs(sh.CFG["metricsDir"], exist_ok=True)
        with self.efivars({}), \
             mock.patch.object(sh, "run", lambda cmd, **kw: calls.append(cmd) or mock.Mock(returncode=0, stderr="")):
            sh.bless(("nixos-new.conf", 1, 1))
        self.assertEqual(calls, [])


class Panic(unittest.TestCase):
    BOOTED = 1_798_441_650

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def record(self, at, text):
        d = os.path.join(self.tmp.name, str(at), "001")
        os.makedirs(d)
        with open(os.path.join(d, "dmesg.txt"), "w") as f:
            f.write(text)

    def reason(self):
        return sh.panic_before_boot(self.BOOTED, self.tmp.name)

    def test_panic_just_before_this_boot(self):
        # one panic, two records: the reason is in the older one
        self.record(self.BOOTED - 15, "<6>[1.0] x\n<0>[18310.7] Kernel panic - not syncing: hung_task: blocked tasks\n")
        self.record(self.BOOTED - 14, "<6>[17.4] early boot lines\n")
        self.assertEqual(self.reason(), (self.BOOTED - 15, "hung_task: blocked tasks"))

    def test_panic_of_an_earlier_boot(self):
        # also when it was restarted again soon after
        self.record(self.BOOTED - 1800, "Kernel panic - not syncing: hung_task: blocked tasks\n")
        self.record(self.BOOTED - 12 * 86400, "Kernel panic - not syncing: hung_task: blocked tasks\n")
        self.assertIsNone(self.reason())

    def test_oops_is_no_panic(self):
        self.record(self.BOOTED - 15, "Oops#1 Part1\n<1>[5.0] BUG: unable to handle page fault\n")
        self.assertIsNone(self.reason())

    def test_root_watch_names_the_disk(self):
        crash = "Kernel panic - not syncing: sysrq triggered crash\n"
        self.record(self.BOOTED - 15, "<2>[9.0] selfheal: xfs" + sh.ROOT_MARK + "\n" + crash)
        self.assertEqual(self.reason(), (self.BOOTED - 15, "root file system stopped after errors"))
        self.record(self.BOOTED - 14, crash)
        self.assertEqual(self.reason(), (self.BOOTED - 14, "sysrq triggered crash"))

    def test_no_records(self):
        self.assertIsNone(self.reason())
        self.assertIsNone(sh.panic_before_boot(self.BOOTED, self.tmp.name + "/missing"))

    def metric(self, boot):
        with mock.patch.dict(sh.CFG, {"metricsDir": self.tmp.name, "stateDir": self.tmp.name}), \
             mock.patch.object(sh, "event"), \
             mock.patch.object(sh, "boot_id", lambda: boot), \
             mock.patch.object(sh, "PSTORE_DIR", self.tmp.name):
            sh.boot_after_panic()
        with open(os.path.join(self.tmp.name, "panic.prom")) as f:
            return f.read()

    def test_metric_once_per_panic(self):
        booted = int(sh.now() - sh.time.clock_gettime(sh.time.CLOCK_BOOTTIME))
        series = r'(?m)^selfheal_boot_after_panic_timestamp_seconds\{reason="a  quoted    reason"\} \d+$'
        self.record(booted - 300, 'Kernel panic - not syncing: a "quoted" \\ reason\n')
        self.assertRegex(self.metric("first"), series)
        self.assertRegex(self.metric("first"), series)  # run again in the same boot
        self.assertNotIn("reason=", self.metric("second"))  # a clean restart minutes later
        self.record(booted - 15, "Kernel panic - not syncing: another\n")
        self.assertIn('reason="another"', self.metric("third"))

    def test_metric_without_state(self):
        booted = int(sh.now() - sh.time.clock_gettime(sh.time.CLOCK_BOOTTIME))
        self.record(booted - 15, "Kernel panic - not syncing: x\n")
        with mock.patch.object(sh, "write_json", side_effect=OSError("disk full")):
            self.assertIn('reason="x"', self.metric("first"))


class BootReport(unittest.TestCase):
    ROOT = "<2>[9.0] selfheal: ext4 stopped the root file system after errors, restarting\n"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        os.makedirs(os.path.join(self.tmp.name, "ram"))

    def boot(self, boot, ram=None, end=None, efi=False, at=None, full=False):
        """One boot: `ram` = the log the last kernel left; end="down": it is
        then shut down; `at` = the time; full: the disk takes no writes.
        Returns (panic.prom, power-loss.prom)."""
        t = self.tmp.name
        if ram is not None:
            with open(f"{t}/ram/dmesg-ramoops-0", "w") as f:
                f.write(ram)
        real, write = os.path.isdir, sh.write_atomic

        def write_atomic(path, *a, **k):
            if full and not path.endswith(".prom"):
                raise OSError(28, "No space left on device")
            return write(path, *a, **k)

        with mock.patch.dict(sh.CFG, {"metricsDir": t, "stateDir": t}), \
             mock.patch.object(sh, "event"), \
             mock.patch.object(sh, "boot_id", lambda: boot), \
             mock.patch.object(sh, "PSTORE_DIR", f"{t}/pstore"), \
             mock.patch.object(sh, "RAMOOPS_GLOB", f"{t}/ram/*"), \
             mock.patch.object(sh, "WATCHDOG_GLOB", sh.WATCHDOG_GLOB if sh.WATCHDOG_GLOB.startswith(t) else f"{t}/none"), \
             mock.patch.object(os.path, "isdir", lambda p: efi if str(p).startswith("/sys/firmware") else real(p)), \
             mock.patch.object(sh, "write_atomic", write_atomic), \
             mock.patch.object(sh, "now", (lambda: at) if at else sh.now):
            sh.boot_report()
            if end == "down":
                sh.cmd_down(None)
        self.assertEqual(os.listdir(f"{t}/ram"), [])
        return tuple("".join(ln for ln in open(f"{t}/{n}.prom") if not ln.startswith("#")) for n in ("panic", "power-loss"))

    def test_watchdog_reset_after_an_orderly_shutdown(self):
        d = f"{self.tmp.name}/watchdog0"
        os.makedirs(d)
        prom = f"{self.tmp.name}/watchdog-reset.prom"
        line = "x86/amd: Previous system reset reason [0x02000800]: hardware watchdog timer expired\n"
        other = "x86/amd: Previous system reset reason [0x00080800]: software wrote 0x6 to reset control register 0xCF9\n"
        for status, kernel, source in (("0", other, None), ("32", "", "watchdog0"), ("0", line, "chipset 0x02000800")):
            for end in ("down", None):  # hung after the shutdown, or while running
                self.boot("a", end=end)
                with open(f"{d}/bootstatus", "w") as f:
                    f.write(status + "\n")
                with mock.patch.object(sh, "WATCHDOG_GLOB", f"{self.tmp.name}/watchdog*/bootstatus"), \
                     mock.patch.object(sh, "run", lambda *a, **k: mock.Mock(stdout=kernel)):
                    panic, loss = self.boot("b", efi=True)
                with open(prom) as f:
                    text = f.read()
                self.assertEqual(panic, "")
                if source:
                    self.assertIn(f'{{source="{source}"}}', text)
                    self.assertEqual(loss, "")
                else:
                    self.assertNotIn("{", text)
                    self.assertEqual(loss == "", end == "down")

    def test_planned_restarts_are_silent(self):
        self.assertEqual(self.boot("a", end="down"), ("", ""))
        self.assertEqual(self.boot("b", ram="<6>[9.0] reboot: Restarting system\n", end="down"), ("", ""))
        self.assertEqual(self.boot("c"), ("", ""))

    def test_root_stopped_without_a_panic(self):
        self.boot("a")
        panic, loss = self.boot("b", ram=self.ROOT + "<6>[39.0] reboot: Restarting system\n")
        self.assertIn('reason="root file system stopped after errors"', panic)
        self.assertEqual(loss, "")

    def test_panic(self):
        self.boot("a")
        panic, loss = self.boot("b", ram="Kernel panic - not syncing: Fatal exception\n")
        self.assertIn('reason="Fatal exception"', panic)
        self.assertEqual(loss, "")

    def test_power_cut_is_named_once_records_are_known_to_survive(self):
        self.boot("a", end="down")
        self.boot("b", ram="planned\n")
        self.assertIn('{trace="works"}', self.boot("c")[1])
        self.assertIn('{trace="works"}', self.boot("c")[1])  # run again in the same boot
        self.assertIn('{trace="works"}', self.boot("d")[1])

    def test_unclean_end_where_no_record_ever_survived(self):
        self.boot("a", end="down")
        self.boot("b")
        panic, loss = self.boot("c")
        self.assertEqual(panic, "")
        self.assertIn('{trace="unknown"}', loss)

    def test_forced_restart_by_hand(self):
        self.boot("a")
        self.assertEqual(self.boot("b", ram="<0>[9.0] reboot: Restarting system\n"), ("", ""))
        # an oops leaves a log and doesn't end the boot
        self.assertIn('{trace="works"}', self.boot("c", ram="<4>[9.0] Oops: 0000\n")[1])

    def test_wrong_clock(self):
        # cm-pi starts with an old time; the last report was "later"
        t = self.tmp.name
        self.boot("a", ram="Kernel panic - not syncing: one\n")
        with mock.patch.object(sh, "now", lambda: 1_780_000_000):
            panic = self.boot("b", ram="Kernel panic - not syncing: two\n")[0]
        self.assertRegex(panic, r'reason="two"\} 1780000000$')
        with mock.patch.dict(sh.CFG, {"metricsDir": t, "stateDir": t}), mock.patch.object(sh, "CLOCK_SYNCED", t):
            sh.cmd_boot_stamp(None)
        with open(f"{t}/panic.prom") as f:
            stamp = int(f.read().split()[-1])
        self.assertLess(abs(stamp - sh.now()), 60)

    def test_stamp_once_per_boot_and_without_reports(self):
        t = self.tmp.name
        with mock.patch.dict(sh.CFG, {"metricsDir": t, "stateDir": t}), mock.patch.object(sh, "CLOCK_SYNCED", t):
            self.assertEqual(sh.cmd_boot_stamp(None), 0)  # no .prom files yet
            with open(f"{t}/panic.prom", "w") as f:
                f.write('x{reason="y"} 5\n')
            self.assertEqual(sh.cmd_boot_stamp(None), 0)  # a later switch
        with open(f"{t}/panic.prom") as f:
            self.assertEqual(f.read(), 'x{reason="y"} 5\n')

    def test_full_disk_hides_nothing(self):
        self.boot("a")
        panic, loss = self.boot("b", ram=self.ROOT, full=True)
        self.assertIn('reason="root file system stopped after errors"', panic)
        self.assertEqual(loss, "")
        self.assertIn('{trace="works"}', self.boot("c", ram="Oops\n", full=True)[1])

    def test_full_disk_does_not_stop_a_forced_restart(self):
        calls = []

        def run(cmd, **k):
            calls.append(cmd)
            return mock.Mock(returncode=1, stderr="")

        t = self.tmp.name
        with mock.patch.dict(sh.CFG, {"stateDir": t, "unattendedReboot": True}), mock.patch.object(sh, "event"), \
             mock.patch.object(sh, "run", run), mock.patch.object(sh, "write_atomic", side_effect=OSError(28, "full")):
            sh.reboot_or_force("test")
        self.assertEqual(calls[-1], ["systemctl", "reboot", "--force"])

    def test_efi_panic_that_stood_still_until_a_reset(self):
        t0 = 1_800_000_000
        up = time.clock_gettime(time.CLOCK_BOOTTIME)
        d = f"{self.tmp.name}/pstore/{int(t0 - up - 3600)}/001"
        self.boot("a", efi=True, at=t0 - 10000)
        os.makedirs(d)
        with open(f"{d}/dmesg.txt", "w") as f:
            f.write("Kernel panic - not syncing: Fatal exception\n")
        panic, loss = self.boot("b", efi=True, at=t0)
        self.assertIn('reason="Fatal exception"', panic)
        self.assertEqual(loss, "")
        # reported once; the next unclean end is a power cut
        panic, loss = self.boot("c", efi=True, at=t0 + 5000)
        self.assertEqual(panic, "")
        self.assertIn('{trace="works"}', loss)

    def test_first_boot_with_it(self):
        self.assertEqual(self.boot("a"), ("", ""))


class RootWatch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def do(self, action, boot):
        cfg = {"metricsDir": self.tmp.name, "stateDir": self.tmp.name, "rootRetryAfter": 86400}
        with mock.patch.dict(sh.CFG, cfg), mock.patch.object(sh, "event"), \
             mock.patch.object(sh, "boot_id", lambda: boot):
            sh.cmd_root_watch(mock.Mock(action=action))
            with open(os.path.join(self.tmp.name, "root-watch.env")) as f:
                return f.read().strip()

    def test_one_restart_then_a_day(self):
        self.assertEqual(self.do("arm", "a"), "NOT_BEFORE=0")
        self.assertEqual(self.do("arm", "b"), "NOT_BEFORE=86400")
        # a restart of the unit in the same boot doesn't lift the limit
        self.do("close", "b")
        self.assertEqual(self.do("arm", "b"), "NOT_BEFORE=86400")
        self.assertEqual(self.do("arm", "c"), "NOT_BEFORE=86400")
        self.do("close", "c")
        self.assertEqual(self.do("arm", "d"), "NOT_BEFORE=0")

    def test_unreadable_record_counts_as_unclean(self):
        with open(os.path.join(self.tmp.name, "root-watch.json"), "w") as f:
            f.write("{")
        self.assertEqual(self.do("arm", "a"), "NOT_BEFORE=86400")

    def test_no_record_no_watch(self):
        with mock.patch.object(sh, "write_json", side_effect=OSError("read-only")), self.assertRaises(OSError):
            self.do("arm", "a")
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, "root-watch.env")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
