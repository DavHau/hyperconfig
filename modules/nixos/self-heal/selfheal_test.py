"""Unit tests of selfheal.py's tang peer override gate (decision D19).

Run by the flake check `self-heal-peer-gate` (flake.nix): python3 with
selfheal.py next to this file. No root, no network: query_peer and the
clocks are stubbed, state lives in a temporary directory.
"""

import json
import os
import tempfile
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
