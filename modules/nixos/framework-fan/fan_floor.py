"""Does the fan ever run slower than under the EC's own control?

usage: fan_floor.py <config.json>   {"enable": bool, "config": {...}} of
hardware.fw-fanctrl. Exit 10 and a table if so (1 is a crash). Header of
./test.nix.
"""

import json
import sys
import tempfile
from itertools import product

from fw_fanctrl.FanController import FanController

# sensor: (fan_off, fan_max) in C, `framework_tool --thermalget` on amy,
# BIOS 03.05; the same numbers as in the EC source (azalea/overlay.dtsi).
STOCK = {"local": (50, 70), "cpu": (50, 69), "ddr": (46, 60), "apu": (103, 105)}


def stock_percent(temps):
    """common/thermal.c: every sensor against its own limits, highest wins."""
    need = 0
    for name, (low, high) in STOCK.items():
        t = temps[name]
        p = 0 if t < low else 100 if t > high else 100 * (t - low) // (high - low)
        need = max(need, p)
    return need


def stock_speed(temps):
    """common/fan.c, azalea/fan.dtsi: 1..100 % is 2100..6200 rpm, 0 is off.
    As a share of full speed, rounded up."""
    p = stock_percent(temps)
    rpm = 0 if p == 0 else ((p - 1) * 6200 + (100 - p) * 2100) // 99
    return -(-rpm * 100 // 6200)


class Hardware:
    """fw-fanctrl's hardware controller with fixed temperatures."""

    def __init__(self):
        self.temps = {}
        self.duty = None
        self.ac = True

    def get_temperature(self):  # FrameworkToolHardwareController: the hottest
        return float(max(self.temps.values()))

    def set_speed(self, speed):
        self.duty = speed

    def is_on_ac(self):
        return self.ac


class NoSocket:
    def start_server_socket(self, *_):
        pass


def custom_duty(config):
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(config, f)
        f.flush()
        hw = Hardware()
        ctl = FanController(hw, NoSocket(), f.name, "", None)

    def duty(temps):
        hw.temps = temps
        t = hw.get_temperature()
        ctl.temp_history.clear()
        ctl.temp_history.extend([t] * 100)  # steady state
        duties = []
        for hw.ac in (True, False):  # each can have its own curve
            ctl.adapt_speed(t)
            duties.append(hw.duty)
        return min(duties)

    return duty


def temperature_sets():
    """Idle to sustained load. The APU is never cooler than the board."""
    for local, cpu, ddr, apu in product(
        range(40, 76, 5), range(40, 76, 5), range(40, 71, 2), range(40, 101)
    ):
        if apu >= max(local, cpu, ddr):
            yield {"local": local, "cpu": cpu, "ddr": ddr, "apu": apu}


def main():
    with open(sys.argv[1]) as f:
        fan = json.load(f)
    if not fan["enable"]:
        print("no custom curve: the EC controls the fan")
        return 0
    duty = custom_duty(fan["config"])
    slower, total = [], 0
    for temps in temperature_sets():
        total += 1
        # fw-fanctrl sets a duty, the EC a speed. How fast this fan turns at
        # a given duty is not measured; assumed: at x % duty at least x %
        # of full speed, as usual for fans. At 100 % nothing is assumed.
        if duty(temps) < stock_speed(temps):
            slower.append((duty(temps), stock_speed(temps), temps))
    if not slower:
        print(f"never below the EC in {total} sets")
        return 0
    full = [x for x in slower if x[1] == 100]
    print(f"slower than the EC in {len(slower)} of {total} sets,")
    print(f"in {len(full)} of them where the EC runs at full speed, e.g.")
    full = full or slower
    full.sort(key=lambda x: x[0])
    for d, want, temps in full[:: max(1, len(full) // 8)]:
        print(f"  {d:3} % instead of {want} %  {temps}")
    return 10


sys.exit(main())
