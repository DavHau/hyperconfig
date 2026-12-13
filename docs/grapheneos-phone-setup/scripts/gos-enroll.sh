#!/usr/bin/env bash
# Device-owner enrollment of a freshly set-up GrapheneOS phone with our own
# signed Headwind MDM agent, run as root on the laptop the phone is plugged
# into. GrapheneOS has no QR provisioning, so the one way in is
# `dpm set-device-owner` over adb, which Android only allows while the phone
# has NO accounts (and no second user): run this right after the setup wizard.
#
# usage: gos-enroll.sh <phase>
#   preflight  adb authorized, GrapheneOS, no device owner, no accounts, one user
#   fetch      download the agent APK, verify its SHA-256 and signing cert SHA-256
#   install    adb install the verified APK
#   owner      dpm set-device-owner + verify with dpm list-owners
#   configure  hand the server URL + device number to the agent and start it
#   verify     owner, package, agent process, recent agent log lines
#   all        preflight fetch install owner configure verify
#
# Settings come from enroll.env next to this script (copied by gos-remote.sh):
#   AGENT_APK_URL       https URL of the signed agent APK
#   AGENT_APK_SHA256    sha256 of that file (hex)
#   AGENT_CERT_SHA256   SHA-256 of the signing certificate (hex, no colons)
#   AGENT_COMPONENT     device admin receiver (default com.hmdm.launcher/.AdminReceiver)
#   MDM_BASE_URL        server URL the agent talks to (e.g. https://mdm.example.org)
#   MDM_DEVICE_ID       device number registered on the server
set -euo pipefail
SELF=$(readlink -f "$0")
HERE=$(dirname "$SELF")
# shellcheck source=gos-common.sh
. "$HERE/gos-common.sh"

AGENT_APK_URL="" AGENT_APK_SHA256="" AGENT_CERT_SHA256="" MDM_BASE_URL="" MDM_DEVICE_ID=""
AGENT_COMPONENT=com.hmdm.launcher/.AdminReceiver
# shellcheck source=/dev/null
[ -f "$HERE/enroll.env" ] && . "$HERE/enroll.env"
AGENT_PKG=${AGENT_COMPONENT%%/*}
APK=$GOS_DIR/agent.apk

need_var() {
  local v
  for v in "$@"; do
    case "${!v:-}" in ""|*PLACEHOLDER*) die "$v is not set yet (enroll.env)";; esac
  done
}

phase_preflight() {
  wait_adb_authorized "${1:-300}"
  say "phone state"
  local fp owners users accts
  fp=$(adb_sh getprop ro.build.fingerprint)
  echo "    model=$(adb_sh getprop ro.product.model) device=$(adb_sh getprop ro.product.device) build=$fp"
  [ "$(adb_sh getprop ro.product.device)" = "$GOS_DEVICE" ] || die "not a $GOS_DEVICE"
  case "$fp" in google/"$GOS_DEVICE"/*) ;; *) warn "unusual build fingerprint: $fp";; esac
  # locked + GrapheneOS key = yellow (green is stock, orange is unlocked)
  local vbs; vbs=$(adb_sh getprop ro.boot.verifiedbootstate)
  echo "    verifiedbootstate=$vbs flash.locked=$(adb_sh getprop ro.boot.flash.locked)"
  [ "$vbs" = yellow ] || die "verifiedbootstate=$vbs, expected yellow (GrapheneOS, locked)"
  [ "$(adb_sh getprop ro.boot.flash.locked)" = 1 ] || die "bootloader is not locked: finish gos-install.sh lock first"
  owners=$(adb_sh dpm list-owners)
  echo "    dpm list-owners: $owners"
  if adb_sh dpm list-owners | grep -q "$AGENT_PKG"; then ok "our agent already owns the device"; return 0; fi
  echo "$owners" | grep -qi 'no owners' || die "a device/profile owner already exists"
  users=$(adb_sh pm list users | grep -c 'UserInfo{' || true)
  [ "$users" = 1 ] || die "$users users on the phone; set-device-owner needs exactly one (remove extra users/private space)"
  accts=$(adb_sh dumpsys account | sed -n 's/^ *Accounts: *\([0-9]*\).*/\1/p' | head -n1)
  [ "${accts:-0}" = 0 ] || die "$accts account(s) on the phone; set-device-owner refuses: remove them or factory reset"
  ok "no owner, no accounts, one user"
}

phase_fetch() {
  need_var AGENT_APK_URL AGENT_APK_SHA256 AGENT_CERT_SHA256
  ensure_apksigner
  say "download agent APK"
  curl -fsS --retry 3 -o "$APK.part" "$AGENT_APK_URL" || die "download $AGENT_APK_URL"
  local sum; sum=$(sha256sum "$APK.part" | awk '{print $1}')
  [ "$sum" = "${AGENT_APK_SHA256,,}" ] || die "APK sha256 $sum != expected $AGENT_APK_SHA256"
  ok "sha256 $sum"
  say "signing certificate"
  local out certs
  out=$("$APKSIGNER" verify --print-certs "$APK.part" 2>&1) || { echo "$out"; die "apksigner verify"; }
  # "Signer #1 certificate SHA-256 digest:" or per scheme "V3.0 Signer: certificate SHA-256 digest:"
  certs=$(echo "$out" | sed -n 's/^.*[Ss]igner.*certificate SHA-256 digest: *//p' | sort -u)
  [ "$(echo "$certs" | grep -c .)" = 1 ] || die "expected exactly one signer, got: $certs"
  local want=${AGENT_CERT_SHA256//:/}
  [ "${certs,,}" = "${want,,}" ] || die "signing cert $certs != expected $want"
  ok "signed by $certs"
  mv "$APK.part" "$APK"
}

phase_install() {
  [ -f "$APK" ] || die "no verified APK (run: fetch)"
  wait_adb_authorized 60
  say "adb install"
  "$ADB" install -r "$APK" || die "adb install"
  adb_sh pm path "$AGENT_PKG" | grep -q package: || die "$AGENT_PKG not installed"
  ok "installed $(adb_sh dumpsys package "$AGENT_PKG" | sed -n 's/^ *versionName=//p' | head -n1)"
}

phase_owner() {
  wait_adb_authorized 60
  if adb_sh dpm list-owners | grep -q "$AGENT_COMPONENT\|$AGENT_PKG"; then ok "already device owner"; return 0; fi
  say "dpm set-device-owner $AGENT_COMPONENT"
  local out; out=$(adb_sh dpm set-device-owner --user 0 "$AGENT_COMPONENT" 2>&1) || true
  echo "    $out"
  adb_sh dpm list-owners | grep -q "$AGENT_PKG" || die "device owner not set (see message above)"
  ok "$(adb_sh dpm list-owners | grep "$AGENT_PKG")"
}

phase_configure() {
  need_var MDM_BASE_URL MDM_DEVICE_ID
  wait_adb_authorized 60
  # hmdm-android: MainActivity reads hmdm_init.json from Download/ while the
  # device id is empty (AdminReceiver.updateSettingsFromFile: flat string keys,
  # the same ones as the QR provisioning extras).
  say "hand server + device number to the agent"
  local json
  json=$(printf '{"com.hmdm.BASE_URL":"%s","com.hmdm.SECONDARY_BASE_URL":"%s","com.hmdm.SERVER_PROJECT":"","com.hmdm.DEVICE_ID":"%s"}' \
    "$MDM_BASE_URL" "$MDM_BASE_URL" "$MDM_DEVICE_ID")
  printf '%s\n' "$json" > "$GOS_DIR/hmdm_init.json"
  "$ADB" push "$GOS_DIR/hmdm_init.json" /sdcard/Download/hmdm_init.json >/dev/null || die "adb push init json"
  # reading a Download/ file pushed by the shell uid needs all-files access
  # (the agent auto-grants it to itself as device owner too; this makes sure
  # it is in place before the first start). Must precede `am start`.
  adb_sh appops set "$AGENT_PKG" MANAGE_EXTERNAL_STORAGE allow || warn "appops MANAGE_EXTERNAL_STORAGE"
  adb_sh am start -W -n "$AGENT_PKG/.ui.MainActivity" >/dev/null || die "start agent"
  local t=0
  until adb_sh pidof "$AGENT_PKG" >/dev/null; do [ "$t" -ge 30 ] && die "agent not running"; sleep 1; t=$((t + 1)); done
  ok "agent started; give it ~30s to register"
  timeout 60 bash -c "until '$ADB' logcat -d -s HeadwindMDM:V | grep -q -i 'config\|device id\|server'; do sleep 1; done" || true
  adb_sh rm -f /sdcard/Download/hmdm_init.json
}

phase_verify() {
  wait_adb_authorized 60
  say "verify"
  local owners; owners=$(adb_sh dpm list-owners)
  echo "    $owners"
  echo "$owners" | grep -q "$AGENT_PKG" || die "agent is not device owner"
  if adb_sh pidof "$AGENT_PKG" >/dev/null; then ok "agent running"; else warn "agent not running"; fi
  echo "    last agent log lines:"
  "$ADB" logcat -d -s HeadwindMDM:V | tail -n 15 | sed 's/^/      /' || true
  ok "device owner = $AGENT_COMPONENT; check the device on the server (online, number $MDM_DEVICE_ID)"
  echo "    NEXT (on the phone, by the person): Settings > System > Developer options > USB debugging OFF"
}

p=${1:-}; [ $# -gt 0 ] && shift
case "$p" in
  preflight) phase_preflight "$@" ;;
  fetch) phase_fetch ;;
  install) phase_install ;;
  owner) phase_owner ;;
  configure) phase_configure ;;
  verify) phase_verify ;;
  all) phase_preflight; phase_fetch; phase_install; phase_owner; phase_configure; phase_verify ;;
  cleanup) ensure_platform_tools; adb_server_down; ok "adb server stopped" ;;
  start) gos_start "$SELF" "$@" ;;
  wait) gos_wait "$@" ;;
  *) sed -n '2,24p' "$SELF"; exit 2 ;;
esac
