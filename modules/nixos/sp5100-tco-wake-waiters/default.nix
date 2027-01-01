# Kernel fix: AMD's watchdog driver wakes the drivers that wait for the chipset
# registers it shares with the SMBus driver.
#
# sp5100_tco and i2c-piix4 take turns on the same registers. While sp5100_tco
# loads it holds them, and it gives them back without waking a waiter: an SMBus
# access in that moment (at boot the kernel looks for the RAM's temperature
# sensors, spd5118) can sleep for ever, holding its device's lock. The next
# restart then hangs in the kernel when it wants to shut that device down, where
# the driver has normally stopped the hardware watchdog already
# (https://bugs.launchpad.net/bugs/2173072).
#
# Never seen here: found while looking for the reason why bam didn't come back
# on 2026-12-31. Most likely it wasn't this: in the boot before, all sensors had
# answered before sp5100_tco was loaded, and no task was reported as blocked.
# But the two come within 0.4 s of each other at every logged boot of som and
# bam, often within 0.1 s.
#
# Upstream commit 4174239c6702 (7.4), unchanged. As of 2026-12-31 neither in
# 6.18.71 or 7.3.11 nor queued for them. Once a 6.18 release has it, the patch
# no longer applies and the kernel build says so: delete this module then, or
# when no machine with this chipset runs 6.18 any more.
#
# On machines whose facter.json has the chipset's SMBus (som, bam), and only
# for 6.18. Cost: bam no longer shares the other machines' kernel, so one more
# is built for every 6.18 release (som has its own already). amy has the chipset
# and a kernel with the fault, too, but its 7.3 comes from the cache.
{ config, lib, ... }:
let
  inherit (config.boot.kernelPackages.kernel) version;
  devices = config.hardware.facter.report.hardware.pci or [ ];
  hasSmbus = lib.any (d: lib.elem "i2c_piix4" (d.driver_modules or [ ])) devices;
in
{
  boot.kernelPatches = lib.optional (hasSmbus && lib.versions.majorMinor version == "6.18") {
    name = "sp5100-tco-wake-waiters";
    patch = ./sp5100-tco-wake-waiters.patch;
  };
}
