# For a NixOS test script: ${builtins.readFile <this file>} at its start, then
#
#   with units_up(machine, "web", "db"):
#       machine.wait_for_open_port(8080, timeout=300)
#
# ends the waits inside as soon as one of the units has failed, or is down and
# has been restarted `restarts` times since. wait_for_unit does the first by
# itself, but not the second, and the other waits know of no unit. Only for
# units that nothing in the block stops, and only while the machine is up. Name
# the units the wait depends on: others restart in many a wait that succeeds.
def units_up(vm, *units, restarts=10):
    names = " ".join(u if "." in u else u + ".service" for u in units)
    first = {}

    def can_come_up():
        for shown in vm.execute(f"systemctl show -p Id,ActiveState,NRestarts -- {names}")[1].split("\n\n"):
            unit = dict(line.split("=", 1) for line in shown.splitlines() if "=" in line)
            name, state, count = unit.get("Id", ""), unit.get("ActiveState", ""), unit.get("NRestarts", "0")
            if not name or not state or not count.isdigit():
                continue  # no answer says nothing
            since = int(count) - first.setdefault(name, int(count))
            if state == "failed" or state != "active" and since >= restarts:
                print(f"{name} can't come up: {state}, restarted {since} times")
                print(vm.execute(f"journalctl -u {name} -n 30 --no-pager")[1])
                return False
        return True

    can_come_up()  # the counts at the start
    return polling_condition(can_come_up, description=f"{', '.join(units)} can still come up")
