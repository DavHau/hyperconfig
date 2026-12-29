# entity-storage-ext4-metrics: the ext4 backend's quotas (./ext4.nix) as
# the same series the ZFS hosts write (../monitoring-zfs-pools.nix), so
# the fleet's agent quota alerts (../monitoring-alerts.nix: dataset
# .../home/<u> and .../scratch/<u>) cover both: dataset="ext4:<fs>/home/<u>",
# kind="quota", limit = the configured one (not the higher one a project
# over its limit gets), used = the project's use.
fs=$(jq -r .fileSystem "$ENTITY_STORAGE_EXT4_CONFIG")
echo "# TYPE zfs_dataset_quota_bytes gauge"
echo "# TYPE zfs_dataset_quota_used_bytes gauge"
# Whether the limits hold, and how many boot entries keep them off (listed
# by ./ext4.sh): "Storage limits not active" (../monitoring-alerts.nix).
quota=$(quotaon -Ppv "$fs" 2>&1 || true)
active=0 blocked=0
[[ $quota != *"(enforced)"* ]] || active=1
[ ! -s "$state/blocked" ] || blocked=$(wc -l <"$state/blocked")
echo "# TYPE entity_storage_limits_active gauge"
echo "entity_storage_limits_active $active"
echo "# TYPE entity_storage_limits_blocked gauge"
echo "entity_storage_limits_blocked $blocked"
[[ $quota == *" is on"* ]] || exit 0
declare -A used
while read -r id _ kb _; do
  used[${id#\#}]=$((kb * 1024))
done < <(repquota -P -n "$fs" | awk '$1 ~ /^#[0-9]+$/')
while IFS=$'\t' read -r user hid sid hq sq; do
  for t in "home $hid $hq" "scratch $sid $sq"; do
    read -r kind id limit <<<"$t"
    label="dataset=\"ext4:${fs%/}/$kind/$user\",kind=\"quota\""
    echo "zfs_dataset_quota_bytes{$label} $(numfmt --from=iec "$limit")"
    echo "zfs_dataset_quota_used_bytes{$label} ${used[$id]:-0}"
  done
done < <(jq -r '.users | to_entries[] | [.key, .value.homeId, .value.scratchId,
  .value.homeQuota, .value.scratchQuota] | @tsv' "$ENTITY_STORAGE_EXT4_CONFIG")
