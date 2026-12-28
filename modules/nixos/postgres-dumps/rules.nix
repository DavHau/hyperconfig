# Alert rules on the metrics of ./postgres-dumps.py, for
# ../monitoring-alerts.nix (its `rule` function takes these attrsets) and
# ./test.nix (promtool). One failed night is fleet-unit-failed's
# (postgres-dumps.service, warning).
[
  {
    uid = "postgres-dump-stale";
    title = "PostgreSQL database without a fresh backup";
    # Two nights missed. 0: never dumped. The first run writes the series, also
    # when the server doesn't answer, and it outlives a reboot. That a run
    # starts at all is the borg job's (its entry in ../recurring-tasks).
    expr = "time() - postgres_dump_last_success_timestamp_seconds > 50 * 3600";
    for = "1h";
    severity = "critical";
    summary = "{{ .Labels.instance }}, PostgreSQL database {{ .Labels.database }}: no good dump for over two days (or ever), so the backup holds an old copy or none. journalctl -u postgres-dumps; try again: systemctl start postgres-dumps";
  }
]
