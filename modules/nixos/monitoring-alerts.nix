# Fleet alerts: Grafana unified alerting on the monitoring server (edi),
# evaluated against the Mimir datasource the clan-core monitoring service
# provisions. Trigger: som filled its ZFS pool to 0 B and nobody noticed.
#
# Rules (folder "Fleet", evaluated every minute, routed by `severity`):
#   - filesystem >= 85 % used (warning) / >= 95 % (critical), held 30 min
#   - filesystem 60-85 % used and projected to fill within 24 h (warning)
#   - filesystem 85-95 % used and projected to fill within 6 h (critical)
#   - som's pool under 200 GB free (warning) / under 100 GB (critical)
#   - ZFS pool past 85 % and something in it grew by a third of what is
#     left within 2 h: names the dataset or owner (critical;
#     ./zfs-growth)
#   - without ZFS: a directory that at its pace fills the disk within a week
#     (warning; ./zfs-growth/plain-rule.nix)
#   - ext4 storage limits not active for 3 days (warning; ./entity-storage)
#   - always-on host sent no samples for 15 min (critical), held 15 min
#   - system service unit failed for 15 min (warning)
#   - a system service that has kept dying and being restarted for 5 h
#     (warning; ./unit-restarts): Restart= never counts as failed
#   - a laptop's battery charge limit not taken or not holding for half an hour
#     (warning; ./charge-limit)
#   - a sign-in unit (oauth2-proxy*, pocket-id) unable to start for 10 min
#     (critical): retrying in a loop, which never counts as failed, or failed
#   - ZFS pool not ONLINE (critical)
#   - disks (./disk-health/rules.nix): a pool disk not ONLINE, a disk gone,
#     failing or losing sectors, unrepaired scrub errors (critical); too
#     hot, worn, many retries, NVMe resets, repaired ZFS errors, scrub
#     overdue, disks not monitored, a disk over twice as slow as its pool's
#     others, a host waiting for its disks > 30 % of 6 h (warning)
#   - PostgreSQL text indexes still in an old glibc's order
#     (./postgres-collation/rules.nix): duplicates, no space, or not done
#     after 13 h (critical)
#   - a PostgreSQL database without a good dump for the backup for two days
#     (./postgres-dumps/rules.nix, critical)
#   - bitmagnet's index (./bitmagnet/banlist-rules.nix): torrents with banned
#     names in it (critical), not checked for two days (warning)
#   - a container slot without a fresh copy on another machine
#     (./slot-backup/rules.nix, critical)
#   - laptops (./laptop-health/rules.nix): battery losing capacity fast or
#     kept full on the charger, hot inside for hours, none of it
#     reported (warning); a sleeping laptop is no alert
#   - memory thrash: all non-idle tasks stalled on memory (PSI "full")
#     > 20 % of the time over 5 min, held 10 min (critical); the OOM
#     killers and per-unit caps should have acted long before
#   - a server booted on another kernel/initrd/module set/params than its
#     current system for 2 h (critical; ./restart-needed, laptops excluded)
#   - a server with a written but never booted boot entry and no reboot
#     scheduled (auto-deploy's waiter gone) for 30 min (critical;
#     ./restart-needed/promql.nix; boot-counting fallbacks excluded)
#   - ZFS dataset quota/refquota >= 80 % used (warning) / >= 95 % (critical),
#     held 30 min
#   - SearXNG (som, ./searxng-canary) degraded for 1 h: the canary query
#     not relevant, < 2 engines on topic, an engine answering junk, or the
#     canary stale (warning)
#   - a recurring task (./recurring-tasks: registry, exporter) past its SLO:
#     no successful run in time, or its result too old (warning, held
#     15 min); one generic rule, the SLOs come with the metrics
#   - a host we operate still running a kernel with a known exploit after
#     12 h, or any other finding of ./infra-space/patch-watch.nix after
#     48 h (critical); one being worked on (warning); the check not run
#     for 2 h (critical)
#   - a machine's deploy guard rolled back a live switch (critical, while
#     its rollback flag is set: ./self-heal/deploy-guard.nix)
#   - the runtime watchdog rebooted a cut-off machine (critical, 2 h); it
#     repaired one (warning, digest); a gate holds its reboot for 30 min
#     (warning) (./self-heal/watchdog.nix)
#   - a machine rebooted through a kernel panic (critical, 2 h;
#     ./self-heal/selfheal.py, boot_after_panic)
#   - hermes work a restart interrupted (a turn, a subagent, a session the
#     startup resume could not reopen) not resumed (critical; the exporter
#     in ./recurring-tasks also files a decision-registry work item)
#   - the resume monitor unable to read an agent's state for 20 min (warning)
#   - a recurring-tasks exporter silent for 1 h (critical): the dead man's
#     switch, evaluated here on edi, independent of the exporting host
#   - a LAN's DNS server (the home router, probed from bam by
#     ./monitoring-lan-dns.nix) not answering for 5 min, or its probe stale
#     for 10 min (critical, held 15 min)
#   - the Voice PE on the LAN but not connected to som's voice-sophon-device
#     for 10 min, or its probe stale (critical; ./voice-sophon deviceMac)
#   - TeamClaude subscription OAuth expiring or rejected (warning); stale
#     OAuth status is a separate gateway-level warning, not a re-login
#   - Dave's Agave not following GitHub's main for an hour, its force-push
#     gate closed for an hour, or its probe stale (critical;
#     ./spaces/agave-fleet-sync-metrics.nix)
#   - Webtor's vault cleaner (./webtor/vault-gc.nix) stopped itself (its
#     playback record not trusted, half the vault due at once, Webtor's
#     API failing), or what is played not recorded for 2 h (warning;
#     nothing is removed meanwhile)
#   - a self-hosted Agave instance not answering on its name for 10 min, or
#     its probe stale (critical; ./spaces/agave)
# ZFS is judged per pool from ./monitoring-zfs-pools.nix (pool health and the
# root dataset's used/avail) plus per-dataset quota usage from the same
# exporter; per-dataset filesystem series are skipped.
#
# Every PromQL expression returns only offending series (value > 0), so an
# empty result is the healthy state: noDataState = OK. A query error (Mimir
# down) fires Grafana's DatasourceError alert instead of silently passing;
# it carries the failing rule's labels, severity included, so a warning
# rule's error is muted and shows up in the digest instead.
# Hosts that go silent are caught by absent_over_time, not by NoData.
#
# Rules with keepFiringFor (hysteresis: stays firing that long after the
# condition clears) return a value for EVERY series and threshold in B:
# a series that drops out of the result resolves at once, keepFiringFor
# only holds series that are present and below the threshold.
#
# Per-agent quotas (home/<u>, scratch/<u> of ./entity-storage) belong to
# the tenant, whose caches sit near the limit by design: home only warns,
# scratch pages only at >= 98 % for 30 min. Other datasets with a quota
# (system, slots) keep the 80 %/95 % pair.
#
# Notifications: only severity=critical goes to Telegram in real time
# (repeat once a day, with a resolved message). severity=warning is muted
# in Grafana and collected by ./monitoring-alert-digest into one message
# at 09:00 (+07). Grafana's policy tree can't do that itself: an active
# time window still flushes on group_interval ticks, and a group drops
# warnings that resolved before the window. No inhibition rules: Grafana
# provisions them only through its API, not from files, and they would
# save < 5 messages a week.
#
# Telegram needs the grafana-telegram vars, whose generator only exists
# while hyper.monitoringAlerts.telegram.enable is set (edi sets it):
#   1. Create a bot with @BotFather, add it to the target chat, and read the
#      chat id (e.g. from https://api.telegram.org/bot<token>/getUpdates).
#   2. clan vars generate edi --generator grafana-telegram
#      (prompts for the bot token and the chat id)
#   3. clan machines update edi
# With the option off, the rules still evaluate and show in Grafana and
# notifications go to Grafana's unconfigured default contact point.
{ config, lib, ... }:
let
  cfg = config.hyper.monitoringAlerts;

  # Per-agent datasets (./entity-storage): <dataset>/home/<u> (refquota)
  # and <nobackup>/scratch/<u> (quota; ~/.cache, containers and sbox
  # state are binds from it, so it is the only scratch dataset per user).
  # The regex does not match <nobackup>/scratch-retired/<u>-<name> (old
  # children kept until entity-storage-migrate --finalize-fold).
  agentHomeRe = ".*/home/[^/]+";
  agentScratchRe = ".*/scratch/[^/]+";

  # Upstream pins the uid; look it up so a rename upstream fails loudly here.
  mimirUid =
    (lib.findFirst (d: d.type == "prometheus")
      (throw "monitoring-alerts: no prometheus datasource provisioned")
      config.services.grafana.provision.datasources.settings.datasources
    ).uid;

  # Pseudo and network filesystems: tmpfs/ramfs are sized by RAM, the rest
  # mirror space owned by another machine (nfs from bam, sshfs storagebox,
  # fuse bind views of local paths) and would alert on every client.
  # ZFS is handled per pool below.
  fsSel = ''fstype!~"zfs|tmpfs|devtmpfs|ramfs|efivarfs|overlay|squashfs|autofs|nfs.*|fuse.*"'';

  # Used share as df shows it: used / (used + avail). 1 - avail/size would
  # top out near 95 % on ext4, whose root-reserved blocks are never avail.
  # Read-only mounts never grow; /nix/store is a read-only bind of /nix.
  plainUsage = ''
    (1 - node_filesystem_avail_bytes{${fsSel}}
      / (node_filesystem_size_bytes{${fsSel}} - node_filesystem_free_bytes{${fsSel}} + node_filesystem_avail_bytes{${fsSel}}))
      unless on (instance, device, mountpoint) node_filesystem_readonly == 1'';

  # ZFS datasets share their pool's free space, so per-dataset alerts would
  # fire once per dataset and miss snapshots/unmounted datasets; the pool
  # root dataset's used + avail is the usable pool size.
  zfsUsage = "(zfs_pool_used_bytes / (zfs_pool_used_bytes + zfs_pool_avail_bytes))";

  # som builds for the fleet and its agents, up to ~40 GB/h: how long it has
  # left depends on the bytes free, not on the share. Dave, 2026-12-28: under
  # 100 GB is critical, the warning much earlier. The store GC starts at the same
  # 200 GB (machines/som/storage.nix). "Filesystem full" leaves this pool out:
  # its 95 % are the same 100 GB.
  somFree = "zfs_pool_avail_bytes{instance=\"som\",pool=\"zroot\"}";

  usage = "((${plainUsage}) or ${zfsUsage})";

  # The query's value as a percentage. Grafana also expands annotations for
  # states without values (the Normal state an empty result maps to), where
  # .Values.A is nil and humanizePercentage fails.
  pct = "{{ with .Values.A }}{{ humanizePercentage .Value }}{{ end }}";

  # Both series carry the same dataset/kind/instance labels, so they divide
  # one-to-one; kind tells quota (used) from refquota (referenced) apart.
  quotaUsageOf =
    sel: "(zfs_dataset_quota_used_bytes{${sel}} / zfs_dataset_quota_bytes{${sel}})";
  quotaUsage = quotaUsageOf ''dataset!~"${agentHomeRe}|${agentScratchRe}"'';
  agentHomeQuota = quotaUsageOf ''dataset=~"${agentHomeRe}"'';
  agentScratchQuota = quotaUsageOf ''dataset=~"${agentScratchRe}"'';
  quotaSummary = "ZFS dataset {{ .Labels.dataset }} on {{ .Labels.instance }} is at ${pct} of its {{ .Labels.kind }}";

  # Fires only for filesystems already past 60 %: a large build writing into
  # an empty disk extrapolates to "full" without being a problem. The 6 h
  # window and 1 h `for` ride out single bursts.
  # Fires only below 85 %: above that, the usage rules already fire.
  predictFull = ''
    (((${plainUsage}) > 0.6
      and on (instance, device, mountpoint)
        predict_linear(node_filesystem_avail_bytes{${fsSel}}[6h], 86400) < 0)
    or
    (${zfsUsage} > 0.6
      and on (instance, pool)
        predict_linear(zfs_pool_avail_bytes[6h], 86400) < 0))
    unless ${usage} >= 0.85'';

  # Past 85 % and filling fast enough to be full within 6 h (2 h window):
  # pages, because by the time 95 % pages a build burst has eaten the rest
  # (som 2026-11-16: 208 GiB to 0 in 5.5 h). Over som's 35 days before it
  # was added it would have fired on 5 days, three of them reaching 95 %.
  # Below 95 % only: from there "Filesystem full" pages for the same event.
  fillingFast = ''
    (((${plainUsage}) > 0.85
      and on (instance, device, mountpoint)
        predict_linear(node_filesystem_avail_bytes{${fsSel}}[2h], 21600) < 0)
    or
    (${zfsUsage} > 0.85
      and on (instance, pool)
        predict_linear(zfs_pool_avail_bytes[2h], 21600) < 0))
    unless ${usage} >= 0.95'';

  # absent_over_time copies the equality matchers into its result, so each
  # silent host comes back labelled with its instance (1). A reporting host
  # yields 0 under the same labels, so the series stays present and
  # keepFiringFor can hold it.
  hostDown = lib.concatMapStringsSep " or " (
    host:
    let
      sel = ''job="integrations/unix", instance="${host}"'';
    in
    ''absent_over_time(up{${sel}}[10m]) or count by (job, instance) (count_over_time(up{${sel}}[10m])) * 0''
  ) cfg.alwaysOn;

  fsLabel = "{{ if .Labels.pool }}pool {{ .Labels.pool }}{{ else }}{{ .Labels.mountpoint }}{{ end }}";

  # Annotations go through Grafana's provisioning interpolation, which
  # expands `$name` as an environment variable; the dot forms (.Labels,
  # .Values) avoid `$` entirely. Query models are passed through raw.
  rule =
    {
      uid,
      title,
      expr,
      for,
      severity,
      summary,
      # Condition on A's value (B); "gt" 0 for expressions that return
      # only offending series.
      op ? "gt",
      threshold ? 0,
      keepFiringFor ? null,
    }:
    {
      inherit uid title for;
      condition = "B";
      noDataState = "OK";
      execErrState = "Error";
      labels = { inherit severity; };
      annotations = { inherit summary; };
    }
    // lib.optionalAttrs (keepFiringFor != null) { inherit keepFiringFor; }
    // {
      data = [
        {
          refId = "A";
          datasourceUid = mimirUid;
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          model = {
            refId = "A";
            inherit expr;
            instant = true;
            range = false;
            datasource = {
              type = "prometheus";
              uid = mimirUid;
            };
          };
        }
        {
          refId = "B";
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "threshold";
            expression = "A";
            conditions = [
              {
                evaluator = {
                  type = op;
                  params = [ threshold ];
                };
              }
            ];
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
          };
        }
      ];
    };

  telegram = config.clan.core.vars.generators.grafana-telegram.files;

  recurring = import ./recurring-tasks/promql.nix { inherit lib; };
  diskHealth = import ./disk-health/rules.nix;
  laptopHealth = import ./laptop-health/rules.nix;
  postgresCollation = import ./postgres-collation/rules.nix;
  postgresDumps = import ./postgres-dumps/rules.nix;
  slotBackup = import ./slot-backup/rules.nix;
  bitmagnetBanlist = import ./bitmagnet/banlist-rules.nix;
  patchWatch = import ./infra-space/patch-watch/promql.nix;
  recurringHosts = lib.unique (lib.mapAttrsToList (_: t: t.host) (import ./recurring-tasks/registry.nix));

  # 5 min exporter timer; use its payload timestamp (Alloy can still scrape
  # an old file). Allow 2 min of clock skew, not a far-future heartbeat.
  teamclaudeHost = "som";
  teamclaudeSelector = ''{instance="${teamclaudeHost}"}'';
  teamclaudeOAuthAge = "(time() - teamclaude_oauth_status_collected_timestamp_seconds${teamclaudeSelector})";
  teamclaudeOAuthFresh = "(${teamclaudeOAuthAge} >= -120 and ${teamclaudeOAuthAge} < 1200)";
  teamclaudeExpiry = "teamclaude_account_oauth_refresh_expiry_timestamp_seconds${teamclaudeSelector}";
  teamclaudeRunbook = "https://github.com/DavHau/hyperconfig/blob/main/docs/teamclaude-oauth-recovery.md";
in
{
  options.hyper.monitoringAlerts = {
    alwaysOn = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # Machines expected to report around the clock. amy, vit and joy are
      # laptops and cm-pi does not run Alloy; listing them would page on
      # every lid close. edi hosts Grafana itself, so its entry only catches
      # a broken local Alloy, not edi going down.
      default = [
        "bam"
        "edi"
        "nas"
        "sgp"
        "som"
      ];
      description = "Instances whose silence for 10 minutes is a critical alert.";
    };

    telegram.enable = lib.mkEnableOption "Telegram notifications (needs the grafana-telegram vars)";
  };

  config = lib.mkMerge [
    {
      services.grafana.provision.alerting.rules.settings = {
        apiVersion = 1;
        groups = [
          {
            orgId = 1;
            name = "fleet";
            folder = "Fleet";
            interval = "1m";
            rules = [
              (rule {
                uid = "fleet-fs-almost-full";
                title = "Filesystem almost full";
                # No upper bound: past 95 % it keeps firing next to
                # "Filesystem full" instead of resolving into it.
                expr = usage;
                op = "gte";
                threshold = 0.85;
                for = "15m";
                keepFiringFor = "30m";
                severity = "warning";
                summary = "${fsLabel} on {{ .Labels.instance }} is ${pct} full";
              })
              (rule {
                uid = "fleet-fs-full";
                title = "Filesystem full";
                # Held 30 min, so usage hovering around 95 % pages once.
                expr = "${usage} unless on (instance, pool) ${somFree}";
                op = "gte";
                threshold = 0.95;
                for = "5m";
                keepFiringFor = "30m";
                severity = "critical";
                summary = "${fsLabel} on {{ .Labels.instance }} is ${pct} full";
              })
              (rule {
                uid = "fleet-fs-filling";
                title = "Filesystem filling up";
                expr = predictFull;
                for = "1h";
                severity = "warning";
                summary = "${fsLabel} on {{ .Labels.instance }} (${pct} full) is projected to fill within 24h";
              })
              (rule {
                uid = "fleet-fs-filling-fast";
                title = "Filesystem filling fast";
                expr = fillingFast;
                # Only offending series come back (no keepFiringFor, see
                # the header): the 30 min `for` rides out single bursts.
                for = "30m";
                severity = "critical";
                summary = "${fsLabel} on {{ .Labels.instance }} is past 85 % and projected to be full within 6h";
              })
              (rule {
                uid = "som-pool-low";
                title = "som under 200 GB free";
                expr = somFree;
                op = "lt";
                threshold = 200000000000;
                for = "15m";
                keepFiringFor = "30m";
                severity = "warning";
                summary = "som has {{ with .Values.A }}{{ humanize .Value }}B{{ end }} left; its store GC works harder from here (docs/storage-layout.md, \"The pool is filling\")";
              })
              (rule {
                uid = "som-pool-critical";
                title = "som under 100 GB free";
                expr = somFree;
                op = "lt";
                threshold = 100000000000;
                for = "5m";
                keepFiringFor = "30m";
                severity = "critical";
                summary = "som has {{ with .Values.A }}{{ humanize .Value }}B{{ end }} left (docs/storage-layout.md, \"The pool is filling\")";
              })
              (rule (import ./zfs-growth/rule.nix))
              (rule (import ./zfs-growth/plain-rule.nix))
              (rule {
                uid = "fleet-storage-limits-off";
                title = "Storage limits not active";
                # Days are normal after a first deploy (old boot entries go with
                # the store GC); one made by hand kept vit's off for good.
                expr = "max_over_time(entity_storage_limits_active[10m])";
                op = "lt";
                threshold = 1;
                for = "3d";
                severity = "warning";
                summary = "{{ .Labels.instance }}: the users' storage limits have been off for 3 days. Boot entries that hold them back are listed there in /var/lib/entity-storage-ext4/blocked; if none is, it needs a restart";
              })
              (rule (import ./io-stalls/rule.nix))
              (rule (import ./bitmagnet/rematch-rule.nix))
              (rule {
                uid = "fleet-host-down";
                title = "Host stopped reporting";
                # 10 min absent + 5 min for = paged after 15 min of
                # silence; held 15 min, so a flapping remote_write
                # (bam, 2026-11-08) pages once.
                expr = hostDown;
                for = "5m";
                keepFiringFor = "15m";
                severity = "critical";
                summary = "{{ .Labels.instance }} has sent no metrics for 15 minutes";
              })
              # The flag stays until someone runs `selfheal clear` on the
              # machine (deploys to it are blocked meanwhile): one page,
              # repeated daily while it stays. The 20 min window bridges
              # the reboot right after the rollback, when no samples
              # arrive, so the alert neither waits for nor flaps on it.
              (rule {
                uid = "selfheal-deploy-rolled-back";
                title = "Deploy rolled back";
                expr = "max by (instance, reason) (max_over_time(selfheal_deploy_guard_rolled_back[20m])) > 0";
                for = "0s";
                severity = "critical";
                summary = "{{ .Labels.instance }} rolled back a deploy ({{ .Labels.reason }} unhealthy after the switch) and rebooted into the previous generation; deploys to it are blocked until `selfheal clear` on {{ .Labels.instance }} (docs/self-heal.md)";
              })
              # Boot counting (self-heal part 3) gave up on the newest
              # generation and booted an older entry, or someone picked one
              # in the menu: the machine is up, the deploy is not. Stays
              # until the next deploy or reboot into the profile; digest.
              (rule {
                uid = "selfheal-boot-fallback";
                title = "Booted an older generation";
                expr = "max by (instance) (selfheal_boot_fallback) > 0";
                for = "30m";
                severity = "warning";
                summary = "{{ .Labels.instance }} runs an older generation than its system profile: the new one never booted healthy (boot counting fell back) or was not picked; see `selfheal status` and docs/self-heal.md";
              })
              # Store integrity (./self-heal/verify-closure.nix, part 7): a
              # new generation's store paths are damaged on disk and could
              # not be repaired; its switch/boot entry was refused. Pages:
              # the machine owes a deploy until someone repairs the store.
              (rule {
                uid = "selfheal-store-corrupt";
                title = "Corrupt Nix store paths, deploy refused";
                expr = "max by (instance) (selfheal_store_corrupt) > 0";
                for = "0s";
                severity = "critical";
                summary = "{{ .Labels.instance }} refused to boot/switch into a new generation: store paths of its closure are damaged on disk and could not be repaired (docs/self-heal.md part 7: `nix store verify --no-trust -r <toplevel>`, `nix-store --repair-path`)";
              })
              # Runtime watchdog (./self-heal/watchdog.nix). A watchdog
              # reboot pages once: the machine was cut off for 30 min and
              # came back by itself; look at why. The stamp lasts, so the
              # window (2 h) bounds the alert; the reboot itself (minutes
              # without samples) sits inside it. A watchdog ROLLBACK sets the
              # deploy guard's flag and pages as "Deploy rolled back" above,
              # so it has no rule of its own (one page per event).
              (rule {
                uid = "selfheal-watchdog-reboot";
                title = "Watchdog rebooted a cut-off machine";
                expr = ''max by (instance, kind) (time() - selfheal_watchdog_last_reboot_timestamp_seconds{kind="reboot"} < 7200)'';
                for = "0s";
                severity = "critical";
                summary = "{{ .Labels.instance }} was unreachable (sshd down or no overlay anchor) for 30 min and the runtime watchdog rebooted it; `selfheal watchdog status` and /var/lib/selfheal/log.jsonl on {{ .Labels.instance }} (docs/self-heal.md)";
              })
              # The kernel panicked and rebooted the machine: it is back, so
              # nothing else would tell (vit, twice in December 2026). The
              # stamp is the time of the boot, hence the window.
              (rule {
                uid = "selfheal-boot-after-panic";
                title = "Machine rebooted through a kernel panic";
                expr = "max by (instance, reason) (time() - selfheal_boot_after_panic_timestamp_seconds < 7200)";
                for = "0s";
                severity = "critical";
                summary = "{{ .Labels.instance }} rebooted itself after a kernel panic ({{ .Labels.reason }}); what ran then was cut off. Trace: /var/lib/systemd/pstore on {{ .Labels.instance }} (docs/self-heal.md, part 8)";
              })
              # A hang the hardware watchdog ended, also one after an orderly
              # shutdown (./self-heal/hardware-watchdog.nix).
              (rule {
                uid = "selfheal-boot-after-watchdog";
                title = "Hardware watchdog ended a hang";
                expr = "max by (instance, source) (time() - selfheal_boot_after_watchdog_timestamp_seconds < 7200)";
                for = "0s";
                severity = "warning";
                summary = "{{ .Labels.instance }} hung and its hardware watchdog reset it ({{ .Labels.source }}). `journalctl -b -1` on {{ .Labels.instance }} shows whether it was shutting down (docs/self-heal.md, part 2)";
              })
              # Down without a shutdown and without a panic's record. Where a
              # record normally survives that is most likely a power cut or a
              # reset (the hardware watchdog's too, where it leaves no sign): digest. Elsewhere it may have been a failure: page.
              (rule {
                uid = "selfheal-boot-after-power-loss";
                title = "Power cut or hard reset";
                expr = ''max by (instance) (time() - selfheal_boot_after_power_loss_timestamp_seconds{trace="works"} < 7200)'';
                for = "0s";
                severity = "warning";
                summary = "{{ .Labels.instance }} went down without a shutdown and left no kernel record: a power cut or a hard reset (docs/self-heal.md, part 10)";
              })
              (rule {
                uid = "selfheal-boot-after-unknown-end";
                title = "Machine went down without a shutdown";
                expr = ''max by (instance) (time() - selfheal_boot_after_power_loss_timestamp_seconds{trace="unknown"} < 7200)'';
                for = "0s";
                severity = "critical";
                summary = "{{ .Labels.instance }} went down without a shutdown: a power cut, a reset, or a failure whose record was lost (its last planned restart didn't show that it keeps one). Check its disk: `journalctl -b -1`, SMART (docs/self-heal.md, part 10)";
              })
              # Repairs that worked are routine; the digest lists the
              # machines that needed one in the last day.
              (rule {
                uid = "selfheal-watchdog-repair";
                title = "Watchdog repaired a machine";
                expr = ''sum by (instance) (increase(selfheal_watchdog_actions_total{action=~"restore|mesh_restart|uplink_restart"}[1h])) > 0'';
                for = "0s";
                keepFiringFor = "1h";
                severity = "warning";
                summary = "the runtime watchdog on {{ .Labels.instance }} restarted stopped services, mesh daemons or the uplink in the last hour (`selfheal watchdog status`)";
              })
              # Reachable, but a mesh daemon stays dead after the repairs
              # (never a reboot for it): digest.
              (rule {
                uid = "selfheal-watchdog-degraded";
                title = "Mesh daemon down (reachable)";
                expr = ''max by (instance) (selfheal_watchdog_state{state="degraded"}) > 0'';
                for = "1h";
                severity = "warning";
                summary = "a mesh daemon on {{ .Labels.instance }} stays down although the machine is reachable; the runtime watchdog keeps restarting it but never reboots for it (`selfheal watchdog status`)";
              })
              # D19: the tang peer's peer-down override needs a recent
              # sighting; a peer not seen for 2 h while we are fine (a
              # missing key, a rotated host key, the peer down) silently
              # turns the override off: look before an outage needs it.
              (rule {
                uid = "selfheal-watchdog-peer-unseen";
                title = "Tang peer not seen by the watchdog";
                expr = ''max by (instance) ((time() - selfheal_watchdog_peer_last_seen_timestamp_seconds > 7200) and on (instance) selfheal_watchdog_state{state="ok"} == 1)'';
                for = "30m";
                severity = "warning";
                summary = "{{ .Labels.instance }}'s runtime watchdog has not reached its tang peer for over 2 h (peer key, host key or the peer itself): its peer-down reboot override is off until it does (`selfheal watchdog status`, docs/self-heal.md)";
              })
              # Cut off but a gate holds the reboot (the tang peer, a hold,
              # the daily cap): a person must look. Seat gates are excluded
              # (a cancel blocks for exactly 30 min by design); 35 min rides
              # out a gate that clears at its edge. peer-rebooting while the
              # tang peer counts down or was seat-cancelled can reach it, which
              # is wanted; peer-handshake and just-repaired last one tick.
              (rule {
                uid = "selfheal-watchdog-blocked";
                title = "Watchdog reboot blocked";
                expr = ''max by (instance, gate) (selfheal_watchdog_reboot_blocked{gate!~"seat-.*"}) > 0'';
                for = "35m";
                severity = "warning";
                summary = "{{ .Labels.instance }} is cut off but its runtime watchdog may not reboot ({{ .Labels.gate }}); docs/self-heal.md";
              })
              (rule {
                uid = "fleet-unit-failed";
                title = "Systemd unit failed";
                # All system units, not clan's nixos_systemd_unit_state:
                # that one only covers services.<name>.enable services, so
                # plain systemd.services failures went unseen. Coredump
                # handlers fail with the crash they record; the crashed unit
                # itself alerts.
                # charge-limit has its own rule below.
                expr = ''node_systemd_unit_state{state="failed", name!~"systemd-coredump@.*|charge-limit[.]service"} == 1'';
                for = "15m";
                severity = "warning";
                summary = "{{ .Labels.name }} on {{ .Labels.instance }} has failed";
              })
              (rule {
                uid = "fleet-unit-restart-loop";
                title = "Systemd unit keeps restarting";
                expr = (import ./unit-restarts/promql.nix).restartLoop;
                for = "5h";
                severity = "warning";
                summary = "{{ .Labels.name }} on {{ .Labels.instance }} has kept dying and being restarted for hours (journalctl -u {{ .Labels.name }})";
              })
              (rule {
                uid = "charge-limit-not-set";
                title = "Charge limit not set";
                # ./charge-limit retries every 5 min and is `activating`
                # meanwhile, so it is never failed for 15 min on end: more
                # than half of the last 30 min, and now reporting (asleep:
                # no alert).
                expr = ''avg_over_time(node_systemd_unit_state{state="failed", name="charge-limit.service"}[30m]) > 0.5 and max_over_time(node_systemd_unit_state{state="failed", name="charge-limit.service"}[6m]) == 1'';
                for = "15m";
                severity = "warning";
                summary = "The battery of {{ .Labels.instance }} may charge to 100 %: its charge limit is not taken or does not hold (journalctl -u charge-limit)";
              })
              # A login proxy that can't reach its issuer retries forever
              # (hyperhermes/lib/sso.nix retryIssuerUnit), and a pocket-id
              # that never gets ready is restarted at each start timeout:
              # both are `activating`, never `failed`, so the rule above
              # misses them. A pocket-id that exits at once does end up
              # `failed`; every sign-in depends on it, so that pages too.
              # Fires when every 5 min window of the last 10 min (20 samples
              # each) saw such a state: one restart, or an outage under
              # ~5 min, does not.
              (rule {
                uid = "sso-unit-restart-loop";
                title = "Sign-in service cannot start";
                expr = ''sum without (state) (avg_over_time(node_systemd_unit_state{state=~"activating|failed", name=~"(oauth2-proxy.*|pocket-id)[.]service"}[5m]))'';
                threshold = 0.04;
                for = "10m";
                severity = "critical";
                summary = "{{ .Labels.name }} on {{ .Labels.instance }} has not been able to start for 10 min: sign-ins through it are down (journalctl -u {{ .Labels.name }}; is pocket-id on edi answering?)";
              })
              (rule {
                uid = "fleet-zpool-unhealthy";
                title = "ZFS pool not online";
                expr = diskHealth.zpoolUnhealthy;
                for = "5m";
                severity = "critical";
                summary = "ZFS pool {{ .Labels.zpool }} on {{ .Labels.instance }} is {{ .Labels.state }}";
              })
              (rule {
                uid = "fleet-memory-thrash";
                title = "Host thrashing on memory";
                # som 2026-12-06: ~60 % full stall for half an hour before
                # the kernel OOM killer freed anything big. Normal peaks
                # (a build swapping) stay far below 20 %.
                # Every host's value (not only offenders), so keepFiringFor
                # holds through a short dip.
                expr = "rate(node_pressure_memory_stalled_seconds_total[5m]) * 100";
                threshold = 20;
                for = "10m";
                keepFiringFor = "15m";
                severity = "critical";
                summary = "{{ .Labels.instance }}: tasks stalled on memory {{ with .Values.A }}{{ humanize .Value }}{{ end }} % of the time for 10 min (RAM and swap full?)";
              })
              # nix-daemon workers (./nix-daemon-reaper). A reap means some
              # client left a worker behind for 15 min: the reaper keeps
              # builds going, the cause still needs a look (digest).
              (rule {
                uid = "nix-daemon-workers-reaped";
                title = "nix-daemon workers with a dead client reaped";
                expr = "sum by (instance) (increase(nix_daemon_workers_reaped_total[1h])) > 0";
                for = "0s";
                keepFiringFor = "1h";
                severity = "warning";
                summary = "{{ .Labels.instance }}: nix-daemon-reaper killed {{ with .Values.A }}{{ humanize .Value }}{{ end }} daemon workers in the last hour whose client was gone for 15 min (journalctl -u nix-daemon-reaper; modules/nixos/nix-daemon-reaper)";
              })
              # Many at once, or reaps that don't keep up: the 2026-12-18
              # shape (2500 workers, every build hung). Pages.
              (rule {
                uid = "nix-daemon-workers-piling-up";
                title = "nix-daemon workers with a dead client piling up";
                expr = "max by (instance) (nix_daemon_workers_client_closed) > 50 or sum by (instance) (increase(nix_daemon_workers_reaped_total[1h])) > 50";
                for = "10m";
                severity = "critical";
                summary = "{{ .Labels.instance }}: over 50 nix-daemon workers whose client is gone (or reaped in the last hour); something blocks workers (gc.lock? `grep -c -- '->' /proc/locks`, `ss -xp`; modules/nixos/nix-daemon-reaper)";
              })
              (rule {
                uid = "nix-gc-lock-waiters";
                title = "Processes queued on the Nix GC lock";
                # Builds never queue on it (they register roots through the
                # GC's socket); only GCs and infra-space-gcroot do. Waiting
                # behind a fast-nix-gc unit is normal (som: up to ~90 min)
                # and bounded by the units' TimeoutStartSec (a stuck one
                # fails: fleet-unit-failed); 30 min of waiters behind
                # anything else means a stuck GC and builds hanging at
                # "waiting for the big garbage collector lock". A GC unit
                # that hangs holding it pages only through
                # fleet-unit-failed, after its 4 h (free-space) or 6 h
                # (daily) timeout.
                expr = "max by (instance) (nix_gc_lock_waiters) > 0 unless on (instance) max by (instance) (nix_gc_lock_held_by_gc_unit) == 1";
                for = "30m";
                severity = "critical";
                summary = "{{ .Labels.instance }}: {{ with .Values.A }}{{ humanize .Value }}{{ end }} processes have waited on /nix/var/nix/gc.lock for 30 min, not behind a fast-nix-gc unit: builds hang (who holds it: gc.lock's dev:inode in /proc/locks; modules/nixos/fast-nix-gc)";
              })
              # One message per machine while such a root exists: made by hand,
              # by a job, or by a module that doesn't say so. It goes by
              # itself after 30 days; this is for what it holds until then.
              (rule {
                uid = "gcroots-ownerless";
                title = "Nix GC root without an owner or an end";
                expr = "max by (instance) (gcroots_ownerless) > 0 or max by (instance) (gcroots_endless) > 0 or max by (instance) (gcroots_problems) > 0";
                for = "6h";
                severity = "warning";
                summary = "{{ .Labels.instance }}: a GC root nobody owns, or one the sweep can't end: `guest-gcroots check` there names it; a module that makes roots declares them in hyper.guestGcroots.hostRoots (modules/nixos/guest-gcroots/sweep.nix)";
              })
              (rule {
                uid = "gcroots-held-by-processes";
                title = "Much of the Nix store held by running processes alone";
                # som 2026-12: 19 GiB with a dozen agents and builds
                expr = "max by (instance) (gcroots_process_only_bytes) > 60e9";
                for = "24h";
                severity = "warning";
                summary = "{{ .Labels.instance }}: over 60 GB of the Nix store stay only because processes run, for a day now; no expiry ends that (`guest-gcroots all` there, lines `process`, names the units)";
              })
              (rule {
                uid = "fleet-reboot-pending";
                title = "Server left on an old kernel/module set";
                # ./restart-needed's one rule (kernel, initrd, kernel
                # modules e.g. NVIDIA, params: booted != current), exported
                # on servers only (laptops: their taskbar badge). vit ran
                # a new NVIDIA userspace on the old module for 25 h
                # (2026-12-09): the deploy tools now reboot; this catches
                # any path that switched live anyway.
                expr = "restart_needed";
                for = "2h";
                severity = "critical";
                summary = "{{ .Labels.instance }} booted a kernel/initrd/module set or kernel params other than its current system's for 2 h: reboot it (deploy tools: auto-deploy apply <m> reboot)";
              })
              (rule {
                uid = "fleet-boot-entry-stranded";
                title = "Server has a new boot entry but no reboot coming";
                # ./restart-needed: the boot default has other boot parts
                # than the booted system (a reboot deploy wrote its entry)
                # and auto-deploy's reboot waiter is not active. 2026-12-16:
                # som's waiter was stopped mid-wait, the new kernel stayed
                # unbooted and a chain waiting for som's reboot waited on in
                # silence; fleet-reboot-pending can't see this (booted ==
                # current boot parts until the reboot). The waiter itself
                # waits at most 10 min (for a Tang peer), so a waiting som
                # never fires. A hand-made
                # `switch-to-configuration boot` without a reboot fires too
                # (the same stranded state, on purpose).
                expr = (import ./restart-needed/promql.nix).bootEntryStranded;
                for = "30m";
                severity = "critical";
                summary = "{{ .Labels.instance }} has a boot entry with a new kernel/initrd/modules/params that was never booted, and no reboot is scheduled (auto-deploy-reboot gone): it stays on the old kernel until someone reboots it (deploy tools: auto-deploy apply <m> reboot; check why the waiter ended: journalctl -u auto-deploy-reboot)";
              })
              (rule {
                uid = "fleet-agent-home-quota";
                title = "Agent home quota almost full";
                expr = "${agentHomeQuota} >= 0.9";
                for = "6h";
                severity = "warning";
                summary = quotaSummary;
              })
              (rule {
                uid = "fleet-agent-scratch-quota";
                title = "Agent scratch quota almost full";
                expr = "${agentScratchQuota} >= 0.9";
                for = "6h";
                severity = "warning";
                summary = quotaSummary;
              })
              (rule {
                uid = "fleet-agent-scratch-quota-full";
                title = "Agent scratch quota full";
                # Cache churn bursts to 100 % and back by itself; only a
                # scratch full for 30 min pages.
                expr = agentScratchQuota;
                op = "gte";
                threshold = 0.98;
                for = "30m";
                keepFiringFor = "15m";
                severity = "critical";
                summary = quotaSummary;
              })
              (rule {
                uid = "fleet-zfs-quota-almost-full";
                title = "ZFS quota almost full";
                # Same no-flip pattern as the disk rules: no upper bound,
                # both held 30 min.
                expr = quotaUsage;
                op = "gte";
                threshold = 0.8;
                for = "15m";
                keepFiringFor = "30m";
                severity = "warning";
                summary = quotaSummary;
              })
              (rule {
                uid = "fleet-zfs-quota-full";
                title = "ZFS quota full";
                expr = quotaUsage;
                op = "gte";
                threshold = 0.95;
                for = "5m";
                keepFiringFor = "30m";
                severity = "critical";
                summary = quotaSummary;
              })
              # web_search's SearXNG on som (./searxng-canary): a canary
              # search every 10 min, metrics through Alloy. One rule for
              # "search is degraded", whichever part trips (the `tripped`
              # label says which); an hour (6 runs, ~6 different queries)
              # rides out single engines' 429 suspensions and restarts.
              # Each part's value is > 0.
              (rule {
                uid = "searxng-degraded";
                title = "SearXNG degraded";
                expr = lib.concatStringsSep " or " [
                  ''label_replace((searxng_canary_relevant_queries < 1) + 1, "tripped", "the canary query found no relevant result in the top 5", "", "")''
                  ''label_replace((searxng_canary_engines_relevant < 2) + 1, "tripped", "fewer than 2 engines answered on topic (searxng_canary_engine_unresponsive says which failed)", "", "")''
                  ''label_replace(searxng_canary_engines_junk >= 1, "tripped", "an engine answers with off-topic results (searxng_canary_engine_junk says which)", "", "")''
                  ''label_replace(time() - searxng_canary_last_run_timestamp_seconds > 1800, "tripped", "the canary has not run for over 30 min", "", "")''
                ];
                for = "1h";
                severity = "warning";
                summary = "SearXNG on {{ .Labels.instance }} degraded for an hour: {{ .Labels.tripped }}";
              })
              # Every LAN client's name resolution goes through it, so a
              # dead one is urgent; 5 min rides out the router's own
              # dnsproxy restart (home-networks/dns-guard.sh, ~2-3 min).
              (rule {
                uid = "lan-dns-down";
                title = "LAN DNS down";
                # Every series present (keepFiringFor): 1 = failed, 0 = ok;
                # a probe file older than 10 min counts as failed (Alloy
                # keeps scraping a stale file). bam silent: fleet-host-down.
                expr = lib.concatStringsSep " or " [
                  "1 - lan_dns_probe_success"
                  ''label_replace(clamp_max(floor((time() - lan_dns_probe_last_run_timestamp_seconds) / 600), 1), "server", "(probe not run for 10 min)", "", "")''
                ];
                for = "5m";
                keepFiringFor = "15m";
                severity = "critical";
                summary = "DNS server {{ .Labels.server }} probed from {{ .Labels.instance }} does not answer: LAN clients cannot resolve names (home router: logread -e dns-guard -e dnsproxy on cm-beryl)";
              })
              # The Voice PE blinks red when it has no bridge connection
              # (2026-12-19: a new DHCP lease outside the listener's
              # allowlist). Present on the LAN (answers ping, found by MAC)
              # but not connected to voice-sophon-device for 10 min; or the
              # probe stale. Unplugged = not present = no alert.
              (rule {
                uid = "voice-pe-not-connected";
                title = "Voice PE not connected to its bridge";
                expr = lib.concatStringsSep " or " [
                  ''label_replace(voice_pe_lan_present * (1 - voice_pe_bridge_connected), "why", "on the LAN but no connection to voice-sophon-device", "", "")''
                  ''label_replace(clamp_max(floor((time() - voice_pe_probe_last_run_timestamp_seconds) / 600), 1), "why", "probe not run for 10 min", "", "")''
                ];
                for = "10m";
                severity = "critical";
                summary = "Voice PE ({{ .Labels.instance }}): {{ .Labels.why }}; its LED blinks red. Check its address against hyper.voiceSophon.deviceListener.allowedSources (DHCP reservation `voice-pe` in home-networks/sites.nix, `nix run .#home-dhcp-apply -- --dry-run`) and journalctl -u voice-sophon-device";
              })
              # Dave's Agave (docs/agave.md, "Two deployers") must follow
              # GitHub's main: its working copy stopped for two days unseen
              # (2026-12-18). Its probe on som
              # (./spaces/agave-fleet-sync-metrics.sh): main has a commit
              # the working copy lacked for over an hour, the force-push
              # gate closed for over an hour (a conflict waits on the
              # agent), or the probe not run for 30 min.
              (rule {
                uid = "agave-fleet-sync-stale";
                title = "Agave sync stale";
                expr = lib.concatStringsSep " or " [
                  ''label_replace(agave_fleet_sync_lag_seconds > 3600, "why", "its working copy lacks a commit of GitHub's main for over an hour (agave_fleet_sync_missing_commits says how many)", "", "")''
                  ''label_replace(agave_fleet_gate_closed * agave_fleet_gate_closed_seconds > 3600, "why", "its force-push gate is closed for over an hour (a conflict waits: ~/.cache/agave-fleet-gate/note)", "", "")''
                  ''label_replace(time() - agave_fleet_sync_probe_last_run_timestamp_seconds > 1800, "why", "the probe has not run for 30 min (journalctl -u agave-fleet-sync-metrics)", "", "")''
                  # its file is under /run: after som's reboot a failing
                  # probe leaves no series at all
                  ''label_replace(label_replace(absent_over_time(agave_fleet_sync_probe_last_run_timestamp_seconds[45m]), "instance", "som", "", ""), "why", "the probe has reported nothing for 45 min (journalctl -u agave-fleet-sync-metrics on som)", "", "")''
                ];
                # a working turn holds the sync by design (a long deploy):
                # 15 min more before it pages
                for = "15m";
                severity = "critical";
                summary = "Agave (agave-fleet on {{ .Labels.instance }}) does not follow GitHub's main: {{ .Labels.why }}. Its sync: journalctl -M agave-fleet -t sudo | grep remote-sync; docs/agave.md, \"Two deployers\"";
              })
              # Every self-hosted Agave instance (./spaces/agave), asked for
              # its sign-in page from its host; one that awaits its import
              # is off on purpose.
              (rule {
                uid = "agave-instance-down";
                title = "Agave instance down";
                expr = lib.concatStringsSep " or " [
                  ''label_replace(agave_instance_imported * (1 - agave_instance_up) > 0, "why", "it does not answer on its name", "", "")''
                  ''label_replace(time() - agave_instance_probe_last_run_timestamp_seconds > 1200, "why", "the probe has not run for 20 min (journalctl -u agave-instances-metrics)", "", "")''
                  ''label_replace(label_replace(absent_over_time(agave_instance_probe_last_run_timestamp_seconds[45m]), "instance", "som", "", ""), "why", "the probe has reported nothing for 45 min (journalctl -u agave-instances-metrics on som)", "", "")''
                ];
                for = "10m";
                severity = "critical";
                summary = "Agave instance {{ .Labels.agave }} on {{ .Labels.instance }}: {{ .Labels.why }}. journalctl -M {{ .Labels.agave }} -u agave; docs/agave.md";
              })
              # Films nobody plays are removed daily on som; in doubt the
              # run removes nothing and says so here. A run that does not
              # happen: recurring-task-stale.
              (rule {
                uid = "webtor-vault-gc";
                title = "Webtor vault cleaner";
                expr = lib.concatStringsSep " or " [
                  ''label_replace(webtor_vault_gc_ok == bool 0, "why", "its last run stopped, or a film opened again could not be kept (journalctl -u webtor-vault-gc -u webtor-vault-gc-track)", "", "") == 1''
                  ''label_replace(time() - webtor_vault_gc_track_last_success_timestamp_seconds > 7200, "why", "what is played has not been recorded for 2 h (journalctl -u webtor-vault-gc-track)", "", "")''
                  ''label_replace(label_replace(absent_over_time(webtor_vault_gc_track_last_success_timestamp_seconds[3h]), "instance", "som", "", ""), "why", "it has reported nothing for 3 h (journalctl -u webtor-vault-gc-track)", "", "")''
                ];
                for = "15m";
                severity = "warning";
                summary = "Webtor's vault cleaner on {{ .Labels.instance }}: {{ .Labels.why }}. docs/webtor-vault-storage.md, \"Films nobody watches\"";
              })
              (rule {
                uid = "recurring-task-stale";
                title = "Recurring task stale";
                expr = recurring.stale;
                for = "15m";
                severity = "warning";
                summary = "Recurring task {{ .Labels.task }} ({{ .Labels.instance }}): {{ .Labels.why }}";
              })
              # The hourly kernel check (./infra-space/patch-watch.nix). It
              # starts its own repair runs; these fire when those did not
              # get it done in time, or when nothing checks any more.
              (rule {
                uid = "patch-overdue";
                title = "Host not patched in time";
                expr = patchWatch.overdue;
                for = "5m";
                severity = "critical";
                summary = "{{ .Labels.host }} (running {{ .Labels.running }}): {{ .Labels.bug }} is still open and the automatic runs did not fix it. What blocks it: {{ .Labels.blocked }}. In infra-space: patch-watch status, ~/patch-alarm/*.log";
              })
              (rule {
                uid = "patch-open";
                title = "Host not patched yet";
                expr = patchWatch.open;
                for = "3h";
                severity = "warning";
                summary = "{{ .Labels.host }} (running {{ .Labels.running }}): {{ .Labels.bug }}, {{ .Labels.severity }}, being fixed by the automatic runs (mitigated: {{ .Labels.mitigated }})";
              })
              (rule {
                uid = "patch-host-unseen";
                title = "Kernel unknown for a week";
                expr = patchWatch.unseen;
                for = "1h";
                severity = "warning";
                summary = "{{ .Labels.host }} has not been reachable for a week: whether its kernel is patched is unknown";
              })
              (rule {
                uid = "patch-watch-blind";
                title = "Kernel check is dead";
                expr = patchWatch.blind;
                # after a deploy that brings it, or a reboot, the first
                # check has come long before
                for = "30m";
                severity = "critical";
                summary = "nothing has checked our hosts' kernels for over 2 h (infra-space on {{ .Labels.instance }}): journalctl -M infra-space -u patch-watch; journalctl -u patch-watch-metrics";
              })
              # Dave: sessions, subagents and jobs continue by themselves
              # after any restart; one that did not is a bug to fix now
              # (the exporter also files a decision-registry work item).
              (rule {
                uid = "hermes-resume-missed";
                title = "Hermes work not resumed after a restart";
                expr = recurring.resumeMissed;
                # the recent count stays > 0 for 24 h; the hold bridges a run that could not read the agent
                for = "1m";
                keepFiringFor = "30m";
                severity = "critical";
                summary = "{{ .Labels.agent }} (profile {{ .Labels.profile }}): {{ with .Values.A }}{{ .Value }}{{ end }} interrupted {{ .Labels.kind }}(s) not resumed after a restart in 24 h. Forensics: skill hermes-restart-forensics; <home>/logs/resume-misses.jsonl on {{ .Labels.instance }}";
              })
              (rule {
                uid = "hermes-resume-blind";
                title = "Hermes resume monitor cannot read an agent";
                expr = recurring.resumeBlind;
                # one failed read (a locked db, the guest restarting) is no news
                for = "20m";
                severity = "warning";
                summary = "recurring-tasks-metrics on {{ .Labels.instance }} could not read {{ .Labels.agent }}'s resume state for 20 min: a missed resume would go unseen. journalctl -u recurring-tasks-metrics";
              })
              # The same for Dave's afk sessions in the spaces' herdr panes
              # (./herdr-omp-resume): a session herdr still shows that runs
              # no omp process 10 min after
              # herdr's server came back, or herdr's server did not come
              # back (herdr-resume failed). Not: sessions whose file or
              # directory is gone (afk_resume_unrecoverable, no alert), a
              # server Dave stopped (herdr-resume ended cleanly), guests
              # that are not running (not checked).
              (rule {
                uid = "afk-resume-missed";
                title = "afk session not resumed after a restart";
                expr = recurring.afkResumeMissed;
                # a session Dave closes by hand while herdr keeps its pane is gone at the next save
                for = "15m";
                severity = "warning";
                summary = "{{ .Labels.user }} in {{ .Labels.machine }} on {{ .Labels.instance }}: {{ with .Values.A }}{{ .Value }}{{ end }} afk session(s) in herdr panes not running again after a restart. omp-resume check / ~/.local/state/omp-resume/log.jsonl as the user; herdr-resume.service (user)";
              })
              (rule {
                uid = "afk-resume-blind";
                title = "afk resume check cannot read a space";
                expr = recurring.afkResumeBlind;
                for = "30m";
                severity = "warning";
                summary = "recurring-tasks-metrics on {{ .Labels.instance }} could not run omp-resume check for {{ .Labels.user }} in {{ .Labels.machine }} for 30 min. journalctl -u recurring-tasks-metrics";
              })
              (rule {
                uid = "recurring-tasks-exporter-silent";
                title = "Recurring-task exporter silent";
                expr = recurring.exporterSilent recurringHosts;
                for = "5m";
                severity = "critical";
                summary = "{{ .Labels.instance }} has not reported its recurring tasks for over an hour: nothing watches them";
              })
              (rule {
                uid = "teamclaude-upstream-failing";
                title = "TeamClaude cannot reach upstream";
                # 502 = the gateway answered its clients without an upstream
                # response (connect timeouts, resets). A quarter of all
                # requests over 10 min, and at least 20: a single bad stream
                # or a quiet night does not page; the 2026-12-10 hour of
                # ETIMEDOUT (35-90 % 502s, 30-65 per 10 min) does. Fresh
                # exporter values only (5 min timer, see metrics.nix).
                expr = ''
                  (
                    sum by (instance) (teamclaude_requests_recent{instance="${teamclaudeHost}",status="502"}) >= 20
                    and on (instance)
                    sum by (instance) (teamclaude_requests_recent{instance="${teamclaudeHost}",status="502"})
                      / sum by (instance) (teamclaude_requests_recent${teamclaudeSelector}) >= 0.25
                  )
                  and on (instance) (time() - teamclaude_requests_recent_collected_timestamp_seconds${teamclaudeSelector} < 900)
                '';
                for = "10m";
                severity = "critical";
                summary = "TeamClaude on {{ .Labels.instance }} is answering {{ $values.A.Value }} requests per 10 min with 502 (upstream unreachable): agents' turns fail. journalctl -u teamclaude | grep 'Upstream error'; compare with curl to api.anthropic.com as the teamclaude user";
              })
              (rule {
                uid = "teamclaude-oauth-relogin";
                title = "TeamClaude OAuth needs attention";
                # One warning per account even when both signals are present.
                # Keep overdue deadlines actionable, and warn two days ahead
                # so at least one daily digest reaches the operator in time.
                expr = ''
                  max by (instance, account) (
                    (teamclaude_account_oauth_relogin_required${teamclaudeSelector} == 1)
                    or (${teamclaudeExpiry} > 0 and ${teamclaudeExpiry} <= time() + 172800)
                  ) and on (instance) ${teamclaudeOAuthFresh}
                '';
                for = "15m";
                severity = "warning";
                summary = "A TeamClaude account has a refresh deadline within 48h (or overdue), or TeamClaude confirmed credential rejection. Authorized operators: find the exact account in Grafana and check status before re-login: ${teamclaudeRunbook}";
              })
              (rule {
                uid = "teamclaude-oauth-telemetry";
                title = "TeamClaude OAuth monitoring blind";
                # This is missing/broken telemetry, not evidence that any
                # credential expired. NoData on a quiet account rule is OK.
                expr = ''label_replace(vector(1), "instance", "${teamclaudeHost}", "", "") unless on () ${teamclaudeOAuthFresh}'';
                for = "30m";
                severity = "warning";
                summary = "No fresh TeamClaude OAuth status from som; check the exporter, Alloy and local gateway before attempting any re-login: ${teamclaudeRunbook}";
              })
            ]
            ++ map rule diskHealth.rules
            ++ map rule laptopHealth
            ++ map rule postgresCollation
            ++ map rule postgresDumps
            ++ map rule slotBackup
            ++ map rule bitmagnetBanlist;
          }
        ];
      };
    }

    (lib.mkIf cfg.telegram.enable {
      clan.core.vars.generators.grafana-telegram = {
        prompts.bot-token = {
          description = "Telegram bot token for Grafana alerts (from @BotFather)";
          type = "hidden";
          persist = true;
        };
        prompts.chat-id = {
          description = "Telegram chat id Grafana alerts are sent to";
          type = "hidden";
          persist = true;
        };
      };

      systemd.services.grafana.serviceConfig.LoadCredential = [
        "telegram-bot-token:${telegram.bot-token.path}"
        "telegram-chat-id:${telegram.chat-id.path}"
      ];

      services.grafana.provision.alerting = {
        contactPoints.settings = {
          apiVersion = 1;
          contactPoints = [
            {
              orgId = 1;
              name = "telegram";
              receivers = [
                {
                  uid = "telegram";
                  type = "telegram";
                  # Contact point settings are interpolated, unlike rule
                  # queries: $__file reads the credential at provisioning.
                  settings = {
                    bottoken = "$__file{/run/credentials/grafana.service/telegram-bot-token}";
                    chatid = "$__file{/run/credentials/grafana.service/telegram-chat-id}";
                  };
                  # Resolved messages on: only criticals reach this
                  # contact point (warnings are muted, see policies).
                  disableResolveMessage = false;
                }
              ];
            }
          ];
        };

        # Muted all day: warnings reach Telegram only through the 09:00
        # digest (./monitoring-alert-digest). Muted alerts still show as
        # firing in Grafana.
        muteTimings.settings = {
          apiVersion = 1;
          muteTimes = [
            {
              orgId = 1;
              name = "warnings-to-digest";
              time_intervals = [
                {
                  times = [
                    {
                      start_time = "00:00";
                      end_time = "24:00";
                    }
                  ];
                }
              ];
            }
          ];
        };

        # One message per alert and host. Criticals page right away, and
        # once a day while they keep firing. Grafana's DatasourceError /
        # DatasourceNoData alerts carry the failing rule's labels, so they
        # follow its severity: a critical rule's error pages, a warning
        # rule's error is muted here and listed by the digest. Anything
        # else without a severity falls to the root route and pages.
        policies.settings = {
          apiVersion = 1;
          policies = [
            {
              orgId = 1;
              receiver = "telegram";
              group_by = [
                "alertname"
                "instance"
              ];
              group_wait = "30s";
              group_interval = "5m";
              repeat_interval = "24h";
              routes = [
                {
                  receiver = "telegram";
                  object_matchers = [
                    [
                      "severity"
                      "="
                      "warning"
                    ]
                  ];
                  mute_time_intervals = [ "warnings-to-digest" ];
                }
              ];
            }
          ];
        };
      };
    })
  ];
}
