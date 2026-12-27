# The system services' automatic restarts as a Prometheus text file.
set -euo pipefail
echo "# TYPE systemd_unit_auto_restarts_total counter"
systemctl show --type=service '*' -p Id -p NRestarts | awk '
  function out() {
    if (n + 0 > 0) printf "systemd_unit_auto_restarts_total{name=\"%s\"} %d\n", id, n
    id = ""; n = 0
  }
  /^$/ { out(); next }
  /^Id=/ { id = substr($0, 4); gsub(/\\/, "\\\\", id); gsub(/"/, "\\\"", id) }
  /^NRestarts=/ { n = substr($0, 11) }
  END { out() }'
