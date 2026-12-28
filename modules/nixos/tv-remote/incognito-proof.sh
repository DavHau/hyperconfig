#!/usr/bin/env bash
# Does SmartTube's intent flag INCOGNITO_INTENT keep a video out of YouTube's
# history in this version? Asked after each SmartTube update (./tv_play.py
# INCOGNITO_KNOWN, docs/nuvio-tv.md "Testing it on the real TV").
#
#   incognito-proof.sh <version, e.g. 32.99>      (x86_64 with /dev/kvm: som)
#
# Plays the live test's video in that stable release on a throwaway emulator
# without an account, in turn without and with the flag, two rounds, and
# counts the history records the app says it sends (TrackingService in its
# log). Exit 0 and "PROVEN" only if every round without the flag has records,
# every round with it none, and the video played for 30 s each time. A play
# that stalls (busy machine) is repeated, twice at most; a record with the
# flag, however short the play, ends it at once. No records without the flag
# proves nothing (a renamed log line): "NOT PROVEN", with the reason.
# Never touches the TV. About 7 min, 5 GB of disk while it runs; the emulator
# is a unit of its own and everything is removed at the end.
set -euo pipefail

version=${1:?usage: incognito-proof.sh <SmartTube version>}
[[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "not a version: $version" >&2; exit 2; }
[ -w /dev/kvm ] || { echo "needs /dev/kvm" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
app=org.smarttube.stable
video=$(sed -n 's/^VIDEO = ("\([A-Za-z0-9_-]\{11\}\)".*/\1/p' "$here/live_test.py")
[ -n "$video" ] || { echo "no test video in live_test.py" >&2; exit 2; }
port=5690 # console; adb on port+1
unit=smarttube-proof-emulator

exec 9> "${XDG_RUNTIME_DIR:?needs a user session}/smarttube-proof.lock"
flock -n 9 || { echo "another proof is running" >&2; exit 2; }
adbport=5147
ports_free() { # never drive somebody else's emulator
  local p
  for p in "$port" $((port + 1)) "$adbport"; do
    if (exec 3<> "/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
      echo "port $p is in use: another emulator or adb server runs there" >&2
      exit 2
    fi
  done
}
ports_free
work=$(mktemp -d "${TMPDIR:-/tmp}/smarttube-proof.XXXXXX")
export HOME=$work ANDROID_USER_HOME=$work/.android ANDROID_AVD_HOME=$work/avd ANDROID_ADB_SERVER_PORT=$adbport
adb='' started=''
cleanup() {
  [ -z "$started" ] || systemctl --user stop "$unit" 2>/dev/null || true
  [ -z "$started" ] || "$adb" kill-server 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

echo "== SmartTube $version, stable release"
curl -fsSL --max-time 300 -o "$work/app.apk" \
  "https://github.com/yuliskov/SmartTube/releases/download/${version}s/SmartTube_stable_${version}_arm64-v8a.apk"
sha256sum "$work/app.apk" | cut -d' ' -f1

echo "== Android SDK with emulator"
sdk=$(NIXPKGS_ALLOW_UNFREE=1 NIXPKGS_ACCEPT_ANDROID_SDK_LICENSE=1 nix build --impure --no-link --print-out-paths \
  --max-jobs 2 --cores 8 --expr "
    let
      flake = builtins.getFlake \"git+file://$(git -C "$here" rev-parse --show-toplevel)\";
      pkgs = import flake.inputs.nixpkgs { system = \"x86_64-linux\"; };
    in
    (pkgs.androidenv.composeAndroidPackages {
      platformVersions = [ \"36\" ];
      includeEmulator = true;
      includeSystemImages = true;
      systemImageTypes = [ \"google_apis\" ];
      abiVersions = [ \"x86_64\" ];
    }).androidsdk")/libexec/android-sdk
adb=$sdk/platform-tools/adb

mkdir -p "$ANDROID_USER_HOME" "$ANDROID_AVD_HOME/proof.avd"
printf 'path=%s\ntarget=android-36\n' "$ANDROID_AVD_HOME/proof.avd" > "$ANDROID_AVD_HOME/proof.ini"
cat > "$ANDROID_AVD_HOME/proof.avd/config.ini" <<C
AvdId=proof
abi.type=x86_64
hw.cpu.arch=x86_64
hw.lcd.width=1920
hw.lcd.height=1080
hw.lcd.density=320
image.sysdir.1=system-images/android-36/google_apis/x86_64/
tag.id=google_apis
disk.dataPartition.size=4G
C
ports_free # the download and the SDK took their time
mkdir -m 700 "$work/run" "$work/tmp" # its helpers keep sockets there, away from other emulators
started=1
systemd-run --user --quiet --collect --unit="$unit" -p MemoryMax=7G -p CPUQuota=500% -p RuntimeMaxSec=2700 \
  -E XDG_RUNTIME_DIR="$work/run" -E TMPDIR="$work/tmp" -E ANDROID_TMP="$work/tmp" \
  -E HOME="$HOME" -E ANDROID_USER_HOME="$ANDROID_USER_HOME" -E ANDROID_AVD_HOME="$ANDROID_AVD_HOME" \
  -E ANDROID_SDK_ROOT="$sdk" -E ANDROID_HOME="$sdk" -E ANDROID_ADB_SERVER_PORT="$ANDROID_ADB_SERVER_PORT" \
  "$sdk/emulator/emulator" -avd proof -port "$port" -no-window -no-audio -no-boot-anim -no-snapshot \
  -gpu swiftshader_indirect -memory 3072 -cores 4

tv() { timeout 60 "$adb" -s "emulator-$port" "$@" < /dev/null 9>&-; }
booted() { [ "$(tv shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; }
for ((i = 0; ; i++)); do
  systemctl --user is-active -q "$unit" || { echo "the emulator died" >&2; exit 2; }
  booted && break
  [ "$i" -lt 240 ] || { echo "the emulator does not boot" >&2; exit 2; }
  sleep 1
done
tv logcat -G 64M
tv install -g "$work/app.apk" > /dev/null
got=$(tv shell "dumpsys package $app | grep -m1 versionName" | tr -d '\r' | sed 's/.*versionName=//')
[ "$got" = "$version" ] || { echo "the release says it is '$got'" >&2; exit 2; }

playing() {
  tv shell "dumpsys media_session | grep -A22 'package=$app' | grep -m1 'state=PlaybackState'" |
    grep -q -E 'PlaybackState \{state=(PLAYING\(3\)|3)[,)]'
}
# one play from a cold start: sets `records` and `seen` (seconds it was seen playing)
play() {
  local flag=$1 log i
  tv shell am force-stop "$app"
  tv logcat -c
  tv shell log -t incognito-proof start
  tv shell "am start -n $app/com.liskovsoft.smartyoutubetv2.tv.ui.main.SplashActivity \
    -a android.intent.action.VIEW -d 'https://www.youtube.com/watch?v=$video' $flag" > /dev/null
  seen=0
  for ((i = 0; i < 90 && seen < 30; i++)); do
    if playing; then seen=$((seen + 1)); fi
    sleep 1
  done
  tv shell input keyevent KEYCODE_HOME # leaving the player saves too
  for ((i = 0; i < 8; i++)); do sleep 1; done
  log=$(tv logcat -d)
  grep -q 'incognito-proof: start' <<< "$log" || { echo "the log lost its beginning" >&2; exit 2; }
  records=$(grep -c -E 'TrackingService: (Creating watch record|Updating watch time)' <<< "$log" || true)
  [[ $records =~ ^[0-9]+$ ]] || { echo "could not count the records" >&2; exit 2; }
}

not_proven() { echo "NOT PROVEN $version: $1"; exit 1; }
for round in 1 2; do
  for flag in "" "--ez INCOGNITO_INTENT true"; do
    for try in 1 2 3; do
      play "$flag"
      echo "round $round, ${flag:-no flag}, try $try: played ${seen}s, $records history records"
      if [ -n "$flag" ] && [ "$records" -gt 0 ]; then not_proven "history records in spite of the flag"; fi
      [ "$seen" -lt 30 ] || break
    done
    [ "$seen" -ge 30 ] || not_proven "the video did not play for 30 s in three tries; says nothing about the flag"
    if [ -z "$flag" ] && [ "$records" -eq 0 ]; then not_proven "no records without the flag either, so none with it says nothing"; fi
  done
done
echo "PROVEN $version"
