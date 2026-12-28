# Alert rules on the metrics of ./disk-health.py, for ../monitoring-alerts.nix
# (its `rule` function takes these attrsets) and ./test.nix (promtool).
#
# Error counts alert on growth, not on their value: old disks carry old
# errors (nas 2026-12: 22 reallocated sectors on one disk, 22 and 28
# uncorrected errors on two others, in a pool that scrubs clean).
#
# Severity: critical = a disk is lost or is losing data, act now. Warning =
# look at it this week.
let
  # Model and pool of the disk, for the message. topk: for a few minutes
  # after a disk changes pools both of its disk_info series can exist.
  named = expr: "(${expr}) * on (instance, serial) group_left (model, pool) topk by (instance, serial) (1, disk_info)";
  because = why: expr: ''label_replace(${expr}, "why", "${why}", "", "")'';
  any = builtins.concatStringsSep " or ";

  disk = "disk {{ .Labels.serial }} ({{ .Labels.model }}{{ if .Labels.pool }}, pool {{ .Labels.pool }}{{ end }}) in {{ .Labels.instance }}";

  # Machines with Alloy but without this module.
  noDisks = "cm-pi";
  notRun = part: ''
    label_replace(count by (instance) (up{instance!~"${noDisks}"} == 1), "part", "${part}", "", "")
      unless on (instance, part) time() - disk_health_last_run_timestamp_seconds < 10800'';

  readTime = "(rate(disk_io_read_seconds_total[6h]) / (rate(disk_io_reads_total[6h]) > 1))";
  delayed24h = "(disk_delayed_corrected_errors - min_over_time(disk_delayed_corrected_errors[1d]))";
in
{
  # The older pool rule: a pool that is degraded because of a disk that
  # disk-pool-member-offline names is not a second page. Any worse state is.
  zpoolUnhealthy = ''
    node_zfs_zpool_state{state!="online"} == 1
      unless on (instance, zpool, state)
        label_replace(label_replace(zfs_vdev_state_code > 0, "zpool", "$1", "pool", "(.*)"), "state", "degraded", "", "")'';

  rules = [
    {
      uid = "disk-pool-member-offline";
      title = "Pool disk not online";
      expr = "zfs_vdev_state_code > 0";
      # As long as the pool rule: a reset or a reboot is over by then.
      for = "5m";
      severity = "critical";
      summary = "Disk {{ .Labels.serial }} ({{ .Labels.model }}) of pool {{ .Labels.pool }} in {{ .Labels.instance }} is {{ with .Values.A }}{{ if eq .Value 1.0 }}DEGRADED{{ else if eq .Value 2.0 }}FAULTED{{ else if eq .Value 3.0 }}OFFLINE{{ else if eq .Value 4.0 }}REMOVED{{ else }}UNAVAIL{{ end }}{{ end }}: the pool runs with less or no redundancy. The serial is printed on the disk; vdev {{ .Labels.vdev }}, zpool status {{ .Labels.pool }}";
    }
    {
      uid = "disk-gone";
      title = "Disk disappeared";
      # A disk outside any pool, or one whose pool is not imported. Pool
      # members that ZFS misses page above.
      expr = named "(1 - disk_present > 0) unless on (instance, serial) zfs_vdev_state_code > 0";
      for = "5m";
      severity = "critical";
      summary = "${disk} is gone. Taken out on purpose: `disk-health forget '{{ .Labels.serial }}'` on {{ .Labels.instance }}";
    }
    {
      uid = "disk-failing";
      title = "Disk reports it is failing";
      expr = named (any [
        (because "its SMART verdict is FAILED" "1 - disk_smart_passed > 0")
        (because "its last self-test failed" "disk_selftest_failed > 0")
      ]);
      for = "5m";
      severity = "critical";
      summary = "${disk}: {{ .Labels.why }}. Replace it (smartctl -x on the device that lsblk -o NAME,SERIAL shows)";
    }
    {
      uid = "disk-errors-growing";
      title = "Disk is losing sectors";
      expr = named (any [
        (because "uncorrected errors" ''disk_new_errors{kind="uncorrected"} > 0'')
        (because "reallocated sectors (grown defects)" ''disk_new_errors{kind="defects"} > 0'')
        (because "sectors waiting for reallocation" ''disk_new_errors{kind="pending"} > 0'')
      ]);
      # The exporter shows new errors until three days without another.
      for = "5m";
      severity = "critical";
      summary = "${disk}: {{ with .Values.A }}{{ .Value }}{{ end }} new {{ .Labels.why }} in the last days. Plan its replacement, at once if it goes on";
    }
    {
      uid = "zfs-scrub-errors";
      title = "ZFS found damaged data";
      expr = any [
        (because "the last scrub ended with errors it could not repair" "zfs_scrub_errors > 0")
        (because "it has permanent data errors" "zfs_pool_data_errors > 0")
      ];
      for = "5m";
      severity = "critical";
      summary = "Pool {{ .Labels.pool }} on {{ .Labels.instance }}: {{ .Labels.why }}. zpool status -v {{ .Labels.pool }} lists the files; restore them from backup";
    }
    {
      uid = "disk-hot";
      title = "Disk too hot";
      # The limit is the disk's own operating maximum, 60 C for any HDD.
      # The 6 h average ignores a hot hour, not a hot season.
      # 2026-12: bam's hottest 55 of 60, nas 46 of 60, NVMe 62 of 90.
      expr = named "avg_over_time(disk_temperature_celsius[6h]) > disk_temperature_limit_celsius - 2";
      for = "1h";
      severity = "warning";
      summary = "${disk} averaged {{ with .Values.A }}{{ humanize .Value }}{{ end }} C over 6 h, at its operating limit: check fans and airflow";
    }
    {
      uid = "disk-corrected-errors-rising";
      title = "Disk needs many retries";
      # SAS only: reads that worked only after a retry. Per day over 500
      # and over ten times the disk's own lifetime average. bam's worst
      # disk averages 144 a day, so it fires from 1440 a day:
      # a scrub adds about 450 at its lifetime rate per TB read, so one that
      # trips this says the disk got worse. The others have under 400 in
      # their whole life.
      expr = named "${delayed24h} > 500 and ${delayed24h} > 10 * disk_delayed_corrected_errors / (disk_power_on_hours / 24)";
      for = "5m";
      severity = "warning";
      summary = "${disk}: {{ with .Values.A }}{{ .Value }}{{ end }} reads or writes in a day needed a retry, over ten times its normal rate: an early sign of wear";
    }
    {
      uid = "disk-reset";
      title = "Disk was reset by the kernel";
      # The kernel waits 30 s or more for an NVMe disk before it resets it;
      # whoever needs the disk, or swap on it, stands still that long. som's
      # swap disk, 2026-12-28: likely a kernel fault (../nvme-dma-map-error).
      # max_over_time: a reboot starts the count again, the digest is daily.
      expr = named "max_over_time(disk_resets_24h[1d]) > 0";
      for = "0s";
      severity = "warning";
      summary = "${disk} was reset by the kernel ({{ with .Values.A }}{{ .Value }}{{ end }} log lines in a day); what used it stood still, usually for 30 s or longer. With IO_PAGE_FAULT or DMAR lines before it suspect the kernel; without, the disk, its power saving or its slot: journalctl _TRANSPORT=kernel --since -3d -g 'nvme|IO_PAGE_FAULT|DMAR'";
    }
    {
      uid = "disk-slow";
      title = "Disk much slower than its siblings";
      # raidz waits for its slowest disk. Time per read against the pool's
      # faster quarter: over twice that, of two disks over three times. Under
      # 1 read/s or 20 ms it is noise. Since boot, 2026-12-28: bam 50, 50, 58
      # and 144 ms (a self-test ran on that one), nas' 11 HDDs 1.9 to 2.9 ms.
      expr = named "${readTime} > 0.02 and ${readTime} > on (instance, pool, type) group_left () 2 * quantile by (instance, pool, type) (0.25, ${readTime})";
      for = "1h";
      severity = "warning";
      summary = "${disk} took {{ with .Values.A }}{{ humanizeDuration .Value }}{{ end }} per read over 6 h, far more than its pool's faster disks, and holds the pool up. A self-test running (smartctl -l selftest)? Else suspect wear, heat or the cable";
    }
    {
      uid = "host-io-stalled";
      title = "Host waits for its disks";
      # PSI "full": nothing that wanted to run could, all waited for a disk.
      # 12-06 to 12-28 2026: over 30 % for 91 h on bam (12-24 on, the case
      # this is for) and 6 h on som (12-27); no other host passed 8 %.
      # Roaming machines do not send the series. Every host's value, not only
      # offenders, so keepFiringFor holds while bam swings around 30.
      expr = "rate(node_pressure_io_stalled_seconds_total[6h]) * 100";
      threshold = 30;
      for = "1h";
      keepFiringFor = "6h";
      severity = "warning";
      summary = "{{ .Labels.instance }}: everything waited for a disk {{ with .Values.A }}{{ humanize .Value }}{{ end }} % of the last 6 h. Which disk: zpool iostat -vl 5; who: /proc/<pid>/io, for an NFS server its clients";
    }
    {
      uid = "zfs-vdev-errors";
      title = "ZFS errors on a disk";
      # ZFS repaired them (else the critical rules fire). Counted since the
      # last import or `zpool clear`, so it stays until someone looked.
      expr = "sum by (instance, pool, serial, model) (zfs_vdev_errors) > 0";
      for = "10m";
      severity = "warning";
      summary = "Pool {{ .Labels.pool }} on {{ .Labels.instance }}: {{ with .Values.A }}{{ .Value }}{{ end }} read, write or checksum errors on disk {{ .Labels.serial }} ({{ .Labels.model }}), repaired. Disk or cable; then zpool clear {{ .Labels.pool }}";
    }
    {
      uid = "zfs-scrub-overdue";
      title = "ZFS scrub overdue";
      # Scrubs are monthly: 31 days, up to 6 h random delay, 21 h run time
      # on bam, and a week for laptops that pause it on battery.
      expr = "(time() - zfs_scrub_last_end_timestamp_seconds) / 86400 > 40";
      for = "1h";
      severity = "warning";
      summary = "Pool {{ .Labels.pool }} on {{ .Labels.instance }} was last scrubbed {{ with .Values.A }}{{ humanize .Value }}{{ end }} days ago (monthly): systemctl status zfs-scrub.timer";
    }
    {
      uid = "disk-worn";
      title = "SSD almost worn out";
      # Rated write endurance used up at 100. 2026-12: 18 at most.
      expr = named "disk_wear_percent >= 90";
      for = "1h";
      severity = "warning";
      summary = "${disk} has used {{ with .Values.A }}{{ .Value }}{{ end }} % of its rated write endurance: plan its replacement";
    }
    {
      uid = "disk-health-blind";
      title = "Disks not monitored";
      # Only for machines that report at all (laptops sleep, and a silent
      # server pages by itself). Six missed SMART runs; the hour lets a
      # laptop that just woke up run its timers. Also fires for a machine
      # that reports but was not deployed with this module yet.
      expr = "(" + any [
        (because "its disk-health units have not run (journalctl -u disk-health -u disk-health-smart)" (any [ (notRun "fast") (notRun "smart") ]))
        (because "smartctl gets no answer from this disk" "time() - disk_smart_last_contact_timestamp_seconds > 10800")
        (because "no short self-test passed for 45 days (journalctl -u disk-health-selftest)" ''time() - disk_selftest_ok_timestamp_seconds{kind="short"} > 45 * 86400'')
      ] + ") and on (instance) count by (instance) (up == 1)";
      for = "1h";
      severity = "warning";
      summary = "{{ .Labels.instance }}{{ if .Labels.serial }}, disk {{ .Labels.serial }}{{ end }}: {{ .Labels.why }}; a failing disk could go unnoticed";
    }
  ];
}
