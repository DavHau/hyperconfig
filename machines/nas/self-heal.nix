# nas's self-heal settings (docs/self-heal.md).
{
  # Two watchdog devices: intel_oc_wdt (registered first, so /dev/watchdog0
  # and /dev/watchdog; 60 s, max 1024 s) and iTCO_wdt (Lynx Point TCO,
  # probed fine with NO_REBOOT cleared). systemd drives /dev/watchdog0 only.
  # Use iTCO_wdt, the driver edi and vit already run: the overclocking
  # watchdog only resets where the firmware wired it up, and nothing proved
  # that here. Without intel_oc_wdt, iTCO_wdt is /dev/watchdog0.
  boot.blacklistedKernelModules = [ "intel_oc_wdt" ];
}
