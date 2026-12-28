"""laptop-health.py against amy's and vit's sysfs as read on 2026-12-28."""

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = os.environ.get("LAPTOP_HEALTH_PY", str(Path(__file__).parent / "laptop-health.py"))

THERMALGET = """\
sensor  warn  high  halt   fan_off fan_max   name
  0       80    90    120     50      70     local_f75303@4d
  1       86    98    120     50      69     cpu_f75303@4d
  2       70    80    120     46      60     ddr_f75303@4d
  3      108   115    127    103     105     cpu@4c
(all temps in degrees Celsius)
"""

TOOL = f"""#!{sys.executable}
import sys
print({{
    "--thermalget": {THERMALGET!r},
    "--charge-limit": "Minimum 0%, Maximum 80%",
    "--power -vv": "  Design Capacity:  3915 mAh\\n  Cycle Count:      264",
}}[" ".join(sys.argv[1:])])
"""

MOUSE = {"type": "Battery", "scope": "Device", "capacity": 80, "model_name": "MX Anywhere 3"}
AMY = {
    "dmi/id": {"sys_vendor": "Framework"},
    "power_supply/ACAD": {"type": "Mains", "online": 1},
    "power_supply/BAT1": {
        "type": "Battery", "present": 1, "model_name": "FRANGWA", "serial_number": "0001",
        "charge_full": 3333000, "charge_full_design": 3915000, "capacity": 95,
        "voltage_now": 16525000, "cycle_count": 8,
    },
    "power_supply/hidpp_battery_1": MOUSE,
    "power_supply/ucsi-source-psy-USBC000:001": {"type": "USB", "online": 1},
    "hwmon/hwmon10": {
        "name": "cros_ec", "fan1_input": 2866,
        "temp1_input": 49000, "temp1_label": "local_f75303@4d",
        "temp2_input": 51000, "temp2_label": "cpu_f75303@4d",
        "temp3_input": 49000, "temp3_label": "ddr_f75303@4d",
        "temp4_input": 55000, "temp4_label": "cpu@4c",
    },
    "hwmon/hwmon3": {"name": "acpitz", "temp1_input": 48800},
    "hwmon/hwmon4": {"name": "k10temp", "temp1_input": 56500, "temp1_label": "Tctl"},
}
VIT = {
    "dmi/id": {"sys_vendor": "ASUSTeK COMPUTER INC."},
    "power_supply/ACAD": {"type": "Mains", "online": 1},
    "power_supply/BAT1": {
        "type": "Battery", "present": 1, "model_name": "A32-K55", "serial_number": " ",
        "charge_full": 4739000, "charge_full_design": 5650000, "capacity": 100,
        "voltage_now": 16900000, "cycle_count": 0,
        "charge_control_end_threshold": 80,
    },
    "hwmon/hwmon5": {
        "name": "asus", "fan1_input": 4900, "fan1_label": "cpu_fan",
        "fan2_input": 2700, "fan2_label": "gpu_fan",
    },
    "hwmon/hwmon6": {
        "name": "coretemp", "temp1_input": 95000, "temp1_label": "Package id 0",
        "temp2_input": 60000, "temp2_label": "Core 0",
    },
}


def run(tree, tool=None):
    """Output as {(name, labels without battery/model/serial): value}."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        for path, files in tree.items():
            d = tmp / "class" / path
            d.mkdir(parents=True)
            for name, value in files.items():
                (d / name).write_bytes(value if isinstance(value, bytes) else f"{value}\n".encode())
        env = {"SYSFS": str(tmp), "PATH": f"{tmp}/bin"}
        if tool:
            (tmp / "bin").mkdir()
            (tmp / "bin/framework_tool").write_text(tool)
            (tmp / "bin/framework_tool").chmod(0o755)
        out = subprocess.run(
            [sys.executable, SCRIPT], env=env, capture_output=True, text=True, check=True
        ).stdout
    result = {}
    for line in out.splitlines():
        if line.startswith("#"):
            continue
        name, labels, value = re.fullmatch(r"(\w+)(?:\{(.*)\})? (\S+)", line).groups()
        labels = [x for x in (labels or "").split(",") if not re.match("battery|model|serial", x)]
        result[(name, ",".join(labels))] = float(value)
    return result, out


class Test(unittest.TestCase):
    def test_framework(self):
        m, out = run(AMY, TOOL)
        self.assertEqual(m["laptop_battery_cycles", ""], 264)
        self.assertAlmostEqual(m["laptop_battery_health_ratio", ""], 0.8513, 4)
        self.assertEqual(m["laptop_battery_full_capacity", 'unit="Ah"'], 3.333)
        self.assertEqual(m["laptop_battery_design_capacity", 'unit="Ah"'], 3.915)
        self.assertEqual(m["laptop_battery_charge_ratio", ""], 0.95)
        self.assertEqual(m["laptop_battery_full_on_ac", ""], 1)
        self.assertEqual(m["laptop_battery_voltage_volts", ""], 16.525)
        self.assertEqual(m["laptop_battery_charge_limit_ratio", 'backend="ec"'], 0.8)
        self.assertEqual(m["laptop_fan_rpm", 'fan="fan1"'], 2866)
        ddr = 'sensor="ddr_f75303@4d",kind="board"'
        self.assertEqual(m["laptop_temperature_celsius", ddr], 49)
        self.assertEqual(m["laptop_temperature_full_fan_celsius", ddr], 60)
        self.assertEqual(m["laptop_temperature_celsius", 'sensor="cpu@4c",kind="cpu"'], 55)
        # three board sensors with a limit, no second copy of a value
        self.assertEqual(sum(k[0] == "laptop_temperature_full_fan_celsius" for k in m), 3)
        self.assertEqual(sum(k[0] == "laptop_temperature_celsius" for k in m), 4)
        self.assertNotIn("MX Anywhere", out)
        self.assertIn('battery="BAT1",model="FRANGWA",serial="0001"', out)

    def test_asus(self):
        m, _ = run(VIT)
        self.assertNotIn(("laptop_battery_cycles", ""), m)
        self.assertAlmostEqual(m["laptop_battery_health_ratio", ""], 0.8388, 4)
        self.assertEqual(m["laptop_battery_charge_limit_ratio", 'backend="sysfs"'], 0.8)
        self.assertEqual(m["laptop_fan_rpm", 'fan="gpu_fan"'], 2700)
        self.assertEqual(m["laptop_temperature_celsius", 'sensor="Package id 0",kind="cpu"'], 95)

    def test_unplugged_or_not_full(self):
        for change in ({"power_supply/ACAD": {"type": "Mains", "online": 0}},
                       {"power_supply/BAT1": AMY["power_supply/BAT1"] | {"capacity": 80}}):
            m, _ = run(AMY | change, TOOL)
            self.assertEqual(m["laptop_battery_full_on_ac", ""], 0)

    def test_mute_ec(self):
        """No answer from the EC, or its driver gone: no cycles rather than
        the wrong 8, and the missing timestamp raises an alert."""
        no_driver = {k: v for k, v in AMY.items() if k != "hwmon/hwmon10"}
        mute = f"#!{sys.executable}\nraise SystemExit(1)\n"
        for tree, tool in ((AMY, mute), (AMY, None), (no_driver, mute), (no_driver, TOOL)):
            m, _ = run(tree, tool)
            self.assertNotEqual(m.get(("laptop_battery_cycles", "")), 8)
            self.assertIn(("laptop_battery_health_ratio", ""), m)
            self.assertNotIn(("laptop_health_last_run_timestamp_seconds", ""), m)

    def test_joy(self):
        """Framework 12, from its EC source (sunflower): more sensors, some
        thresholds not set."""
        table = """\
sensor  warn  high  halt   fan_off fan_max   name
  0        -    75     85     45      55     cpu_f75303@4d
  1        -    80     90     43      60     top_skin_f75303@4d
  2        -    84     94     52      64     local_f75303@4d
  3        -    61     66     40      50     battery_temp@b
  4      115   120    127    125     127     peci-temp@4c
  5        -     -      -      -       -     charger_temp@9
(all temps in degrees Celsius)
"""
        ec = {"name": "cros_ec", "temp1_input": 41000, "temp1_label": "cpu_f75303@4d",
              "temp4_input": 33000, "temp4_label": "battery_temp@b",
              "temp6_input": 40000, "temp6_label": "charger_temp@9"}
        tool = TOOL.replace(repr(THERMALGET), repr(table))
        self.assertNotEqual(tool, TOOL)
        m, _ = run(AMY | {"hwmon/hwmon10": ec}, tool)
        bat = 'sensor="battery_temp@b",kind="battery"'
        self.assertEqual(m["laptop_temperature_celsius", bat], 33)
        self.assertEqual(m["laptop_temperature_full_fan_celsius", bat], 50)
        self.assertEqual(m["laptop_temperature_celsius", 'sensor="charger_temp@9",kind="charger"'], 40)
        self.assertEqual(m["laptop_temperature_full_fan_celsius", 'sensor="cpu_f75303@4d",kind="board"'], 55)
        self.assertIn(("laptop_health_last_run_timestamp_seconds", ""), m)

    def test_odd_values(self):
        bat = AMY["power_supply/BAT1"] | {"charge_full": 65535000, "serial_number": b"\xff\xff1\n"}
        m, _ = run(AMY | {"power_supply/BAT1": bat}, TOOL)
        self.assertNotIn(("laptop_battery_health_ratio", ""), m)
        self.assertEqual(m["laptop_battery_charge_ratio", ""], 0.95)

    def test_battery_taken_out(self):
        m, _ = run({k: v for k, v in AMY.items() if "BAT1" not in k}, TOOL)
        self.assertNotIn(("laptop_battery_health_ratio", ""), m)
        self.assertIn(("laptop_health_last_run_timestamp_seconds", ""), m)


unittest.main()
