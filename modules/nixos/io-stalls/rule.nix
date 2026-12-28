# "Services stood still": a digest line for a host whose fsyncs hung for more
# than a minute in total within an hour, or that hang right now for a minute.
# For ../monitoring-alerts.nix (its `rule` takes this attrset) and ./test.nix.
# Only waits of 5 s or more count (./io_stalls.py), so a busy disk alone does
# not fire it.
{
  uid = "host-fsync-stalled";
  title = "Services stood still";
  # The names come from the last wait. Without them (none since a restart, the
  # first one still running) the alert fires all the same. topk: both series
  # of two waits can exist for some minutes; the newer one is named.
  expr = ''
    (increase(io_stall_seconds_total[1h]) > 60)
      * on (instance) group_left (writer, reader) (topk by (instance) (1, timestamp(io_stall_last_seconds)) * 0 + 1)
    or on (instance) (increase(io_stall_seconds_total[1h]) > 60)
    or on (instance) io_stall_running_seconds > 60'';
  for = "0s";
  severity = "warning";
  summary = "{{ .Labels.instance }}: writes to its disk hung for {{ with .Values.A }}{{ humanize .Value }}{{ end }} s within an hour, services that save data stood still.{{ if .Labels.writer }} Most written in the last one: {{ .Labels.writer }}, most read: {{ .Labels.reader }} (suspects).{{ end }} All of them: journalctl -u io-stalls";
}
