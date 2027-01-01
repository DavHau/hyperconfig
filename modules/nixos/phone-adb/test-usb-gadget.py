"""A USB device with adb's interface (class ff, subclass 42, protocol 1) that never answers, on the kernel's dummy_hcd.

test-usb-gadget.py MOUNTPOINT: of a functionfs, with g_ffs loaded. It exists as long as this runs."""
import os, struct, sys, time


def function(packet):
    interface = struct.pack("<9B", 9, 4, 0, 0, 2, 0xFF, 0x42, 1, 1)
    return interface + b"".join(struct.pack("<BBBBHB", 7, 5, address, 2, packet, 0) for address in (0x81, 0x02))


ep0 = os.open(f"{sys.argv[1]}/ep0", os.O_RDWR)
both = function(64) + function(512)  # full and high speed, three descriptors each
os.write(ep0, struct.pack("<5I", 3, 20 + len(both), 1 | 2, 3, 3) + both)
strings = struct.pack("<H", 0x409) + b"adb\0"
os.write(ep0, struct.pack("<4I", 2, 16 + len(strings), 1, 1) + strings)
time.sleep(1 << 30)
