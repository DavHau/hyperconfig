"""Tests of disk-health.py against smartctl JSON recorded on the fleet.

fixtures/*.json: sas (bam), sata (nas), nvme (som) and virtual (edi) are
recordings with the serials replaced and unused parts dropped. No disk of
ours was failing, so sata-failing is the sata one with a FAILED verdict,
bad sectors and a failed long test edited in.
"""

import copy
import importlib.util
import json
import os
import re
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("dh", os.environ["DISK_HEALTH_PY"])
dh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dh)

NOW = 1_800_000_000
DAY = 86400


def fixture(name):
    with open(f"{os.environ['FIXTURES']}/{name}.json") as f:
        return json.load(f)


def series(text):
    return dict(line.rsplit(" ", 1) for line in text.splitlines() if not line.startswith("#"))


class Host:
    """The commands disk-health runs, answered for a made-up machine."""

    def __init__(self, disks):
        self.disks = disks  # serial -> {dev, json, asleep, guid, state}
        self.battery = self.backup = False
        self.scan = {"function": "SCRUB", "state": "FINISHED", "end_time": str(NOW - 5 * DAY),
                     "errors": "0", "processed": "524288", "scrub_pause": "0"}
        self.next_backup = None
        self.started = []
        self.journal = (0, "")

    def run(self, cmd, timeout=0):
        if cmd[0] == "lsblk":
            return 0, json.dumps({"blockdevices": [
                {"name": d["dev"], "path": f"/dev/{d['dev']}", "type": "disk", "tran": d.get("tran", "sas"),
                 "rm": False, "rota": d.get("rota", True), "size": 4000787030016, "model": "M1", "serial": s, "wwn": "0x5",
                 "children": [{"name": f"{d['dev']}1", "path": f"/dev/{d['dev']}1", "type": "part"}]}
                for s, d in self.disks.items() if not d.get("gone")]})
        if cmd[0] == "zpool":
            members = {s: d for s, d in self.disks.items() if d.get("guid")}
            if not members:
                return 0, json.dumps({"pools": {}})
            return 0, json.dumps({"pools": {"tank": {
                "pool_guid": "1", "error_count": "0", "scan_stats": self.scan,
                "vdevs": {"tank": {"name": "tank", "vdev_type": "root", "guid": "2", "state": "ONLINE", "vdevs": {
                    "raidz2-0": {"name": "raidz2-0", "vdev_type": "raidz", "guid": "3", "state": "ONLINE", "vdevs": {
                        s: {"name": f"/dev/{d['dev']}1", "path": f"/dev/{d['dev']}1", "vdev_type": "disk",
                            "guid": d["guid"], "state": d.get("state", "ONLINE"), "read_errors": "0",
                            "write_errors": "0", "checksum_errors": d.get("cksum", "0")}
                        for s, d in members.items()}}}}}}}})
        if cmd[0] == "smartctl":
            disk = next(d for d in self.disks.values() if cmd[-1] == f"/dev/{d['dev']}")
            if "-t" in cmd:
                self.started.append((disk["dev"], cmd[2]))
                return disk.get("refuse", 0), ""
            if "-X" in cmd:
                self.started.append((disk["dev"], "stop"))
                return disk.get("refuse", 0), ""
            return (3, "") if disk.get("asleep") else (0, json.dumps(disk["json"]))
        if cmd[0] == "systemctl" and cmd[1] == "list-units":
            return 0, "borgbackup-job-nas.service loaded activating" if self.backup else ""
        if cmd[0] == "systemctl":
            return 0, json.dumps([{"next": self.next_backup * 1e6}] if self.next_backup else [])
        if cmd[0] == "journalctl":
            return self.journal
        if cmd[0] == "pgrep":
            return 1, ""
        if cmd[0] == "systemd-ac-power":
            return int(self.battery), ""
        raise AssertionError(cmd)


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        dh.STATE = self.tmp.name
        dh.DISKSTATS = f"{self.tmp.name}/diskstats"
        with open(dh.DISKSTATS, "w") as f:  # bam's sdc
            f.write("   8  0 sda 646625 12 51449528 94407250 480798 0 12460912 30001795 0 20606092 0 0 0 0 0 812 9500\n"
                    "   8  1 sda1 1 0 1 1 1 0 1 1 0 1 0\n")

    def host(self, **disks):
        h = Host(disks)
        dh.run = h.run
        return h


class Parse(unittest.TestCase):
    def test_sas(self):
        r = dh.parse_smart(fixture("sas"))
        self.assertEqual(r["passed"], 1)
        self.assertEqual(r["defects"], 0)
        self.assertEqual(sum(r["uncorrected"].values()), 0)
        self.assertEqual(sum(r["delayed"].values()), 184924 + 8 + 13451)
        self.assertEqual((r["temperature"], r["temperature_limit"]), (55, 60))  # not the trip point, 65
        self.assertEqual(r["selftest_failed"], 0)

    def test_sata(self):
        r = dh.parse_smart(fixture("sata"))
        self.assertEqual((r["passed"], r["defects"], r["pending"]), (1, 0, 0))
        self.assertEqual(r["uncorrected"], {"offline": 0, "reported": 28})
        self.assertEqual(r["selftest_failed"], 0)

    def test_nvme(self):
        r = dh.parse_smart(fixture("nvme"))
        self.assertEqual((r["passed"], r["wear"], r["uncorrected"]), (1, 2, {"media": 0}))
        self.assertEqual((r["temperature"], r["temperature_limit"]), (59, 84))
        self.assertEqual(r["selftest_failed"], 0)

    def test_failing(self):
        r = dh.parse_smart(fixture("sata-failing"))
        self.assertEqual((r["passed"], r["defects"], r["pending"]), (0, 1976, 64))
        self.assertEqual(r["uncorrected"]["offline"], 48)
        self.assertEqual(r["selftest_failed"], 1)

    def test_running(self):
        for name in ("sas", "sata", "nvme"):
            self.assertFalse(dh.test_running(fixture(name)), name)
        sas, sata, nvme = fixture("sas"), fixture("sata"), fixture("nvme")
        sas["scsi_self_test_0"]["result"]["value"] = 15
        sata["ata_smart_data"]["self_test"]["status"]["value"] = 249
        nvme["nvme_self_test_log"]["current_self_test_operation"]["value"] = 2
        self.assertEqual([dh.test_running(j) for j in (sas, sata, nvme)], ["short", "unknown", "long"])

    def test_long_failure_outlives_a_passing_short_test(self):
        j = fixture("sata-failing")
        j["ata_smart_self_test_log"]["standard"]["table"].insert(
            0, {"type": {"value": 1}, "status": {"value": 0}, "lifetime_hours": 66200})
        self.assertEqual(dh.parse_smart(j)["selftest_failed"], 1)
        j["ata_smart_self_test_log"]["standard"]["table"].insert(
            0, {"type": {"value": 2}, "status": {"value": 0}, "lifetime_hours": 66300})
        self.assertEqual(dh.parse_smart(j)["selftest_failed"], 0)
        j["ata_smart_self_test_log"]["standard"]["table"].insert(  # selective, by hand
            0, {"type": {"value": 4}, "status": {"value": 112}, "lifetime_hours": 66400})
        self.assertEqual(dh.parse_smart(j)["selftest_failed"], 0)

    def test_borg_serve_as_nix_runs_it(self):
        self.assertRegex("/nix/store/x-python3-3.14/bin/python3.14 /nix/store/y-borgbackup-1.4/bin/.borg-wrapped "
                         "serve --restrict-to-repository .", dh.BORG_SERVE)
        self.assertRegex("python3 /nix/store/y/bin/.borg-wrapped --umask=0027 serve", dh.BORG_SERVE)
        self.assertIsNone(re.search(dh.BORG_SERVE, "python3 /nix/store/y/bin/.borg-wrapped create repo::a /home"))

    def test_missing_counter_keeps_its_value(self):
        old = {"uncorrected": {"offline": 0, "reported": 28}}
        self.assertEqual(dh.merge(old, {"uncorrected": {"offline": 0}})["uncorrected"]["reported"], 28)


class Metrics(Case):
    def disks(self):
        return self.host(A={"dev": "sda", "json": fixture("sas"), "guid": "10"},
                         B={"dev": "sdb", "json": fixture("sata"), "guid": "11"},
                         C={"dev": "nvme0n1", "json": fixture("nvme")})

    def test_healthy(self):
        self.disks()
        s = series(dh.smart(NOW))
        self.assertEqual(s['disk_uncorrected_errors{serial="B"}'], "28")
        self.assertEqual(s['disk_delayed_corrected_errors{serial="A"}'], "198383")
        self.assertEqual(s['disk_smart_passed{serial="C"}'], "1")
        f = series(dh.fast(NOW))
        self.assertEqual(f['disk_info{serial="A",model="M1",wwn="0x5",type="hdd",pool="tank"}'], "1")
        self.assertEqual(f['zfs_vdev_state_code{pool="tank",serial="A",vdev="sda1",model="M1"}'], "0")
        self.assertEqual(f['zfs_scrub_repaired_bytes{pool="tank"}'], "524288")
        self.assertEqual(f['zfs_scrub_last_end_timestamp_seconds{pool="tank"}'], str(NOW - 5 * DAY))

    def test_read_times_of_pool_disks(self):
        self.disks()
        dh.smart(NOW)
        f = series(dh.fast(NOW))
        self.assertEqual(f['disk_io_reads_total{serial="A",pool="tank",type="hdd"}'], "646625")
        self.assertEqual(f['disk_io_read_seconds_total{serial="A",pool="tank",type="hdd"}'], "94407.25")
        for kind, value in (("writes_total", "480798"), ("write_seconds_total", "30001.795"),
                            ("flushes_total", "812"), ("flush_seconds_total", "9.5")):
            self.assertEqual(f['disk_io_%s{serial="A",pool="tank",type="hdd"}' % kind], value)
        self.assertFalse([k for k in f if k.startswith("disk_io_") and 'serial="A"' not in k])  # B: no line, C: no pool

    def test_nvme_resets(self):
        h = self.disks()
        dh.smart(NOW)
        key = 'disk_resets_24h{serial="C"}'
        # som 2026-12-28, its swap disk; and lines that are no reset
        h.journal = (0, "nvme nvme0: 32/0/0 default/read/poll queues\n"
                        "nvme nvme1: controller is down; will reset: CSTS=0x3, PCI_STATUS=0x1010\n"
                        "nvme nvme0: D3 entry latency set to 8 seconds\n")
        self.assertEqual(series(dh.fast(NOW))[key], "0")  # another disk's
        h.journal = (0, h.journal[1].replace("nvme1", "nvme0") +
                     "nvme nvme0: I/O tag 5 (1005) opcode 0x1 (Write) QID 3 timeout, reset controller\n")
        f = series(dh.fast(NOW))
        self.assertEqual(f[key], "2")
        self.assertEqual([k for k in f if k.startswith("disk_resets")], [key])  # NVMe only
        h.journal = (None, "")
        self.assertNotIn(key, series(dh.fast(NOW)))  # unknown is not 0

    def test_offline_and_gone(self):
        h = self.disks()
        dh.smart(NOW)
        h.disks["A"].update(gone=True, state="REMOVED")
        h.disks["C"]["gone"] = True
        f = series(dh.fast(NOW))
        self.assertEqual(f['zfs_vdev_state_code{pool="tank",serial="A",vdev="sda1",model="M1"}'], "4")
        self.assertEqual(f['disk_present{serial="A"}'], "0")
        self.assertEqual(f['disk_present{serial="C"}'], "0")
        self.assertIn('disk_info{serial="A",model="M1",wwn="0x5",type="hdd",pool="tank"}', f)
        dh.smart(NOW)  # must not forget them
        self.assertEqual(series(dh.fast(NOW))['disk_present{serial="C"}'], "0")
        dh.forget("C")
        self.assertNotIn('disk_present{serial="C"}', series(dh.fast(NOW)))

    def test_name_taken_over(self):
        """After a reboot sdX can be another disk; the serial must not follow."""
        h = self.disks()
        dh.smart(NOW)
        h.disks["A"].update(gone=True, state="UNAVAIL")
        h.disks["D"] = {"dev": "sda", "json": fixture("sas")}
        self.assertIn('zfs_vdev_state_code{pool="tank",serial="A",vdev="sda1",model="M1"}', series(dh.fast(NOW)))

    def test_replaced_disk_may_be_pulled(self):
        h = self.disks()
        dh.smart(NOW)
        h.disks["A"].update(guid=None)
        h.disks["D"] = {"dev": "sdd", "json": fixture("sas"), "guid": "12"}
        dh.smart(NOW)
        h.disks["A"]["gone"] = True
        self.assertNotIn('disk_present{serial="A"}', series(dh.fast(NOW)))
        dh.smart(NOW)
        self.assertNotIn("A", dh.load("disks.json"))

    def test_asleep_repeats_values(self):
        h = self.disks()
        dh.smart(NOW)
        h.disks["B"]["asleep"] = True
        s = series(dh.smart(NOW + DAY))
        self.assertEqual(s['disk_uncorrected_errors{serial="B"}'], "28")
        self.assertEqual(s['disk_smart_last_contact_timestamp_seconds{serial="B"}'], str(NOW + DAY))

    def test_mute_disk_goes_stale(self):
        h = self.disks()
        dh.smart(NOW)
        h.disks["B"]["json"] = {}
        s = series(dh.smart(NOW + DAY))
        self.assertEqual(s['disk_smart_last_contact_timestamp_seconds{serial="B"}'], str(NOW))

    def test_virtual_disk(self):
        self.host(V={"dev": "sda", "json": fixture("virtual"), "guid": "10"}, W={"dev": "vda", "json": {}})
        s = dh.smart(NOW)
        self.assertNotIn("disk_smart", s)
        self.assertIn('disk_health_last_run_timestamp_seconds{part="smart"}', s)

    def test_scrub_result_survives_resilver(self):
        h = self.disks()
        dh.fast(NOW)
        h.scan = {"function": "RESILVER", "state": "SCANNING", "errors": "0"}
        f = series(dh.fast(NOW))
        self.assertEqual(f['zfs_scrub_last_end_timestamp_seconds{pool="tank"}'], str(NOW - 5 * DAY))

    def test_never_scrubbed(self):
        h = self.disks()
        h.scan = {}
        dh.fast(NOW)
        f = series(dh.fast(NOW + DAY))
        self.assertEqual(f['zfs_scrub_last_end_timestamp_seconds{pool="tank"}'], str(NOW))
        self.assertNotIn('zfs_scrub_errors{pool="tank"}', f)

    def test_new_errors(self):
        h = self.disks()
        new = 'disk_new_errors{serial="B",kind="uncorrected"}'
        reported = next(a for a in h.disks["B"]["json"]["ata_smart_attributes"]["table"] if a["id"] == 198)["raw"]
        self.assertEqual(series(dh.smart(NOW))[new], "0")  # 28 old ones
        reported["value"] = 3
        self.assertEqual(series(dh.smart(NOW + 10 * DAY))[new], "3")  # after a gap
        reported["value"] = 5
        self.assertEqual(series(dh.smart(NOW + 20 * DAY))[new], "5")
        self.assertEqual(series(dh.smart(NOW + 30 * DAY))[new], "5")  # off meanwhile
        h.disks["B"]["asleep"] = True  # expires without new readings too
        now = NOW + 30 * DAY
        for hours, value in ((48, "5"), (30, "0")):
            for _ in range(2 * hours):
                now += 1800
                s = series(dh.smart(now))
            self.assertEqual(s[new], value)

    def test_counter_that_appears_later_is_not_new(self):
        h = self.disks()
        stats = h.disks["B"]["json"].pop("ata_device_statistics")
        dh.smart(NOW)
        h.disks["B"]["json"]["ata_device_statistics"] = stats
        s = series(dh.smart(NOW + 1800))
        self.assertEqual(s['disk_uncorrected_errors{serial="B"}'], "28")
        self.assertEqual(s['disk_new_errors{serial="B",kind="uncorrected"}'], "0")

    def test_one_odd_disk_does_not_silence_the_others(self):
        h = self.disks()
        h.disks["A"]["json"]["scsi_error_counter_log"] = {"read": {}}
        self.assertIn('disk_smart_passed{serial="B"}', series(dh.smart(NOW)))

    def test_damaged_state_fails(self):
        self.disks()
        dh.smart(NOW)
        with open(f"{dh.STATE}/disks.json", "w") as f:
            f.write("{")
        with self.assertRaises(ValueError):
            dh.fast(NOW)

    def test_usb_pool(self):
        h = self.host(U={"dev": "sdu", "json": fixture("sata"), "tran": "usb", "guid": "10"})
        dh.smart(NOW)
        h.disks["U"].update(gone=True, state="REMOVED")
        self.assertEqual(series(dh.fast(NOW))['disk_present{serial="U"}'], "0")
        h.disks["U"].update(gone=False, guid=None)  # exported, still plugged in
        self.assertEqual(series(dh.fast(NOW))['disk_present{serial="U"}'], "1")
        h.disks["U"]["gone"] = True
        self.assertNotIn('disk_present{serial="U"}', series(dh.fast(NOW)))

    def test_same_serial_twice(self):
        dev = {"type": "disk", "size": 1, "serial": "S", "rota": True}
        disks, _ = dh.scan_disks({"blockdevices": [
            dev | {"name": "sda", "path": "/dev/sda", "wwn": "0x1"},
            dev | {"name": "sdb", "path": "/dev/sdb", "wwn": "0x2"}]}, set())
        self.assertEqual(set(disks), {"S 0x1", "S 0x2"})

    def test_known_disk_keeps_its_name(self):
        dev = {"type": "disk", "size": 1, "serial": "S", "rota": True}
        a = dev | {"name": "sda", "path": "/dev/sda", "wwn": "0x1"}
        b = dev | {"name": "sdb", "path": "/dev/sdb", "wwn": "0x2"}

        def names(devs, *known):
            known = {k: {"wwn": w} for k, w in known}
            return sorted(dh.scan_disks({"blockdevices": devs}, set(), known)[0])

        self.assertEqual(names([a, b | {"tran": "usb"}], ("S", "0x1")), ["S"])  # a stick
        self.assertEqual(names([b, a], ("S", "0x1")), ["S", "S 0x2"])  # a second disk
        self.assertEqual(names([a], ("S 0x1", "0x1"), ("S 0x2", "0x2")), ["S 0x1"])  # one died

    def test_clock_behind_does_not_prolong_new_errors(self):
        disk = {"last_run": NOW, "growth": {"defects": {"from": 0, "shown": 5}}}
        dh.expire_growth(disk, NOW - 180 * DAY)
        self.assertEqual(disk["growth"]["defects"]["shown"], 5)

    def test_spare_in_use_listed_once(self):
        leaf = {"name": "s", "vdev_type": "disk", "guid": "9", "state": "FAULTED", "path": "/dev/sdz1",
                "read_errors": "0"}
        dh.run = lambda cmd, timeout=0: (0, json.dumps(
            {"pools": {"p": {"vdevs": {"p": {"vdev_type": "root", "vdevs": {"s": leaf}}},
                             "spares": {"s": leaf | {"state": "INUSE"}}}}} if cmd[0] == "zpool" else {}))
        self.assertEqual([m["state"] for _, m in dh.survey()[1]], ["FAULTED"])

    def test_usb_stick_ignored(self):
        self.host(U={"dev": "sdu", "json": {}, "tran": "usb"})
        self.assertNotIn("disk_present", dh.fast(NOW))


class SelfTest(Case):
    def disks(self):
        self.now = NOW
        return self.host(A={"dev": "sda", "json": fixture("sas")}, B={"dev": "sdb", "json": fixture("sata")})

    def tick(self, after=600):
        self.now += after
        dh.selftest(self.now)

    def finish(self, disk, value=0, kind=1):
        """The disk ends its test: a new entry on top of its log."""
        if "scsi_self_test_0" in disk["json"]:
            disk["json"]["scsi_self_test_0"] = {
                "code": {"value": kind}, "result": {"value": value}, "power_on_time": {"hours": self.now // 3600}}
        else:
            disk["json"]["ata_smart_self_test_log"]["standard"]["table"].insert(
                0, {"type": {"value": kind}, "status": {"value": value << 4}, "lifetime_hours": self.now // 3600})

    def test_one_disk_at_a_time_short_before_long(self):
        h = self.disks()
        for _ in range(4):
            self.tick()
            dev, kind = h.started[-1]
            self.finish(next(d for d in h.disks.values() if d["dev"] == dev), kind=1 if kind == "short" else 2)
        self.tick()
        self.assertEqual(h.started, [("sda", "short"), ("sdb", "short"), ("sda", "long"), ("sdb", "long")])
        self.tick(8 * DAY)
        self.assertEqual(h.started[4:], [("sda", "short")])
        for serial in "AB":
            self.assertEqual(set(dh.load("selftests.json")[serial]["ok"]), {"short", "long"})
        self.assertIn('kind="long"', dh.smart(self.now))

    def test_no_long_test_on_scrubbed_hdds(self):
        h = self.disks()
        h.disks["A"]["guid"] = "10"
        dh.smart(NOW)
        ok = {"ok": {"short": NOW}}
        dh.save("selftests.json", {"A": ok, "B": ok})
        self.tick()
        self.assertEqual(h.started, [("sdb", "long")])
        self.finish(h.disks["B"], kind=2)
        self.tick()
        self.assertEqual(len(h.started), 1)
        s = dh.smart(self.now)
        self.assertNotIn('disk_selftest_ok_timestamp_seconds{serial="A",kind="long"}', s)
        self.assertIn('disk_selftest_ok_timestamp_seconds{serial="B",kind="long"}', s)

    def test_running_short_test_on_scrubbed_hdd_goes_on(self):
        h = self.disks()
        h.disks["A"]["guid"] = "10"
        self.tick()
        h.disks["A"]["json"]["scsi_self_test_0"] = {"code": {"value": 1}, "result": {"value": 15}}
        self.tick()
        self.assertEqual(h.started, [("sda", "short")])  # no -X

    def test_long_test_stays_where_no_scrub_reads(self):
        """A pool SSD, a hot spare, a pool that is not imported."""
        for disk in ({"guid": "10", "rota": False}, {"guid": "10", "state": "AVAIL"}, {}):
            h = self.disks()
            h.disks["A"]["guid"] = "10"
            dh.smart(NOW)
            h.disks["A"].pop("guid")
            h.disks["A"].update(disk)
            dh.save("selftests.json", {s: {"ok": {"short": NOW}} for s in "AB"})
            self.tick()
            self.assertEqual(h.started, [("sda", "long")], disk)

    def test_running_long_test_on_scrubbed_hdd_is_stopped(self):
        """As found on bam when this came in."""
        h = self.disks()
        h.disks["A"]["guid"] = "10"
        before = dh.test_entries(h.disks["A"]["json"])[0]
        h.disks["A"]["json"]["scsi_self_test_0"] = {"code": {"value": 2}, "result": {"value": 15}}
        ok = {"ok": {"short": NOW, "long": NOW}}
        dh.save("selftests.json", {"A": {"ok": {"short": NOW}}, "B": ok, "running": {
            "serial": "A", "kind": "long", "started": NOW - DAY, "before": before}})
        h.disks["A"]["refuse"] = 4
        self.tick()
        self.assertIn("running", dh.load("selftests.json"))
        h.disks["A"]["refuse"] = 0
        h.started.clear()
        self.tick()
        self.assertEqual(h.started, [("sda", "stop")])
        h.disks["A"]["json"]["scsi_self_test_0"] = {"code": {"value": 2}, "result": {"value": 1}}
        self.tick()
        self.assertEqual(len(h.started), 1)
        self.assertIn('disk_selftest_failed{serial="A"} 0', dh.smart(self.now))

    def test_waits_while_running(self):
        h = self.disks()
        self.tick()
        running = copy.deepcopy(h.disks["A"]["json"])
        h.disks["A"]["json"]["scsi_self_test_0"] = {"code": {"value": 1}, "result": {"value": 15}}
        self.tick()
        self.assertEqual(h.started, [("sda", "short")])
        h.scan["state"] = "SCANNING"
        h.disks["A"]["guid"] = "10"
        self.tick()
        self.assertEqual(h.started[-1], ("sda", "stop"))
        h.disks["A"]["json"] = running
        self.tick()
        self.assertEqual(len(h.started), 2)  # nothing starts during the scrub

    def test_stuck_test_does_not_block_the_others(self):
        h = self.disks()
        self.tick()
        h.disks["A"]["json"]["scsi_self_test_0"] = {"code": {"value": 1}, "result": {"value": 15}}
        self.tick(DAY)
        self.assertEqual(h.started, [("sda", "short")])
        self.tick(3 * DAY)
        self.assertEqual(h.started, [("sda", "short"), ("sdb", "short")])

    def test_foreign_test_is_left_alone(self):
        h = self.disks()
        self.tick()
        h.disks["A"]["json"]["scsi_self_test_0"] = {"code": {"value": 2}, "result": {"value": 15}}
        h.battery = True
        self.tick()
        self.assertEqual(h.started, [("sda", "short")])  # no -X
        self.assertNotIn("ok", dh.load("selftests.json")["A"])

    def test_foreign_sata_test_after_ours(self):
        """SATA does not say which test runs; ours is in the log already."""
        h = self.disks()
        del h.disks["A"]
        self.tick()
        self.finish(h.disks["B"])
        h.disks["B"]["json"]["ata_smart_data"]["self_test"]["status"]["value"] = 249
        h.battery = True
        self.tick()
        self.assertEqual(h.started, [("sdb", "short")])  # no -X
        self.assertIn("short", dh.load("selftests.json")["B"]["ok"])

    def test_odd_log_entry(self):
        h = self.disks()
        h.disks["A"]["json"]["scsi_self_test_0"] = {}
        self.tick()
        self.assertEqual(h.started, [("sda", "short")])

    def test_not_on_battery_or_during_backup(self):
        h = self.disks()
        h.battery = True
        self.tick()
        h.battery, h.backup = False, True
        self.tick()
        self.assertEqual(h.started, [])
        h.backup = False
        self.tick()
        self.assertEqual(h.started, [("sda", "short")])

    def test_long_ends_before_backup(self):
        h = self.disks()
        ok = {"ok": {"short": NOW}}
        dh.save("selftests.json", {"A": ok, "B": ok})
        h.next_backup = NOW + 3 * 3600  # the SAS disk needs 10.3 h, the SATA one 19.7 h
        self.tick()
        self.assertEqual(h.started, [])
        h.next_backup = NOW + 12 * 3600
        self.tick()
        self.assertEqual(h.started, [("sda", "long")])

    def test_failed_and_refused(self):
        h = self.disks()
        h.disks["B"]["refuse"] = 4
        self.tick()
        self.finish(h.disks["A"], 7)
        self.tick()
        tests = dh.load("selftests.json")
        self.assertNotIn("short", tests["A"].get("ok", {}))
        self.assertIn('disk_selftest_failed{serial="A"} 1', dh.smart(self.now))
        started = len(h.started)
        h.disks["B"]["refuse"] = 0
        self.tick()  # A's short test is not repeated at once, B's waits a day
        self.assertNotIn(("sda", "short"), h.started[started:])
        self.assertNotIn(("sdb", "short"), h.started[started:])


unittest.main()
