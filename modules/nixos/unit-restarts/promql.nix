# The PromQL of fleet-unit-restart-loop, shared by ../monitoring-alerts.nix
# (held 5 h) and ./test.nix (promtool runs it on test series).
{
  # Two or more restarts within every 130 min, so about one an hour is
  # enough. Held for longer than that window: trouble of under about 3 h is
  # over by then. The first sample of a series counts nothing (increase). On
  # the journals of seven machines (2 to 14 days, 2026-12-28) only two
  # services would have fired, both unable to do their work for hours. One
  # that restarts this often on purpose is excluded here by name.
  restartLoop = "max by (instance, name) (increase(systemd_unit_auto_restarts_total[130m])) >= 2";
}
