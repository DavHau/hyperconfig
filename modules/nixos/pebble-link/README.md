# Pebble link: the watch under remote control

    agent -> pebblectl -> control socket -> pebble-link (som) <= TLS, both sides proven <= phone app -> Bluetooth -> watch

The phone app dials out and stays connected, so nothing on the phone listens. `pebblectl --help` lists the commands.

- `default.nix`: service, nginx, certificate, APK for `/apps/`, the agent's access. som: `machines/som/pebble-link.nix`.
- `server/`: daemon, CLI, `declared.py` (the declared watch) and their tests (run in the package build).
- `android/package.nix`: Gravel at a release tag + `android/patches` + the gradle module `android/link`, which holds
  all of our code. Upstream code is patched only where the module cannot reach.
- `apps/`: faces and apps for the watch, built from pinned sources.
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

## The declared watch

`machines/som/pebble-watch.nix` says what is on the watch; `nix build .#pebble-watch` makes the JSON file.

    pebblectl plan ./result     # shows the differences, changes nothing
    pebblectl apply ./result    # applies them and reads them back

```nix
{ apps }:
{
  apps.sliding-text.pbw = "${apps.sliding-text}/sliding-text.pbw";
  apps.timestyle = {
    pbw = fetchurl { ... };                       # or one of ./apps
    network = false;                              # of its JavaScript; also `location`
    settings = { SettingColorBG = 16711680; };    # message keys of its package.json
  };
  face = "timestyle";                             # name here, name on the watch, or uuid
  settings = { clock24h = true; vibeIntensity = "Low"; qlUp = "sliding-text"; };   # pebblectl settings
  health = { hrmEnabled = true; };                # pebblectl health-settings, without body data
  healthConnect = true;
  phone.watch.watchConfig.calendarPins = false;   # pebblectl config
}
```

- Every part is optional and only what is named is managed. Undeclared apps are listed; `--remove-undeclared` removes them.
- **Not in the file, because the repository is public:** body data and notification apps. `pebblectl private FILE` stores
  `{"health": {"heightMm": ...}, "notifications": {"<package>": "always"}}` on som (`/var/lib/pebble-link/private.json`,
  0600). `plan` and `apply` include them and print neither values nor packages (`notifications.#1`).
- **Changed by hand:** what differs from the last apply although the file did not change was changed on the watch or in the
  app. It is reported and left alone. Put it into the file, or take it back with `--overwrite ITEM` (or `all`).
- Exit codes: 0 in sync, 1 an item failed (each has its own `error`), 3 only changes by hand are left, 4 (`plan`)
  something to apply. Going back: check out the older file and apply it. A deploy applies nothing by itself.
- **After a reset of the watch** the phone sends apps and settings again by itself, the face and the apps' own settings not.
  The timer `pebble-link-reapply` does that: it looks once per connection (at the latest every 6 hours) whether its marks on
  the watch are gone, and only then applies the last applied state, changes by hand included, and says so on the watch. At
  most 3 attempts a day. It knows no firmware command. A change by hand made after the last look and before the reset is lost.
- `attention` in the output of `plan` says what needs a look: the automatic restore gave up (then `apply` finishes it), or it
  is unclear whether the watch was reset. In that case `apply` refuses until it is told: `--watch-was-reset yes` or `no`.
  The timer's unit fails once in both cases and then waits.
- Only one `apply`, `reapply` or `press` runs at a time.
- An app's own settings are sent, not read: the watch confirms that the app took them. This works for apps that take
  settings as app messages (Clay does). Settings that live only in the app's JavaScript on the phone cannot be set yet.

## Buttons and touch

    pebblectl press back|up|select|down [--times N] [--hold MS]
    pebblectl swipe up|down|left|right
    pebblectl touch X Y

PebbleOS 4.48 takes them on endpoint 0xf00d. The hold is capped at 2 s and there are no chords: Back+Select for 5 s restarts
the watch. A busy or refusing watch is an error, once the phone passes its answer on; until then the output says
`"confirmed": false`, and `runningApp` and a screenshot show what happened.

## Settings

`pebblectl settings` lists what the app knows. Others that the firmware syncs (`s_syncable_settings` in PebbleOS'
`settings_blob_db.c`) take raw bytes: `pebblectl settings speakerVolume=hex:32`. What is not in that list (Bluetooth
pairing, debug switches, text style, time source) is watch-only and needs patched firmware.

## Changing the app

- Trying things out: `nix run .#pebble-link-apk.dev -- debug` (or `release`) at the root of the checkout. It keeps a gradle
  tree outside the sandbox (`android/dev.sh`), builds only what changed and prints the APK for `e2e/run.py --apk`.
- For the phone: raise `versionCode`, `nix build .#pebble-link-apk`, run the end-to-end test on that APK, land, deploy.
  A change in `android/link` continues from the prebuilt upstream tree (`pebble-link-apk.base`); a change to the patches,
  the lock or `android/link/build.gradle.kts` builds that again first. `pebble-link-apk.scratch` builds all in one go and
  must give the same APK, byte for byte.

## Updating Gravel

In a clone: `git am` the patches on the new tag, `git format-patch` them back, change `gravel` and the hash in
`android/package.nix`, raise `versionCode`, refresh the lock (its header says how), run the end-to-end test. Patches that
upstream has by then drop out.
