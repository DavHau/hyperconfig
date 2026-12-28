# Alert rules on the metrics of ./postgres-collation.py, for
# ../monitoring-alerts.nix (its `rule` function takes these attrsets) and
# ./test.nix (promtool). Each needs a person; what the next run may still
# finish by itself gets two more runs (13 h). Critical: answers can be wrong.
let
  db = "{{ .Labels.instance }}, PostgreSQL database {{ .Labels.database }}";
in
[
  {
    uid = "postgres-collation-duplicates";
    title = "Duplicates in a unique index";
    expr = "postgres_collation_duplicates > 0";
    for = "10m";
    severity = "critical";
    summary = "${db}: some keys are there more than once in {{ .Labels.table }}, let in by an index in an old glibc's order, so unique index {{ .Labels.index }} can't be rebuilt. Dump the database, remove the duplicates by hand, then systemctl start postgres-collation";
  }
  {
    uid = "postgres-collation-stale";
    title = "PostgreSQL searches with outdated indexes";
    expr = ''
      postgres_collation_stale{reason=~"space|partitions"} == 1
        or postgres_collation_stale{reason!~"space|partitions|duplicates"} == 1
          and on (instance, database) time() - postgres_collation_stale_since_timestamp_seconds > 13 * 3600'';
    for = "10m";
    severity = "critical";
    summary = "${db}: text indexes are still in an old glibc's order and can miss rows. Reason: {{ .Labels.reason }} (space: disk too full for the rebuild; partitions: a table split by ranges of text needs its rows checked by hand, then write the database's name into /var/lib/postgres-collation/partitions-checked and systemctl start postgres-collation). journalctl -u postgres-collation";
  }
  {
    uid = "postgres-collation-blind";
    title = "PostgreSQL's text indexes not checked";
    # Every 6 h; a rebuild of hours is still one run. last_over_time: also
    # when the unit never started after a reboot and there is no series.
    expr = ''
      time() - last_over_time(postgres_collation_last_run_timestamp_seconds[3d]) > 26 * 3600
        and on (instance) count by (instance) (up == 1)'';
    for = "1h";
    severity = "warning";
    summary = "{{ .Labels.instance }}: postgres-collation has not finished a run for {{ with .Values.A }}{{ humanizeDuration .Value }}{{ end }}, so indexes made wrong by a glibc update would go unnoticed. journalctl -u postgres-collation";
  }
]
