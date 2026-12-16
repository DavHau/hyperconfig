# The PromQL of the alerts backed by ./restart-needed.sh's gauges, shared by
# ../monitoring-alerts.nix and ./test.nix (promtool runs it on test series).
{
  # A boot entry with new boot parts was written (a reboot deploy) but no
  # reboot is scheduled (auto-deploy's waiter is gone), the running system
  # does not already owe one (fleet-reboot-pending's case), and the boot did
  # not fall back from that entry (boot counting gave up on it, or an older
  # entry was picked in the menu: ../self-heal's selfheal_boot_fallback and
  # its own warning; rebooting would not help there).
  # Returns only the offending servers, value 1 (Grafana's threshold: > 0).
  bootEntryStranded = "(boot_entry_pending == 1) and on (instance) (reboot_scheduled == 0) unless on (instance) (restart_needed == 1) unless on (instance) (selfheal_boot_fallback == 1)";
}
