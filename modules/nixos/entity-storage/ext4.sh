# entity-storage-ext4 [--retag | --enforce-only]: the ext4 backend of entity storage
# (./ext4.nix). For every managed user: put the home into its two
# project quotas (home: HOME_ID, the scratch tier: SCRATCH_ID; see
# ./ext4-tag.py, run as the user), then set both limits.
#
# Tagging walks the whole home once, and again only when the user's ids
# or scratch paths change (a stamp under /var/lib/entity-storage-ext4) or
# with --retag; new files land in the right project anyway (inherit flag).
# A limit is never set below what the project already uses: then it is
# the use plus a tenth of the limit (1G at least), logged, and the quota
# metric (the configured limit) shows it over 100 %, which fires the agent
# quota alerts.
#
# Does nothing (exit 0, logged) while the filesystem has no project quota
# feature yet: ./ext4.nix turns it on in the initrd, at the next boot.

fs=$(jq -r .fileSystem "$ENTITY_STORAGE_EXT4_CONFIG")
# --enforce-only: switch enforcement on and stop (at boot: the limits
# are kept in the filesystem, only enforcement needs turning on again).
retag=0 enforce_only=0
case ${1:-} in
  --retag) retag=1 ;;
  --enforce-only) enforce_only=1 ;;
esac

# The initrd switches the quota feature on only when every boot entry
# can still mount the root afterwards: with the feature set, ext4 refuses
# to mount without the quota modules, which initrds older than this
# backend lack. Each entry's system carries a marker when its initrd has
# them (./ext4.nix); the verdict goes to a file on the root filesystem,
# which the initrd reads with debugfs before the root is mounted.
initrd_ready() {
  local entries=${ENTITY_STORAGE_EXT4_ENTRIES:-/boot/loader/entries} e init kernel names='' n=0 bad=0
  for e in "$entries"/*.conf; do
    [ -e "$e" ] || continue
    # An entry whose kernel is gone from the ESP can't boot anyway. NixOS
    # never removes one it didn't write: a hand-made entry of August kept
    # vit's limits off for good.
    # Only when that is certain: one kernel line with a plain path. Any
    # other spelling (backslashes, blanks) counts as an entry that boots.
    kernel=$(awk '$1 ~ /^(linux|efi|uki|uki-url)$/ { n++; k = $0 } END { if (n == 1) print k }' "$e")
    if [[ $kernel =~ ^[[:space:]]*(linux|efi)[[:space:]]+(/?[A-Za-z0-9._+/-]+)$ ]] &&
      [ ! -e "$entries/../../${BASH_REMATCH[2]}" ]; then
      echo "boot entry $(basename "$e"): its kernel is gone, not counted"
      continue
    fi
    n=$((n + 1))
    init=$(awk '$1 == "options" { for (i = 2; i <= NF; i++) if ($i ~ /^init=/) print substr($i, 6) }' "$e")
    [ -n "$init" ] && [ -e "$(dirname "$init")/entity-storage-ext4-quota-initrd" ] || {
      bad=$((bad + 1))
      names+="$(basename "$e")"$'\n'
    }
  done
  # Unified kernel images boot without an entry; nothing tells what is in them.
  for e in "$entries"/../../EFI/Linux/*.[eE][fF][iI]; do
    [ -e "$e" ] || continue
    n=$((n + 1)) bad=$((bad + 1))
    names+="EFI/Linux/$(basename "$e")"$'\n'
  done
  # For the metrics: the entries that keep the limits off.
  printf '%s' "$names" >"$state/blocked"
  if [ "$n" -gt 0 ] && [ "$bad" = 0 ]; then
    [ "$(cat "$state/initrd-ready" 2>/dev/null)" = ready ] || echo ready >"$state/initrd-ready"
  else
    rm -f "$state/initrd-ready"
    echo "boot entries without the quota modules in their initrd: $bad of $n; quotas wait for them to go (the store GC takes nixos-* ones, any other only you): ${names//$'\n'/ }"
  fi
}

[ "$(id -u)" = 0 ] || {
  echo "run as root" >&2
  exit 1
}
mkdir -p "$state"
initrd_ready
dev=$(findmnt -n -o SOURCE --target "$fs")
if ! dumpe2fs -h "$dev" 2>/dev/null | grep -q '^Project quota inode:'; then
  echo "$fs ($dev): no project quota feature yet; the initrd turns it on at a boot once every boot entry can mount it (entity-storage-ext4-ready)"
  exit 0
fi
# Accounting runs from the mount on (the quota feature); limits only once
# enforcement is switched on, here (no mount option: a root that would not
# mount without the feature is not worth the risk). -v tells accounting
# from enforced; -p exits non-zero when on, so only its words count.
enforced() {
  [[ "$(quotaon -Ppv "$fs" 2>&1 || true)" == *"(enforced)"* ]]
}
if ! enforced; then
  quotaon -P "$fs" || true
  enforced || {
    echo "$fs: could not switch project quota enforcement on"
    exit 1
  }
fi
[ "$enforce_only" = 0 ] || exit 0
mkdir -p "$state"

kib() {
  echo $(($(numfmt --from=iec "$1") / 1024))
}

# used_kib ID: the project's current use in KiB.
used_kib() {
  repquota -P -n "$fs" | awk -v id="#$1" '$1 == id { print $3; f = 1 } END { if (!f) print 0 }'
}

# set_limit WHO ID LIMIT KEY: a project over its limit, or within a tenth of
# it when the limit is new (KEY.limit), gets its use plus some room for what
# runs, frozen at the first time seen (KEY.over), until it is a tenth below
# the limit. Who merely fills a limit already in force gets nothing.
set_limit() {
  local who=$1 id=$2 limit=$3 over=$state/$4.over known=$state/$4.limit lim used tenth room new=0
  lim=$(kib "$limit")
  used=$(used_kib "$id")
  tenth=$((lim / 10))
  if [ "$(cat "$known" 2>/dev/null)" != "$limit" ]; then
    new=1
    rm -f "$over"
  fi
  # ext4 lets its own blocks pass a full limit: up to 1 % over is just full.
  if [ "$used" -gt $((lim + lim / 100)) ] ||
    { { [ "$new" = 1 ] || [ -s "$over" ]; } && [ $((used + tenth)) -gt "$lim" ]; }; then
    room=$tenth
    [ "$used" -le "$lim" ] || [ "$room" -ge $((1024 * 1024)) ] || room=$((1024 * 1024))
    [ -s "$over" ] || echo $((used + room)) >"$over"
    [ "$(cat "$over")" -le "$lim" ] || lim=$(cat "$over")
    echo "$who: uses $(numfmt --to=iec $((used * 1024))), limit $limit: held at $(numfmt --to=iec $((lim * 1024))) until it shrinks"
  else
    rm -f "$over"
  fi
  echo "$limit" >"$known"
  setquota -P "$id" 0 "$lim" 0 0 "$fs" || {
    echo "$who: setting the limit failed"
    failed=1
  }
}

failed=0
while IFS=$'\t' read -r user home hid sid hq sq mkscratch rels; do
  read -r -a scratch <<<"$rels"
  if [ ! -d "$home" ] || [ -L "$home" ]; then
    echo "$user: no home at $home, skipped"
    continue
  fi
  stamp=$state/$user
  want="$hid $sid ${scratch[*]}"
  # Owners may reset a file's project id themselves (allowed in the init
  # user namespace): a daily walk puts such files back.
  if [ "$retag" = 1 ] || [ "$(cat "$stamp" 2>/dev/null)" != "$want" ] ||
    [ -z "$(find "$stamp" -mmin -1380 2>/dev/null)" ]; then
    # Setting a project id bumps ctime, the scratch age-out's clock: on a
    # user's first tagging, age their scratch out first, or everything
    # idle there would get another full period.
    if [ ! -e "$stamp" ]; then
      # The age-out deletes nothing in its boot grace; tagging now would
      # reset the clock of everything idle: wait for the next run.
      if [ "$(cut -d. -f1 /proc/uptime)" -lt "${SCRATCH_BOOT_GRACE_SEC:-3600}" ]; then
        echo "$user: first tagging waits for the age-out's boot grace"
        continue
      fi
      mapfile -t dirs < <(jq -r --arg u "$user" '.users[$u].firstAgeOutDirs[]' "$ENTITY_STORAGE_EXT4_CONFIG")
      [ ${#dirs[@]} = 0 ] || scratch-dirs-age-out "${dirs[@]}" || failed=1
    fi
    # The tier's own dir exists from the start (as the user, in their
    # home: whatever they put there is theirs).
    [ "$mkscratch" = false ] || runuser -u "$user" -- mkdir -p -- "$home/scratch" || true
    cd /
    if out=$(setpriv --reuid="$user" --regid="$(id -g "$user")" --init-groups \
      --inh-caps=-all,+sys_resource --ambient-caps=-all,+sys_resource \
      --bounding-set=-all,+sys_resource \
      -- env -i PATH="$PATH" PYTHONNOUSERSITE=1 HOME=/var/empty \
      entity-storage-ext4-tag "$home" "$hid" "$sid" "${scratch[@]}"); then
      echo "$user: tagged $home ($out)"
      printf '%s\n' "$want" >"$stamp"
    else
      echo "$user: tagging failed: $out"
      failed=1
    fi
  fi
  set_limit "$user home" "$hid" "$hq" "$user.home"
  set_limit "$user scratch" "$sid" "$sq" "$user.scratch"
done < <(jq -r '.users | to_entries[] | [.key, .value.home, .value.homeId, .value.scratchId,
  .value.homeQuota, .value.scratchQuota, .value.makeScratch, (.value.scratchPaths | join(" "))] | @tsv' "$ENTITY_STORAGE_EXT4_CONFIG")
exit "$failed"
