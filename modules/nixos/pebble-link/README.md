# Pebble link: the watch under remote control

    agent -> pebblectl -> control socket -> pebble-link (som) <= TLS, both sides proven <= phone app -> Bluetooth -> watch

The phone app dials out and stays connected, so nothing on the phone listens. `pebblectl --help` lists the commands.

- `default.nix`: service, nginx, certificate, APK for `/apps/`, the agent's access. som: `machines/som/pebble-link.nix`.
- `server/`: daemon, CLI and their test (runs in the package build).
- `android/package.nix`: Gravel at a release tag + `android/patches` + the gradle module `android/link`, which holds
  all of our code. Upstream code is patched only where the module cannot reach.
- `stamp-apk.sh`: puts host and certificate into the built APK, so the tested code is the shipped code.
- `e2e/run.py`: emulated phone + emulated watch + the real APK, nginx rules, daemon and CLI.

## Who gets in

The app accepts one server certificate, byte for byte; no CA counts. The phone's key is made in its Android Keystore and
cannot be exported. An unknown key gets a 403 and shows up in `pebblectl devices` until someone approves it.

The app itself (not only the CLI) refuses recovery images and a bundle for another board. For a remote flash it also refuses
a watch without recovery firmware and a battery that is unknown or below 30 %; flashing by hand in its screens skips those two. The LAN developer server and the cloud proxy of upstream are off.

## Installing on a phone

Once, over adb (`P=com.davhau.pebblelink`; the exact list is `GRANTS` in `e2e/run.py`, which the test runs):

1. Uninstall Gravel or another Pebble app first: they would fight over the watch, and Gravel's build blocks the install.
   The Bluetooth bond belongs to Android and stays.
2. `adb install pebble-link-<version>.apk`, the `GRANTS`, then start it once:
   `adb shell monkey -p $P -c android.intent.category.LAUNCHER 1`. Android starts no app that was never started.
3. `adb shell dumpsys activity service $P/com.davhau.pebblelink.LinkService` prints the key; compare it with
   `pebblectl devices`, then `pebblectl approve <key>`, `pebblectl connect`.

Updates afterwards: `pebblectl update-app <signed apk>`, no tap. Android allows that because the app updates itself, holds
`UPDATE_PACKAGES_WITHOUT_USER_ACTION` and targets a current SDK. The very first self-update can still ask once if
another installer (Obtainium) is the installer of record.

## What Android does not guarantee

Phone off, no network, Bluetooth off: nothing works until that ends; settings are kept and sent later. A force-stop or
"Restrict" in the battery settings silences the app until someone opens it. After a reboot it starts by itself, but only
after the first unlock.

## Settings

`pebblectl settings` lists what the app knows. Others that the firmware syncs (`s_syncable_settings` in PebbleOS'
`settings_blob_db.c`) take raw bytes: `pebblectl settings speakerVolume=hex:32`. What is not in that list (Bluetooth
pairing, debug switches, text style, time source) is watch-only and needs patched firmware.

## Updating Gravel

In a clone: `git am` the patches on the new tag, `git format-patch` them back, change `gravel` and the hash in
`android/package.nix`, raise `versionCode`, refresh the lock (its header says how), run the end-to-end test. Patches that
upstream has by then drop out.
