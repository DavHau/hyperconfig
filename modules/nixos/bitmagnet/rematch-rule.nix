# "The pass over bitmagnet's index stands still", for ../monitoring-alerts.nix
# (its `rule` takes this attrset) and ./rematch-test.nix. The metrics exist
# only while ./rematch.nix runs; one that fails is fleet-unit-failed's.
{
  uid = "bitmagnet-rematch-stalled";
  title = "bitmagnet's pass over its index stands still";
  # It also waits while the disk is busy, which may take a night of builds.
  expr = "(time() - bitmagnet_rematch_last_progress_timestamp_seconds > 12 * 3600) and on (instance) bitmagnet_rematch_active == 1";
  for = "15m";
  severity = "warning";
  summary = "{{ .Labels.instance }}: bitmagnet-rematch has done nothing for over 12 hours, because of a busy disk, a full classifier queue or TMDB. journalctl -u bitmagnet-rematch; stop it: bitmagnet-rematch pause";
}
