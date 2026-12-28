#!/usr/bin/env python3
"""Battery, board temperatures and fan of a laptop as Prometheus text.

Header of ./default.nix. Read-only: sysfs, and on Framework laptops the EC
through framework_tool.
"""

import os
import re
import subprocess
import sys
import time
from pathlib import Path

SYS = Path(os.environ.get("SYSFS", "/sys"))


def read(path):
    try:
        return path.read_text(errors="replace").strip()
    except OSError:
        return ""


def number(path):
    try:
        return float(read(path))
    except ValueError:
        return None


def framework_tool(*args):
    try:
        return subprocess.run(
            ["framework_tool", *args],
            capture_output=True, text=True, errors="replace", timeout=20, check=True,
        ).stdout
    except (OSError, subprocess.SubprocessError) as e:
        print(f"framework_tool {' '.join(args)}: {e}", file=sys.stderr)
        return ""


class Metrics:
    def __init__(self):
        self.families = {}

    def add(self, name, value, **labels):
        if value is None:
            return
        text = ",".join(
            '%s="%s"' % (k, re.sub(r'["\\\n]', " ", v).strip()) for k, v in labels.items()
        )
        self.families.setdefault(name, []).append(f"{name}{{{text}}} {value:g}")

    def text(self):
        out = []
        for name, samples in self.families.items():
            out += [f"# TYPE {name} gauge", *samples]
        return "\n".join(out) + "\n"


def on_ac():
    mains = [d for d in (SYS / "class/power_supply").glob("*") if read(d / "type") == "Mains"]
    return any(read(d / "online") == "1" for d in mains)


def batteries(m, ec):
    ac = on_ac()
    m.add("laptop_ac_online", float(ac))
    thresholds = []
    for d in sorted((SYS / "class/power_supply").glob("*")):
        # scope Device: the battery of a mouse or headset
        if read(d / "type") != "Battery" or read(d / "scope") == "Device":
            continue
        if read(d / "present") == "0":
            continue
        # The serial keeps an old and a new battery apart.
        labels = {
            "battery": d.name,
            "model": read(d / "model_name"),
            "serial": read(d / "serial_number"),
        }
        # Batteries report charge (uAh) or energy (uWh).
        for kind, unit in (("charge", "Ah"), ("energy", "Wh")):
            full = number(d / f"{kind}_full")
            design = number(d / f"{kind}_full_design")
            # Now and then a battery answers nonsense (65535 mAh).
            if full and design and full / design < 1.3:
                m.add("laptop_battery_full_capacity", full / 1e6, **labels, unit=unit)
                m.add("laptop_battery_design_capacity", design / 1e6, **labels, unit=unit)
                m.add("laptop_battery_health_ratio", full / design, **labels)
                break
        percent = number(d / "capacity")
        if percent is not None:
            m.add("laptop_battery_charge_ratio", percent / 100, **labels)
            m.add("laptop_battery_full_on_ac", float(ac and percent >= 95), **labels)
        thresholds.append(number(d / "charge_control_end_threshold"))
        volts = number(d / "voltage_now")
        m.add("laptop_battery_voltage_volts", volts and volts / 1e6, **labels)
        # Framework's ACPI cuts the count to one byte (amy: 8 for 264), so
        # the EC's own number there. 0 = the battery does not count (vit).
        if ec:
            hit = re.search(r"Cycle Count:\s*(\d+)", framework_tool("--power", "-vv"))
            cycles = float(hit[1]) if hit else None
        else:
            cycles = number(d / "cycle_count") or None
        m.add("laptop_battery_cycles", cycles, **labels)
    if ec:
        hit = re.search(r"Maximum (\d+)%", framework_tool("--charge-limit"))
        m.add("laptop_battery_charge_limit_ratio", float(hit[1]) / 100 if hit else None, backend="ec")
    elif thresholds and None not in thresholds:
        m.add("laptop_battery_charge_limit_ratio", max(thresholds) / 100, backend="sysfs")


def limits():
    """Sensor -> temperature at which the EC wants full fan speed."""
    # sensor  warn  high  halt  fan_off  fan_max  name
    # "-" = not set (joy)
    row = r"^\s*\d+((?:\s+(?:\d+|-)){5})\s+(\S+)\s*$"
    rows = re.findall(row, framework_tool("--thermalget"), re.M)
    return {name: float(v.split()[4]) for v, name in rows if v.split()[4] != "-"}


def hwmon(m, ec):
    """False if a Framework laptop's EC did not give its sensors."""
    limit = limits() if ec else {}
    inside = 0
    for d in sorted((SYS / "class/hwmon").glob("hwmon*")):
        chip = read(d / "name")
        # Disks: ../disk-health. acpi_fan and acpitz repeat the EC's values,
        # and the CPU's own sensor is one of the EC's.
        if chip not in (("cros_ec",) if ec else ("asus", "coretemp", "k10temp")):
            continue
        for f in sorted(d.glob("temp*_input")):
            label = read(d / f.name.replace("_input", "_label")) or f.name[:-6]
            if chip == "coretemp" and not label.startswith("Package"):
                continue
            value = number(f)
            kind = "cpu"
            if chip == "cros_ec":
                # The F75303/F75397 chips sit on the mainboard. Framework's
                # Intel boards also report the battery's own sensor.
                if "f75" in label.lower():
                    kind = "board"
                elif "batt" in label.lower():
                    kind = "battery"
                elif "charger" in label.lower():
                    kind = "charger"
            if value is None:
                continue
            m.add("laptop_temperature_celsius", value / 1000, sensor=label, kind=kind)
            if kind in ("board", "battery"):
                inside += label in limit
                m.add("laptop_temperature_full_fan_celsius", limit.get(label), sensor=label, kind=kind)
        for f in sorted(d.glob("fan*_input")):
            label = read(d / f.name.replace("_input", "_label")) or f.name[:-6]
            m.add("laptop_fan_rpm", number(f), fan=label)
    return inside > 0 or not ec


def main():
    m = Metrics()
    ec = read(SYS / "class/dmi/id/sys_vendor") == "Framework"
    batteries(m, ec)
    # Without it the alert "Laptop battery not monitored" fires.
    if hwmon(m, ec):
        m.families["laptop_health_last_run_timestamp_seconds"] = [
            f"laptop_health_last_run_timestamp_seconds {int(time.time())}"
        ]
    print(m.text(), end="")


if __name__ == "__main__":
    main()
