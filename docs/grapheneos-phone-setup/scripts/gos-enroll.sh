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
#   install    verify the APK again (same checks), adb install it
#   owner      dpm set-device-owner + verify with dpm list-owners
#   configure  hand the server URL + device number to the agent and start it
#   verify     owner, package, agent process, recent agent log lines
#   all        preflight fetch install owner configure verify
#   cleanup    screen timeout back to normal, stop the adb server unit
#
# GrapheneOS's USB-C default is "charging-only when locked": a screen lock
# mid-enrollment drops adb. Every adb phase sets `svc power stayon usb`
# (screen stays on while on USB); verify, cleanup and any failing phase reset
# it (`svc power stayon false`).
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
_emu=${GOS_EMULATOR_TEST:-}
# shellcheck source=/dev/null
[ -f "$HERE/enroll.env" ] && . "$HERE/enroll.env"
GOS_EMULATOR_TEST=$_emu   # emulator test flag: process env only, never from enroll.env
AGENT_PKG=${AGENT_COMPONENT%%/*}
APK=$GOS_DIR/agent.apk

# --- stay awake on USB (see header) ---
STAYON_SET=""
stay_awake() {
  STAYON_SET=1
  if adb_sh svc power stayon usb; then ok "screen stays on while on USB (until verify)"
  else warn "svc power stayon usb failed: the person must keep the screen unlocked"; fi
}
stay_awake_off() {
  [ -n "$ADB" ] && systemctl is-active --quiet "$GOS_ADB_UNIT" && [ "$(adb_state)" = device ] || return 0
  if adb_sh svc power stayon false; then ok "screen timeout back to normal"
  else warn "svc power stayon false failed (phone: Developer options > Stay awake off)"; fi
}
INIT_PUSHED=""
on_exit() {
  local rc=$?
  set +e
  # hmdm_init.json holds the server URL + device number: never leave it behind
  rm -f "$GOS_DIR/hmdm_init.json"
  if [ -n "$INIT_PUSHED" ] && systemctl is-active --quiet "$GOS_ADB_UNIT"; then
    adb_sh rm -f /sdcard/Download/hmdm_init.json >/dev/null 2>&1
  fi
  # a failed phone phase leaves the screen timeout as it was before
  if [ "$rc" != 0 ] && [ -n "$STAYON_SET" ]; then stay_awake_off; fi
  return "$rc"
}

need_var() {
  local v
  for v in "$@"; do
    case "${!v:-}" in ""|*PLACEHOLDER*) die "$v is not set yet (enroll.env)";; esac
  done
}

phase_preflight() {
  wait_adb_authorized "${1:-300}"
  stay_awake
  say "phone state"
  local fp owners users accts
  fp=$(adb_sh getprop ro.build.fingerprint)
  echo "    model=$(adb_sh getprop ro.product.model) device=$(adb_sh getprop ro.product.device) build=$fp"
  # locked + GrapheneOS key = yellow (green is stock, orange is unlocked)
  local vbs; vbs=$(adb_sh getprop ro.boot.verifiedbootstate)
  echo "    verifiedbootstate=$vbs flash.locked=$(adb_sh getprop ro.boot.flash.locked)"
  if [ "${GOS_EMULATOR_TEST:-}" = 1 ]; then
    # test runs on an AOSP emulator only: it has no bootloader, no verified
    # boot state and another device name. Refused on anything but an emulator.
    [ "$(adb_sh getprop ro.boot.qemu)" = 1 ] || die "GOS_EMULATOR_TEST=1 on a device that is not an emulator"
    warn "GOS_EMULATOR_TEST=1: device, fingerprint and verified-boot checks SKIPPED (emulator)"
  else
    [ "$(adb_sh getprop ro.product.device)" = "$GOS_DEVICE" ] || die "not a $GOS_DEVICE"
    case "$fp" in google/"$GOS_DEVICE"/*) ;; *) warn "unusual build fingerprint: $fp";; esac
    [ "$vbs" = yellow ] || die "verifiedbootstate=$vbs, expected yellow (GrapheneOS, locked)"
    [ "$(adb_sh getprop ro.boot.flash.locked)" = 1 ] || die "bootloader is not locked: finish gos-install.sh lock first"
  fi
  owners=$(adb_sh dpm list-owners)
  echo "    dpm list-owners: ${owners:-<empty>}"
  if echo "$owners" | grep -q "$AGENT_PKG"; then ok "our agent already owns the device"; return 0; fi
  # "no owners" (Android 16), nothing at all (Android 17), else
  # "N owner(s):" + "User  0: admin=...,DeviceOwner" lines
  case "$owners" in
    ""|"no owners") ;;
    *admin=*) die "a device/profile owner already exists" ;;
    *) die "unexpected dpm list-owners output: $owners" ;;
  esac
  users=$(adb_sh pm list users | grep -c 'UserInfo{' || true)
  [ "$users" = 1 ] || die "$users users on the phone; set-device-owner needs exactly one (remove extra users/private space)"
  accts=$(adb_sh dumpsys account | sed -n 's/^ *Accounts: *\([0-9]*\).*/\1/p' | head -n1)
  [ "${accts:-0}" = 0 ] || die "$accts account(s) on the phone; set-device-owner refuses: remove them or factory reset"
  ok "no owner, no accounts, one user"
}

# verify_apk <file>: sha256 + exactly one signer with the expected cert digest.
# Device owner is irreversible: install runs this again right before adb install.
verify_apk() {
  local f=$1
  need_var AGENT_APK_SHA256 AGENT_CERT_SHA256
  ensure_apksigner
  [ -f "$f" ] || die "no APK at $f (run: fetch)"
  local sum; sum=$(sha256sum "$f" | awk '{print $1}')
  [ "$sum" = "${AGENT_APK_SHA256,,}" ] || die "APK sha256 $sum != expected $AGENT_APK_SHA256"
  ok "sha256 $sum"
  local out certs
  out=$("$APKSIGNER" verify --print-certs "$f" 2>&1) || { echo "$out"; die "apksigner verify"; }
  # "Signer #1 certificate SHA-256 digest:" or per scheme "V3.0 Signer: certificate SHA-256 digest:"
  certs=$(echo "$out" | sed -n 's/^.*[Ss]igner.*certificate SHA-256 digest: *//p' | sort -u)
  [ "$(echo "$certs" | grep -c .)" = 1 ] || die "expected exactly one signer, got: $certs"
  local want=${AGENT_CERT_SHA256//:/}
  [ "${certs,,}" = "${want,,}" ] || die "signing cert $certs != expected $want"
  ok "signed by $certs"
}

phase_fetch() {
  need_var AGENT_APK_URL AGENT_APK_SHA256 AGENT_CERT_SHA256
  # a failed fetch must never leave an earlier APK behind for install
  rm -f "$APK" "$APK.part"
  say "download agent APK"
  curl -fsS --retry 3 -o "$APK.part" "$AGENT_APK_URL" || die "download $AGENT_APK_URL"
  say "verify the download"
  verify_apk "$APK.part"
  mv "$APK.part" "$APK"
}

phase_install() {
  [ -f "$APK" ] || die "no verified APK (run: fetch)"
  say "verify $APK again before installing"
  verify_apk "$APK"
  wait_adb_authorized 60
  stay_awake
  say "adb install"
  "$ADB" install -r "$APK" || die "adb install"
  adb_sh pm path "$AGENT_PKG" | grep -q package: || die "$AGENT_PKG not installed"
  ok "installed $(adb_sh dumpsys package "$AGENT_PKG" | sed -n 's/^ *versionName=//p' | head -n1)"
}

phase_owner() {
  wait_adb_authorized 60
  stay_awake
  if adb_sh dpm list-owners | grep -q "$AGENT_COMPONENT\|$AGENT_PKG"; then ok "already device owner"; return 0; fi
  say "dpm set-device-owner $AGENT_COMPONENT"
  local out; out=$(adb_sh dpm set-device-owner --user 0 "$AGENT_COMPONENT" 2>&1) || true
  echo "    $out"
  adb_sh dpm list-owners | grep -q "$AGENT_PKG" || die "device owner not set (see message above)"
  ok "$(adb_sh dpm list-owners | grep "$AGENT_PKG")"
}

phase_configure() {
  need_var MDM_BASE_URL MDM_DEVICE_ID
  # both go into the JSON unescaped: allow only values that need no escaping
  [[ "$MDM_DEVICE_ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "MDM_DEVICE_ID '$MDM_DEVICE_ID': only A-Z a-z 0-9 . _ - allowed"
  local url_re='^https://[^"\[:space:][:cntrl:]]+$'   # in a bracket expression \ is a literal backslash
  # emulator test only: a local plain-http test server (gated on ro.boot.qemu below)
  [ "${GOS_EMULATOR_TEST:-}" = 1 ] && url_re='^https?://[^"\[:space:][:cntrl:]]+$'
  [[ "$MDM_BASE_URL" =~ $url_re ]] || die "MDM_BASE_URL '$MDM_BASE_URL': must start with https:// and hold no quote, backslash, space or control char"
  wait_adb_authorized 60
  if [ "${GOS_EMULATOR_TEST:-}" = 1 ]; then
    [ "$(adb_sh getprop ro.boot.qemu)" = 1 ] || die "GOS_EMULATOR_TEST=1 on a device that is not an emulator"
  fi
  stay_awake
  # Download/hmdm_init.json is removed on any exit, also when a step below
  # dies: the EXIT trap on_exit (set for every phase) keys on INIT_PUSHED
  # hmdm-android: MainActivity reads hmdm_init.json from Download/ while the
  # device id is empty (AdminReceiver.updateSettingsFromFile: flat string keys,
  # the same ones as the QR provisioning extras).
  say "hand server + device number to the agent"
  local json
  json=$(printf '{"com.hmdm.BASE_URL":"%s","com.hmdm.SECONDARY_BASE_URL":"%s","com.hmdm.SERVER_PROJECT":"","com.hmdm.DEVICE_ID":"%s"}' \
    "$MDM_BASE_URL" "$MDM_BASE_URL" "$MDM_DEVICE_ID")
  printf '%s\n' "$json" > "$GOS_DIR/hmdm_init.json"
  INIT_PUSHED=1
  "$ADB" push "$GOS_DIR/hmdm_init.json" /sdcard/Download/hmdm_init.json >/dev/null || die "adb push init json"
  # reading a Download/ file pushed by the shell uid needs all-files access
  # (the agent auto-grants it to itself as device owner too; this makes sure
  # it is in place before the first start). Must precede `am start`.
  adb_sh appops set "$AGENT_PKG" MANAGE_EXTERNAL_STORAGE allow || warn "appops MANAGE_EXTERNAL_STORAGE"
  # only this start's log lines count (device clock, logcat -T epoch form)
  LOG_SINCE="$(adb_sh date +%s).000"
  adb_sh am start -W -n "$AGENT_PKG/.ui.MainActivity" >/dev/null || die "start agent"
  local t=0
  until adb_sh pidof "$AGENT_PKG" >/dev/null; do [ "$t" -ge 30 ] && die "agent not running"; sleep 1; t=$((t + 1)); done
  ok "agent started"
  # the agent logs (tag HeadwindMDM) "Configuration updated" once the server
  # answered, "Failed to update config: server error" (unknown number, bad
  # signature) or "...: network error" (server unreachable; it retries)
  say "waiting for the agent's first contact with $MDM_BASE_URL (up to 120 s)"
  local res=""
  t=0
  while [ "$t" -lt 120 ]; do
    res=$(agent_config_result) || res=""
    case "$res" in updated|"server error") break ;; esac
    sleep 1; t=$((t + 1))
  done
  adb_sh rm -f /sdcard/Download/hmdm_init.json
  case "$res" in
    updated) ok "agent got its configuration from the server (device $MDM_DEVICE_ID)" ;;
    "server error") die "server refused the agent (device number '$MDM_DEVICE_ID' unknown on the server, or request signature mismatch)" ;;
    "network error") die "agent cannot reach $MDM_BASE_URL (network error; it keeps retrying: phone online? server up?). Rerun: verify" ;;
    *) die "no configuration result from the agent within 120 s (screen shows its own dialog? take a screenshot)" ;;
  esac
}

# last config outcome in the agent log since $LOG_SINCE (default: whole
# buffer): updated | server error | network error | ""
LOG_SINCE=""
agent_config_result() {
  local since=(); [ -n "$LOG_SINCE" ] && since=(-T "$LOG_SINCE")
  "$ADB" logcat -d "${since[@]}" -s HeadwindMDM:V </dev/null | tr -d '\r' \
    | sed -n 's/.*\(Configuration updated\).*/updated/p; s/.*Failed to update config: \(server error\|network error\).*/\1/p' \
    | tail -n1
}

phase_verify() {
  wait_adb_authorized 60
  STAYON_SET=1   # set by an earlier phase: reset it on failure too
  say "verify"
  local owners; owners=$(adb_sh dpm list-owners)
  echo "    $owners"
  echo "$owners" | grep -q "$AGENT_PKG" || die "agent is not device owner"
  if adb_sh pidof "$AGENT_PKG" >/dev/null; then ok "agent running"; else warn "agent not running"; fi
  local res; res=$(agent_config_result) || res=""
  case "$res" in
    updated) ok "agent's last server contact: configuration updated" ;;
    "") warn "no config result in the (rotating) log buffer: check the device on the server" ;;
    "network error") warn "agent's last server contact: network error (offline? it retries; check the device on the server)" ;;
    *) die "agent's last server contact: $res (see log lines below / server)" ;;
  esac
  # the agent must not take over the home screen (GrapheneOS launcher stays)
  local home; home=$(adb_sh cmd package resolve-activity --brief -c android.intent.category.HOME -a android.intent.action.MAIN | tail -n1)
  echo "    home screen app: $home"
  case "$home" in "$AGENT_PKG"/*) warn "the agent is the home screen app (server configuration runs it as launcher)";; esac
  echo "    last agent log lines:"
  "$ADB" logcat -d -s HeadwindMDM:V | tail -n 15 | sed 's/^/      /' || true
  ok "device owner = $AGENT_COMPONENT; check the device on the server (online, number $MDM_DEVICE_ID)"
  stay_awake_off
  echo "    NEXT (on the phone, by the person): Settings > System > Developer options > USB debugging OFF"
}

p=${1:-}; [ $# -gt 0 ] && shift
trap on_exit EXIT
case "$p" in
  preflight) phase_preflight "$@" ;;
  fetch) phase_fetch ;;
  install) phase_install ;;
  owner) phase_owner ;;
  configure) phase_configure ;;
  verify) phase_verify ;;
  all) phase_preflight; phase_fetch; phase_install; phase_owner; phase_configure; phase_verify ;;
  cleanup) ensure_platform_tools; stay_awake_off; adb_server_down; ok "adb server stopped" ;;
  start) gos_start "$SELF" "$@" ;;
  wait) gos_wait "$@" ;;
  *) sed -n '2,29p' "$SELF"; exit 2 ;;
esac
