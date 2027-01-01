# Alert rules on the metrics of ./banlist.nix, for ../monitoring-alerts.nix
# (its `rule` function takes these attrsets) and ./banlist-test.nix (promtool).
[
  {
    uid = "bitmagnet-banned-torrents";
    title = "Banned torrents in bitmagnet's index";
    expr = "bitmagnet_banned_torrents > 0";
    for = "0s";
    severity = "critical";
    summary = "{{ .Labels.instance }}: {{ with .Values.A }}{{ humanize .Value }}{{ end }} torrents in bitmagnet's index have names that point to child abuse material. Remove and block them: systemctl start --no-block bitmagnet-banlist-purge (it counts again afterwards). Don't open them. Found again soon after: the crawler's check has a gap";
  }
  {
    uid = "bitmagnet-banned-check-stale";
    title = "bitmagnet's index not checked for banned torrents";
    expr = "time() - bitmagnet_banned_check_timestamp_seconds > 50 * 3600";
    for = "4h";
    severity = "warning";
    summary = "{{ .Labels.instance }}: no count of banned torrents in bitmagnet's index for over two days. journalctl -u bitmagnet-banlist-count; try again: systemctl start --no-block bitmagnet-banlist-count";
  }
]
