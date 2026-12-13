#!/usr/bin/env bash
# GrapheneOS CLI install for a Pixel, run as root on the laptop the phone is
# plugged into. Follows https://grapheneos.org/install/cli step by step:
# platform-tools (fastboot >= 35.0.1), fwupd stopped, bootloader unlock,
# allowed_signers + factory image verified with ssh-keygen -Y verify, flash-all,
# bootloader lock. Every phase stops on the first error and can be rerun.
#
# usage: gos-install.sh <phase> [args]
#   tools       platform-tools present, adb server up, `adb devices` (no phone needed)
#   prepare     download + verify + extract the current stable factory image (no phone)
#   to-fastboot stock Android with USB debugging authorized -> `adb reboot bootloader`
#   check       phone in fastboot: product, unlock ability, lock state, slot
#   unlock      `fastboot flashing unlock`, waits for the on-phone confirmation
#   flash       flash-all.sh of the prepared release (phone unlocked, in fastboot)
#   lock        `fastboot flashing lock`, waits for the on-phone confirmation
#   boot        `fastboot reboot` into GrapheneOS (same as pressing Start); refuses
#               unless locked, `boot --unlocked` boots an unlocked phone anyway
#   status      what is staged, units, devices
#   cleanup     stop the adb server unit, restart fwupd if we stopped it
#   start <phase> / wait <phase> [secs]   run a long phase detached / follow it
set -euo pipefail
SELF=$(readlink -f "$0")
# shellcheck source=gos-common.sh
. "$(dirname "$SELF")/gos-common.sh"

# Pinned from https://grapheneos.org/install/cli ("previous allowed_signers
# content", published on Mastodon/Bluesky/X since Feb 2024).
GOS_SIGNERS_PIN='contact@grapheneos.org ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIUg/m5CoP83b0rfSCzYSVA4cw4ir49io5GPoxbgxdJE'
# The expected success line for the factory images (same page).
GOS_IMG_KEY='ECDSA key SHA256:76bgcCAUVFSZK6VuQm/f1VyzoXGATL7R9ib+b8RIzDc'
# Verified boot key hash the phone shows on its yellow boot screen (Pixel 10a)
GOS_AVB_HASH=d8f879d10419eddc9fcda6280718be763f6bf12299e1f72df3ea8ad8a8eb7f80
REL=https://releases.grapheneos.org

current_release() { cat "$GOS_DIR/RELEASE" 2>/dev/null || true; }

phase_tools() {
  say "platform-tools from the laptop's nixpkgs"
  ensure_platform_tools
  "$ADB" version | head -n2
  "$FASTBOOT" --version | head -n1
  ok "fastboot >= $GOS_MIN_PT"
  adb_server_up
  ok "adb server running in unit $GOS_ADB_UNIT"
  echo "adb devices:"; "$ADB" devices | tail -n +2 | grep . | sed 's/^/    /' || true
  echo "fastboot devices:"; "$FASTBOOT" devices | sed 's/^/    /'
}

phase_prepare() {
  ensure_ssh_keygen; ensure_bsdtar
  local avail
  avail=$(df -B1G --output=avail "$GOS_DIR" | tail -n1 | tr -d ' ')
  [ "$avail" -ge 12 ] || die "only ${avail}G free under $GOS_DIR (need ~12G: zip + extracted)"
  cd "$GOS_DIR"

  say "current stable release for $GOS_DEVICE"
  local meta ver
  meta=$(curl -fsS "$REL/$GOS_DEVICE-stable") || die "fetch $REL/$GOS_DEVICE-stable"
  ver=$(echo "$meta" | awk '{print $1}')
  [ "$(echo "$meta" | awk '{print $3, $4}')" = "$GOS_DEVICE stable" ] || die "unexpected metadata: $meta"
  [[ "$ver" =~ ^[0-9]{10}$ ]] || die "unexpected version: $ver"
  ok "stable = $ver"

  say "allowed_signers, verified against the pinned ed25519 key"
  curl -fsS -o allowed_signers https://grapheneos.org/allowed_signers
  curl -fsS -o allowed_signers.ed25519.sig https://grapheneos.org/allowed_signers.ed25519.sig
  echo "$GOS_SIGNERS_PIN" > allowed_signers.ed25519
  "$SSH_KEYGEN" -Y verify -f allowed_signers.ed25519 -I contact@grapheneos.org \
    -n "allowed signers" -s allowed_signers.ed25519.sig < allowed_signers \
    || die "allowed_signers signature"

  local zip=$GOS_DEVICE-install-$ver.zip size
  size=$(curl -fsSI "$REL/$zip" | tr -d '\r' | sed -n 's/^[Cc]ontent-[Ll]ength: *//p' | tail -n1)
  if [ -n "$size" ] && [ -f "$zip" ] && [ "$(stat -c %s "$zip")" = "$size" ]; then
    ok "$zip already complete ($size bytes), verifying again"
  else
    say "download $zip (~2.4 GB, resumable)"
    curl -fsS --retry 5 -C - -o "$zip" "$REL/$zip" || die "download $zip"
  fi
  curl -fsS -o "$zip.sig" "$REL/$zip.sig" || die "download $zip.sig"

  say "verify $zip"
  local out
  out=$("$SSH_KEYGEN" -Y verify -f allowed_signers -I contact@grapheneos.org \
    -n "factory images" -s "$zip.sig" < "$zip" 2>&1) || { echo "$out"; die "factory image signature"; }
  echo "    $out"
  case "$out" in *"Good \"factory images\" signature for contact@grapheneos.org with $GOS_IMG_KEY"*) ;;
    *) die "signature by an unexpected key" ;; esac
  sha256sum "$zip" > "$zip.sha256"

  local dir=$GOS_DEVICE-install-$ver
  if [ -f "$dir/flash-all.sh" ] && [ "$(current_release)" = "$ver" ]; then
    ok "ready: $GOS_DIR/$dir (release $ver, signature good, already extracted)"; return 0
  fi
  say "extract"
  rm -rf "$dir" "$dir.partial"; mkdir "$dir.partial"
  "$BSDTAR" xf "$zip" -C "$dir.partial"
  [ -f "$dir.partial/$dir/flash-all.sh" ] || die "no $dir/flash-all.sh in the zip"
  mv "$dir.partial/$dir" "$dir"; rmdir "$dir.partial"
  echo "$ver" > RELEASE
  ok "ready: $GOS_DIR/$dir (release $ver, signature good)"
}

phase_to_fastboot() {
  ensure_platform_tools
  if [ "$(fb_count)" -ge 1 ]; then ok "already in fastboot"; return 0; fi
  wait_adb_authorized "${1:-180}"
  say "adb reboot bootloader"
  "$ADB" reboot bootloader
  timeout 120 bash -c "until [ \"\$('$FASTBOOT' devices | grep -c .)\" -ge 1 ]; do sleep 1; done" \
    || die "phone did not show up in fastboot within 120s"
  ok "phone in fastboot mode"
}

phase_check() {
  need_one_fastboot
  say "fastboot state"
  local unlocked ability slot
  unlocked=$(fb_var unlocked); slot=$(fb_var current-slot)
  ability=$({ timeout 15 "$FASTBOOT" flashing get_unlock_ability 2>&1 || true; } | sed -n 's/.*get_unlock_ability: *\([0-9]\).*/\1/p' | head -n1)
  echo "    product=$(fb_var product) unlocked=$unlocked slot=$slot unlock_ability=${ability:-?}"
  echo "    bootloader=$(fb_var version-bootloader) baseband=$(fb_var version-baseband)"
  if [ "$unlocked" = no ] && [ "${ability:-0}" != 1 ]; then
    die "OEM unlocking is OFF: boot stock Android, connect to Wi-Fi/internet, Settings > System > Developer options > OEM unlocking ON, then back to fastboot"
  fi
  ok "check passed"
}

phase_unlock() {
  need_one_fastboot
  [ "$(fb_var unlocked)" = yes ] && { ok "already unlocked"; return 0; }
  say "fastboot flashing unlock: CONFIRM ON THE PHONE (volume key -> 'Unlock the bootloader', power key)"
  timeout 300 "$FASTBOOT" flashing unlock || warn "fastboot flashing unlock returned non-zero, polling state"
  local t=0
  until [ "$(fb_var unlocked 2>/dev/null)" = yes ]; do
    [ "$t" -ge 300 ] && die "not unlocked after 300s (declined on the phone? rerun: unlock)"
    sleep 1; t=$((t + 1))
  done
  ok "bootloader unlocked (data wiped)"
}

phase_flash() {
  local ver; ver=$(current_release)
  [ -n "$ver" ] || die "nothing prepared (run: prepare)"
  local dir=$GOS_DIR/$GOS_DEVICE-install-$ver
  [ -f "$dir/flash-all.sh" ] || die "missing $dir/flash-all.sh (run: prepare)"
  need_one_fastboot
  [ "$(fb_var unlocked)" = yes ] || die "bootloader is locked (run: unlock)"
  local serial; serial=$(fb_var serialno)
  [ -n "$serial" ] || die "fastboot reports no serialno (needed to tie lock to this phone)"
  say "flash-all.sh of $ver: DO NOT TOUCH THE PHONE until this finishes"
  mkdir -p "$dir/tmp"
  ( cd "$dir" && TMPDIR="$dir/tmp" bash flash-all.sh ) || die "flash-all.sh (see output above; rerun flash)"
  # flash-all.sh ends in the bootloader
  timeout 120 bash -c "until [ \"\$('$FASTBOOT' getvar product 2>&1 | sed -n 's/^product: *//p')\" = '$GOS_DEVICE' ]; do sleep 1; done" \
    || die "phone not back in fastboot after flashing"
  # release + this phone's serial: lock refuses a different phone
  echo "$ver $serial" > "$GOS_DIR/FLASHED"
  ok "flashed GrapheneOS $ver; next: lock"
}

phase_lock() {
  need_one_fastboot
  local fver fserial serial
  read -r fver fserial 2>/dev/null < "$GOS_DIR/FLASHED" || true
  [ -n "${fver:-}" ] && [ "$fver" = "$(current_release)" ] || die "no successful flash recorded (run: flash); locking stock firmware would be pointless"
  serial=$(fb_var serialno)
  [ -n "${fserial:-}" ] && [ "$serial" = "$fserial" ] || die "phone serial '$serial' is not the one flashed ('${fserial:-}'): rerun flash on this phone"
  [ "$(fb_var unlocked)" = no ] && { ok "already locked"; return 0; }
  say "fastboot flashing lock: CONFIRM ON THE PHONE (volume key -> 'Lock the bootloader', power key)"
  timeout 300 "$FASTBOOT" flashing lock || warn "fastboot flashing lock returned non-zero, polling state"
  local t=0
  until [ "$(fb_var unlocked 2>/dev/null)" = no ]; do
    [ "$t" -ge 300 ] && die "not locked after 300s (declined on the phone? rerun: lock)"
    sleep 1; t=$((t + 1))
  done
  ok "bootloader locked (data wiped again). next: boot"
}

phase_boot() {
  need_one_fastboot
  local u; u=$(fb_var unlocked)
  if [ "${1:-}" = --unlocked ]; then
    warn "booting with unlocked=$u on purpose (--unlocked): no verified boot, do not enroll"
  else
    [ "$u" = no ] || die "bootloader unlocked=$u (expected no): run lock first (boot --unlocked to boot anyway)"
  fi
  "$FASTBOOT" reboot
  ok "booting GrapheneOS: yellow screen must show ID ${GOS_AVB_HASH:0:8}... (full: $GOS_AVB_HASH)"
}

phase_status() {
  echo "dir: $GOS_DIR  release staged: $(current_release)  flashed (release serial): $(cat "$GOS_DIR/FLASHED" 2>/dev/null || echo -)"
  for f in "$GOS_DIR"/*.zip.sha256; do [ -e "$f" ] && echo "    $(cat "$f")"; done
  systemctl list-units --all --no-legend 'gos-*' | sed 's/^/    unit: /' || true
  if [ -n "$(ls -A "$GOS_LOG" 2>/dev/null)" ]; then
    for r in "$GOS_LOG"/*.rc; do [ -e "$r" ] && echo "    $(basename "$r" .rc) exit=$(cat "$r")"; done
  fi
  ensure_platform_tools
  echo "fastboot:"; "$FASTBOOT" devices | sed 's/^/    /'
  if systemctl is-active --quiet "$GOS_ADB_UNIT"; then echo "adb:"; "$ADB" devices | tail -n +2 | grep . | sed 's/^/    /' || true; fi
}

phase_cleanup() {
  ensure_platform_tools
  adb_server_down
  if [ -e "$GOS_DIR/.fwupd-stopped" ]; then
    systemctl start fwupd.service || true; rm -f "$GOS_DIR/.fwupd-stopped"; ok "fwupd started again"
  fi
  ok "adb server stopped"
}

p=${1:-}; [ $# -gt 0 ] && shift
case "$p" in
  tools) phase_tools ;;
  prepare) phase_prepare ;;
  to-fastboot) phase_to_fastboot "$@" ;;
  check) phase_check ;;
  unlock) phase_unlock ;;
  flash) phase_flash ;;
  lock) phase_lock ;;
  boot) phase_boot "$@" ;;
  status) phase_status ;;
  cleanup) phase_cleanup ;;
  start) gos_start "$SELF" "$@" ;;
  wait) gos_wait "$@" ;;
  *) sed -n '2,20p' "$SELF"; exit 2 ;;
esac
