# per-user-tmp-storage: $DATASET (snapshots off) on /var/tmp, and each user's
# limit there ($QUOTA, empty: none). "$@" = the polyinstantiated users.
#
# Mounted only while booting, before anything can use /var/tmp. Mounted over
# a running system's, services that have an instance bound would keep the
# old one while the same user's new sessions get the new one. So a switch
# creates the dataset and sets the limits, and the next boot mounts it. What
# was in the old /var/tmp is then hidden under the mount: ./move-in.sh.
#
# If this fails, /var/tmp stays where it was and the failed unit alerts.

# "Booting" = this script's first run since the machine started, before
# sysinit.target. The state alone is not enough: after a visit to
# emergency.target it is inactive again, with old sessions still alive.
# A soft-reboot keeps /run: it doesn't mount, only a real one does.
marker=/run/per-user-tmp-storage.ran
first=1
[ ! -e "$marker" ] || first=0
touch "$marker"

parent=${DATASET%/*}
exists() { zfs list -H -o name "$1" >/dev/null 2>&1; }

if ! exists "$DATASET"; then
  exists "$parent" ||
    zfs create -o canmount=off -o mountpoint=none -o com.sun:auto-snapshot=false "$parent"
  # legacy: nothing but this script mounts it
  zfs create -o mountpoint=legacy -o com.sun:auto-snapshot=false \
    -o devices=off -o setuid=off "$DATASET"
  echo "created $DATASET"
fi

if [ "$(findmnt -n -o SOURCE --mountpoint /var/tmp | tail -n 1)" = "$DATASET" ]; then
  echo "$DATASET is on /var/tmp"
else
  state=$(systemctl show -P ActiveState sysinit.target)
  case $first-$state in
    1-inactive)
      mkdir -p /var/tmp
      mount -t zfs "$DATASET" /var/tmp
      chmod 1777 /var/tmp
      echo "mounted $DATASET on /var/tmp"
      ;;
    ?-active) echo "$DATASET goes onto /var/tmp at the next boot" ;;
    # Never mount on a guess (see above).
    *)
      echo "sysinit.target is '$state', first run: $first; not mounting before the next boot" >&2
      exit 1
      ;;
  esac
fi

# Over the limit already: only that user's writes to /var/tmp stop.
[ $# -gt 0 ] || exit 0
want=0
[ -z "$QUOTA" ] || want=$(numfmt --from=iec "$QUOTA")
props=$(printf ',userquota@%s' "$@")
limits=$(zfs get -Hp -o property,value "${props#,}" "$DATASET")
while IFS=$'\t' read -r prop have; do
  case $have in - | none) have=0 ;; esac
  [ "$have" != "$want" ] || continue
  zfs set "$prop=${QUOTA:-none}" "$DATASET"
  echo "${prop#userquota@}: limit ${QUOTA:-none}"
done <<<"$limits"
