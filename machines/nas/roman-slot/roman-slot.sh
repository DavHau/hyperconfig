# roman-slot: moves Roman's home and logins from his nas account into his
# container slot (./default.nix, docs/roman-nas-slot.md). Root on nas.
#
#   roman-slot status     what exists, sizes, the slot's state
#   roman-slot preseed    create the slot's root dataset (if missing), copy
#                         his home into it (rsync, repeatable, runs while
#                         everything is live) and seed the slot's system
#                         and /etc/nixos; changes nothing Roman uses
#   roman-slot cutover    (after the live=true generation is booted) stop
#                         his file browser, final rsync, start the slot,
#                         check it; the old home stays untouched as the
#                         rollback copy
#   roman-slot back       copy what changed in the slot's home back to the
#                         old one (rsync); then boot the live=false
#                         generation (docs: rollback)
#
# The variables above (ROOT_DATASET ...) come from the Nix wrapper.

log() { printf '%s roman-slot: %s\n' "$(date +%T)" "$*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

SLOT_HOME="$ROOT$HOME_IN_SLOT"
RSYNC=(rsync -aHAXS --numeric-ids --delete --info=stats1)
# The final sync is done: container@roman starts only once this exists.
MARKER=/var/lib/roman-slot/cutover-done

mounted_ok() { # path dataset
  [ "$(findmnt -rn -o SOURCE,FSTYPE --mountpoint "$1" | tail -n1)" = "$2 zfs" ]
}

need_root_mounted() {
  mounted_ok /pool11/enc/data pool11/enc/data || die "/pool11/enc/data is not mounted (automount)"
  mounted_ok "$ROOT" "$ROOT_DATASET" || die "$ROOT is not mounted from $ROOT_DATASET"
}

ensure_dataset() {
  if ! zfs list -H -o name "$ROOT_DATASET" >/dev/null 2>&1; then
    zfs list -H -o name pool11/enc/slots >/dev/null 2>&1 ||
      zfs create -o canmount=off -o mountpoint=none pool11/enc/slots
    # setuid stays on: the slot's own sudo needs it. With idmapped
    # ownership a slot's setuid-root file IS setuid-root on disk, so the
    # mountpoint's parent is root's only (0700), and nothing below the
    # slot's root may ever be served to a host user.
    install -d -m 0700 /var/lib/nixos-containers
    zfs create -o mountpoint="$ROOT" -o refquota=2T -o com.sun:auto-snapshot=true "$ROOT_DATASET"
    log "created $ROOT_DATASET at $ROOT"
  fi
  if ! mounted_ok "$ROOT" "$ROOT_DATASET"; then
    zfs mount "$ROOT_DATASET"
  fi
  chmod 0700 /var/lib/nixos-containers
  need_root_mounted
}

# The slot's root controls everything below $ROOT: host root must never
# follow a link it planted. Checked top-down with the slot stopped (or
# never started), so nothing can swap a component after its check.
no_links() { # path below $ROOT, e.g. /home/roman
  local p=$ROOT c parts
  IFS=/ read -ra parts <<<"${1#/}"
  for c in "${parts[@]}"; do
    p=$p/$c
    if [ -L "$p" ]; then
      die "$p is a symlink in the slot; refusing to follow it as host root"
    fi
  done
}

slot_stopped() {
  if systemctl is-active --quiet container@roman.service; then
    die "container@roman is running; stop it first (systemctl stop container@roman)"
  fi
}

# Never read a tree its owner can change as root (a swapped-in link would
# make root copy host files into the slot): copy from a snapshot of
# pool11/enc/data, which nothing can change. Also consistent.
SNAP=""
drop_snap() {
  if [ -n "$SNAP" ]; then zfs destroy "pool11/enc/data@$SNAP" || log "WARNING: could not destroy pool11/enc/data@$SNAP; destroy it by hand"; fi
}
trap drop_snap EXIT

copy_home() {
  slot_stopped
  no_links "$HOME_IN_SLOT"
  install -d -m 0700 -o 1002 -g 100 "$SLOT_HOME"
  SNAP="roman-slot-$(date +%s)"
  zfs snapshot "pool11/enc/data@$SNAP"
  local src="/pool11/enc/data/.zfs/snapshot/$SNAP/${OLD_HOME#/pool11/enc/data/}"
  [ -d "$src" ] || die "no $src in the snapshot"
  # Same uid/gid inside the slot (roman 1002, users 100): on disk the ids
  # stay as they are (the slot's root tree is idmapped).
  "${RSYNC[@]}" "$src/" "$SLOT_HOME/"
  drop_snap
  SNAP=""
}

seed_system() {
  # The slot's first system and its source in /etc/nixos (Roman's from
  # then on). Never overwrites a system the slot already has.
  slot_stopped
  no_links /etc/nixos
  local prof=/nix/var/nix/profiles/per-container/roman
  install -d -m 0755 "$prof"
  if [ ! -e "$prof/system" ]; then
    nix-env -p "$prof/system" --set "$GUEST_SYSTEM"
    log "seeded the slot's system: $GUEST_SYSTEM"
  fi
  # Only into a fresh directory of our own, renamed into place: never
  # through anything the slot may have left there.
  if [ ! -e "$ROOT/etc/nixos" ] && [ ! -L "$ROOT/etc/nixos" ]; then
    install -d -m 0755 "$ROOT/etc"
    local tmp
    tmp=$(mktemp -d "$ROOT/etc/.nixos.XXXXXX")
    cp -r --no-preserve=mode "$GUEST_SRC"/. "$tmp/"
    chmod 0755 "$tmp"
    mv -T "$tmp" "$ROOT/etc/nixos"
    log "seeded /etc/nixos in the slot"
  fi
}

status() {
  zfs list -o name,used,refer,refquota,mountpoint "$ROOT_DATASET" 2>/dev/null || echo "no $ROOT_DATASET yet"
  du -sxh --apparent-size "$OLD_HOME" 2>/dev/null | sed 's/^/old home: /' || true
  # No du below $ROOT: the slot may run and swap a path component for a
  # link; the dataset's own numbers (refer above) cover it.
  systemctl is-active container@roman.service 2>/dev/null | sed 's/^/container@roman: /' || true
  echo "this generation: live=$LIVE"
}

preseed() {
  [ "$(id -u)" = 0 ] || die "run as root"
  ensure_dataset
  local t0=$SECONDS
  copy_home
  seed_system
  log "preseed done in $((SECONDS - t0)) s; repeat it right before the cutover to keep the final delta small"
}

cutover() {
  [ "$LIVE" = true ] || die "this generation is not the live one (boot the cutover commit's generation first)"
  need_root_mounted
  local t0=$SECONDS
  systemctl stop container@roman.service || true
  # Roman's last sessions on nas (none should exist: DenyUsers)
  pkill -u roman || true
  copy_home
  seed_system
  install -d -m 0700 "${MARKER%/*}"
  touch "$MARKER"
  systemctl start container@roman.service
  timeout 120 bash -c 'until systemd-run -M roman --quiet --wait --collect /run/current-system/sw/bin/systemctl is-active --quiet sshd.service sshd.socket 2>/dev/null; do sleep 1; done' ||
    log "WARNING: the slot's sshd did not come up within 120 s"
  log "cutover done in $((SECONDS - t0)) s; verify per docs/roman-nas-slot.md"
}

# No process of Roman's may run on the host while root writes into his
# old home (a lingering user@1002 could swap a directory for a link
# mid-rsync); his account has linger off and no login (./default.nix).
no_host_procs() {
  pkill -KILL -u 1002 || true
  if ! timeout 10 bash -c 'while pgrep -u 1002 >/dev/null; do sleep 1; done'; then
    die "processes of uid 1002 still run on the host: $(pgrep -u 1002 | tr '\n' ' ')"
  fi
}

back() {
  need_root_mounted
  systemctl stop container@roman.service || true
  rm -f "$MARKER"
  slot_stopped
  no_host_procs
  no_links "$HOME_IN_SLOT"
  [ -n "$(ls -A "$SLOT_HOME")" ] || die "$SLOT_HOME is empty; not wiping the old home with it"
  # The old home as it was, in case this copy is wrong.
  zfs snapshot "pool11/enc/data@roman-slot-back-$(date +%s)"
  # Whatever the slot made becomes Roman's plain files again: owned by
  # him, no setuid/setgid (a slot root's setuid file is setuid-root on
  # disk), no xattrs or ACLs (file capabilities), no devices or specials.
  rsync -rlptHS --numeric-ids --delete --info=stats1 --no-devices --no-specials \
    --chown=1002:100 --chmod=ug-s "$SLOT_HOME/" "$OLD_HOME/"
  chown 1002:100 "$OLD_HOME"
  if find "$OLD_HOME" -xdev -perm /6000 -print -quit | grep -q .; then
    die "setuid/setgid files left in $OLD_HOME"
  fi
  log "his home is back at $OLD_HOME; now boot the generation before the cutover (docs: rollback)"
}

case "${1-}" in
  status) status ;;
  preseed) preseed ;;
  cutover) cutover ;;
  back) back ;;
  *)
    echo "usage: roman-slot status|preseed|cutover|back" >&2
    exit 2
    ;;
esac
