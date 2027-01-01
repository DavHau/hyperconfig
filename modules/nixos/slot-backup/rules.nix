# Alert rules on the metrics of ./default.nix, for ../monitoring-alerts.nix
# (its `rule` function takes these attrsets) and ./test.nix (promtool). One
# failed run is fleet-unit-failed's (borgbackup-job-slot-<slot>, warning).
let
  slot = "{{ .Labels.instance }}, container slot (or tree) {{ .Labels.slot }}";
  hint = "journalctl -u borgbackup-job-slot-{{ .Labels.slot }}";
  # Seconds since a backup last arrived; without one, since the slot has data.
  # Its arrival, not its snapshot: a copy that took days to send is old when it
  # arrives, and the next run gets its time first. The age is also the value
  # Grafana looks at (0 would never fire).
  age = "(time() - (slot_backup_last_finish_timestamp_seconds > 0 or slot_backup_data_since_timestamp_seconds))";
  # A run has begun to send. One that waits for its first turn has not.
  working = "slot_backup_working_since_timestamp_seconds > 0";
in
[
  {
    uid = "slot-backup-stale";
    title = "Container slot without a fresh backup";
    # A night missed and half a day for the next run.
    expr = "${age} > 36 * 3600 unless on (instance, slot) ${working}";
    for = "1h";
    severity = "critical";
    summary = "${slot}: no backup reached the other machine in the last 36 hours, and none is being sent: it fails, doesn't run or waits for its turn. ${hint}";
  }
  {
    uid = "slot-backup-slow";
    title = "Container slot's backup is late";
    # Expected of a big slot's first upload. Without a look at `working`: runs
    # that are cut again and again change it too often for slot-backup-stale.
    expr = "${age} > 36 * 3600";
    for = "1h";
    severity = "warning";
    summary = "${slot}: no backup reached the other machine in the last 36 hours; one may be on its way. ${hint}";
  }
  {
    uid = "slot-backup-never";
    title = "Container slot without a backup for days";
    expr = "${age} > 8 * 86400";
    for = "1h";
    severity = "critical";
    summary = "${slot}: no backup reached the other machine in over eight days, even if one is being sent. ${hint}";
  }
]
