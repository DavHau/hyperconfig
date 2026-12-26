# The PromQL of patch-watch's alerts, shared by ../../monitoring-alerts.nix
# and ./promql-test.nix (promtool runs it on test series). Each returns only
# offending series, value > 0.
{
  # Not fixed in time (12 h critical, 48 h otherwise): Dave is paged.
  overdue = "max by (instance, host, bug, running, blocked) (patch_watch_finding_overdue) > 0";
  # Being worked on, or mitigated for now: a line in the morning digest.
  open = "max by (instance, host, bug, running, severity, mitigated) (patch_watch_finding_overdue == bool 0) > 0";
  # A host nobody has seen for a week (in practice a laptop: any other one
  # is a finding after 3 h). joy is out of service (since 2026-12); drop the
  # exception when it is back. Its findings still count once it answers.
  unseen = ''max by (instance, host) (time() - patch_watch_host_unknown_since_timestamp_seconds{host!="joy"}) > 7 * 86400'';
  # The check itself is dead: the check, its timer, the guest, the exporter
  # or Alloy. No series at all counts too: it never worked, or is gone.
  blind = ''
    (time() - max by (instance) (last_over_time(patch_watch_last_check_timestamp_seconds[2h]))) > 2 * 3600
      or label_replace(absent_over_time(patch_watch_last_check_timestamp_seconds[2h]), "instance", "som", "", "")'';
}
