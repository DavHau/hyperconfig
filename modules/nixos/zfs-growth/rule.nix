# "Pool filling: who": the alert naming what fills a ZFS pool, for
# ../monitoring-alerts.nix (its `rule` takes this attrset) and ./test.nix.
#
# The pool alerts there say how full a pool is and when it will be full; on
# som (2026-12-28, twice within 12 h) finding out what grew took an hour.
# This one fires when a pool is past 85 % and one dataset, or one owner of
# the root filesystem or /var/tmp, grew within 2 h by more than 5 GB and more than a
# third of what is still free, while the free space did shrink by 5 GB: the
# same growth counts more the less is left. Replayed over som's 30 days
# before it was added (/ and the store only, held 10 min): 21 times; with
# every dataset and owner it will be more.
#
# The root filesystem and /var/tmp are named by their owners, not a second
# time as datasets; growth spread over many of them names nobody, and neither does
# space only snapshots or zvols hold. Block clones (`cp --reflink`, omp
# worktrees) count in full although they take no space: compare the growth
# named with what the pool lost. A renamed one counts as new. Metrics:
# ./default.nix.
let
  # Growth in 2 h. What had no value then counts from 0 (it is new, or was
  # under the 1 GB the exporter starts at), if the host sent others.
  grown =
    metric:
    "(${metric} - (${metric} offset 2h or (${metric} * 0 and on (instance) ${metric} offset 2h)))";
  byPool =
    expr:
    ''sum by (instance, pool, what) (label_replace(${expr}, "pool", "$1", "dataset", "([^/]+).*"))'';
  datasets = "zfs_dataset_referenced_bytes";
  owners = "zfs_root_owner_used_bytes";
  growth = ''
    (${byPool ''label_replace(${grown datasets} unless on (instance, dataset) ${owners}, "what", "$1", "dataset", "(.*)")''}
      or ${byPool ''label_replace(label_join(${grown owners}, "what", " in ", "owner", "dataset"), "what", "files of $1", "what", "(.*)")''})'';
  of = metric: "sum by (instance, pool) (${metric})";
  avail = of "zfs_pool_avail_bytes";
  used = of "zfs_pool_used_bytes";
in
{
  uid = "fleet-pool-filling-who";
  title = "Pool filling: who";
  expr = ''
    (${growth} > 5e9)
      and (${growth} > on (instance, pool) group_left () (${avail} / 3))
      and on (instance, pool) (${used} / (${used} + ${avail}) > 0.85)
      and on (instance, pool) (${of "zfs_pool_avail_bytes offset 2h"} - ${avail} > 5e9)'';
  for = "10m";
  severity = "critical";
  summary = "{{ .Labels.instance }}: {{ .Labels.what }} grew by {{ with .Values.A }}{{ humanize .Value }}B{{ end }} within 2 h and pool {{ .Labels.pool }} is more than 85 % full (docs/storage-layout.md, \"The pool is filling\")";
}
