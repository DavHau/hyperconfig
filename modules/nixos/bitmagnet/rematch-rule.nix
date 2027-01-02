# "A pass over bitmagnet's index stands still", for ../monitoring-alerts.nix
# (its `rule` takes this attrset) and ./rematch-test.nix. The metrics exist
# only while ./rematch.nix runs; one that fails is fleet-unit-failed's.
{
  uid = "bitmagnet-rematch-stalled";
  title = "A bitmagnet pass over its index stands still";
  # It also waits while the disk is busy, which may take a night of builds.
  expr =
    let
      stuck =
        pass:
        "((time() - ${pass}_last_progress_timestamp_seconds > 12 * 3600) and on (instance) ${pass}_active == 1)";
    in
    "${stuck "bitmagnet_rematch"} or on (instance) ${stuck "bitmagnet_rematch_old"}";
  for = "15m";
  severity = "warning";
  summary = "{{ .Labels.instance }}: bitmagnet-rematch or bitmagnet-rematch-old has done nothing for over 12 hours, because of a busy disk, a full classifier queue or TMDB. journalctl -u bitmagnet-rematch -u bitmagnet-rematch-old; stop it: bitmagnet-rematch [old] pause";
}
