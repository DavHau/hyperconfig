# "Disk growing: who", for hosts whose root is not ZFS (`plainDirs`,
# ./default.nix): a directory that grew by more than 20 GB within a day, at a
# pace that alone would use up the free space within a week. So it speaks
# while there is time: with 460 GB free from 66 GB a day on, with 140 GB free
# from 20 GB on. For ../monitoring-alerts.nix (its `rule`) and ./test.nix.
let
  d = "plain_dir_used_bytes";
  # As in ./rule.nix: no value a day ago counts from 0 if the host sent others.
  grown = "(${d} - (${d} offset 1d or (${d} * 0 and on (instance) ${d} offset 1d)))";
in
{
  uid = "fleet-disk-growing-who";
  title = "Disk growing: who";
  expr = ''
    (${grown} > 20e9)
      and (${grown} * 7 > on (instance) group_left () plain_fs_avail_bytes)'';
  for = "90m";
  severity = "warning";
  summary = "{{ .Labels.instance }}: {{ .Labels.dir }} grew by {{ with .Values.A }}{{ humanize .Value }}B{{ end }} within a day; at this pace the disk is full within a week (docs/storage-layout.md, vit)";
}
