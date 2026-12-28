# Alert rules on the metrics of ./default.nix, for ../monitoring-alerts.nix
# (its `rule` function takes these attrsets) and ./test.nix (promtool). One
# failed run is fleet-unit-failed's (borgbackup-job-slot-<slot>, warning).
let
  slot = "{{ .Labels.instance }}, container slot {{ .Labels.slot }}";
  hint = "journalctl -u borgbackup-job-slot-{{ .Labels.slot }}; try again: systemctl start borgbackup-job-slot-{{ .Labels.slot }}";
in
[
  {
    uid = "slot-backup-stale";
    title = "Container slot without a fresh backup";
    # Two nights missed. A copy is as old as its snapshot, so one that took days
    # to send is old when it arrives: then the next run gets its time first.
    expr = "time() - (slot_backup_last_success_timestamp_seconds > 0) > 62 * 3600 and on (instance, slot) time() - slot_backup_last_finish_timestamp_seconds > 36 * 3600";
    for = "1h";
    severity = "critical";
    summary = "${slot}: the newest copy on another machine is over 62 hours old. ${hint}";
  }
  {
    uid = "slot-backup-never";
    title = "Container slot never backed up";
    # A big slot's first upload takes days. The age first: Grafana's
    # condition is the value, and 0 would never fire.
    expr = "time() - slot_backup_data_since_timestamp_seconds > 8 * 86400 and on (instance, slot) slot_backup_last_success_timestamp_seconds == 0";
    for = "1h";
    severity = "critical";
    summary = "${slot}: has had data for over eight days, but no backup on another machine yet. ${hint}";
  }
]
