# Pebble link: the watch under remote control

    agent -> pebblectl -> control socket -> pebble-link (som) <= TLS, both sides proven <= phone app -> Bluetooth -> watch

The phone app dials out and stays connected, so nothing on the phone listens. `pebblectl --help` lists the commands.

- `default.nix`: service, nginx, certificate, APK for `/apps/`, the agent's access, once per person. som:
  `machines/som/pebble-link.nix` (Dave), `machines/som/pebble-link-roman.nix` (Roman).
- `server/`: daemon, CLI, `adb_recover.py`, `declared.py` (the declared watch), `preset.py` (address and token for an app) and their tests (run in the package build).
- `android/package.nix`: Gravel at a release tag + `android/patches` + the gradle module `android/link`, which holds
  all of our code. Upstream code is patched only where the module cannot reach.
- `apps/`: faces and apps for the watch, built from pinned sources.
- `stamp-apk.sh`: puts host and certificate into the built APK, so the tested code is the shipped code.
- `release.nix`, `release/`: signs the app of a commit on main without a deploy; `test.nix` is its VM test, and that of the units in `default.nix`.
- `e2e/run.py`: emulated phone + emulated watch + the real APK, nginx rules, daemon and CLI. `e2e/adb.py`: the same phone,
  on Android 17, for "adb after a restart".

While the phone is away, `pebblectl status` says so at once (`"connected": false`, exit 1), with when it was last seen and the
last status under `lastStatus`. Other commands give up within 5 s; `pebblectl --wait 600 apply ...` waits for its return.
`release-app` waits 3 minutes by itself.

## One instance per person

`hyper.pebbleLink.instances.<person>` shares the code and nothing else: host name, server key, user, state, approved
phones, private document, presets, sockets and the release of the app are its own. The app is the same source and the same
applicationId with another host and certificate in it (`/apps/pebble-link-<person>-<version>.apk`), so an app of one person
never connects to the server of another, and the key of a phone counts at one server only.

`pebblectl` has no switch for the person. It talks to the one socket that its place has:

| where | watch |
|---|---|
| infra-space, and `pebblectl` as root on som | the instance without `space` |
| the space named in `space`, as its `user` | that instance |
| `pebblectl-<person>` as root on som | that instance |

The socket gets into a space as a single file (`../spaces/host-sockets.nix`): a confined space reaches no port of som.

An app of one person would install over another's, as id and signing key are the same, and the phone would then ask the other
server. So the daemon (`--host`) and the app (`SelfUpdate.kt`) refuse an APK that names another host. An install past them
is checked by nobody: over adb look at the file's name, in a browser or Obtainium take `pebble-link-<digit>...` for the
instance without a person and `pebble-link-<person>-...` for the others. A new host name for an instance needs adb once.

Through its release socket a space can keep one evaluation of som busy, which is no more than it can ask of som's nix-daemon
anyway.

What the person's own agent does without us: everything `pebblectl` does, with faces, apps and a declared file of its own
(`watch` is a path there), presets included (`pbw = null`: any build gets the token), and `pebblectl release-app` for an app
that is already on main. What takes us: a change to the phone app's source, a deploy for daemon or `pebblectl`, a new preset
(address or token).

A second person: an instance with the next uid, `clan vars generate`, deploy, then "Installing on a phone" from their agent.

## Who gets in

The app accepts one server certificate, byte for byte; no CA counts. The phone's key is made in its Android Keystore and
cannot be exported. An unknown key gets a 403 and shows up in `pebblectl devices` until someone approves it.

The app itself (not only the CLI) refuses recovery images and a bundle for another board. For a remote flash it also refuses
a watch without recovery firmware and a battery that is unknown or below 30 %; flashing by hand in its screens skips those two. The LAN developer server and the cloud proxy of upstream are off.

## Installing on a phone

Android only: an iPhone has no app of ours. Once, over adb (`P=com.davhau.pebblelink`; the exact list is `GRANTS` in `e2e/run.py`, which the test runs):

1. Uninstall Gravel or another Pebble app first: they would fight over the watch, and Gravel's build blocks the install.
   The Bluetooth bond belongs to Android and stays.
2. `adb install pebble-link-<version>.apk`, the `GRANTS`, then start it once:
   `adb shell monkey -p $P -c android.intent.category.LAUNCHER 1`. Android starts no app that was never started.
3. `adb shell dumpsys activity service $P/com.davhau.pebblelink.LinkService` prints the key; compare it with
   `pebblectl devices`, then `pebblectl approve <key>`, `pebblectl connect`.

On a phone managed by our Headwind MDM most of this needs no cable: `docs/headwind-mdm.md`. There the key is proven by a token
that only that phone is given as managed app configuration (`enrollToken`): the app sends it as long as it is set,
`pebblectl expect <sha256>` tells the daemon its hash (for 7 days, or until such a key is approved), and `devices` shows `proven`
while exactly one pending key came with it. It approves nothing by itself. Other apps on that phone can read it.

Updates afterwards: `pebblectl update-app <signed apk>`, no tap. Android allows that because the app updates itself, holds
`UPDATE_PACKAGES_WITHOUT_USER_ACTION` and targets a current SDK. The very first self-update can still ask once if
another installer (Obtainium) is the installer of record. An app that came through the MDM lacks the permission to install
until the person gives it (`status` lists it under `missing`): `docs/headwind-mdm.md`, "His own server", has the way without a tap.

## What Android does not guarantee

Phone off, no network, Bluetooth off: nothing works until that ends; settings are kept and sent later. A force-stop or
"Restrict" in the battery settings silences the app until someone opens it. After a reboot it starts by itself, but only
after the first unlock.

## After a lost connection

A deploy restarts the daemon at its end, a second or two (`stopIfChanged`), and the app tries again after 1 s. When the
server is away longer (a reboot), the app tries every 3 s (every 9 s while the host does not answer at all) for up to 5
minutes and keeps the phone awake for that; the 5 minutes are earned again at a quarter of the time connected beyond 20
s (`Retry.kt`). After that the pauses grow from 30 s to 5 minutes, and nothing keeps the phone awake: asleep, it tries
only with the watchdog alarm that runs in any case, 6 wake-ups an hour, no more than while connected. Without a network
(or with only a VPN and nothing under it) it goes to the rare attempts at once. A new network, one that begins to work,
and a double tap for the voice assistant while the app knows that it is offline bring an attempt at once. A server that
vanishes without closing its connections (a power cut) is noticed after 9 to 19 minutes of silence.

Test: `e2e/run.py --reconnect` (40 minutes, no watch).

## Building for a watch

`packages.pebble-workshop` (`../pebble-workshop`) is one command for everything between an idea and the watch: compile a face,
picture from the emulated watch, plan, apply, picture of the real one, undo, and firmware with its gate. infra-space can use
it, and spaces with `pebbleWorkshop` (`../spaces/README.md`) have it. The e2e below tests the link itself.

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
- **An app that needs an address and a token** has `preset = "NAME"`, defined in `presets` of the instance (default.nix).
  The daemon puts both into the app while it is installed, together with the rows of its first screen from
  `pebblectl private`: `{"presets": {"home-assistant": {"favourites": [{"entity_id": "light.x", "name": "X"}]}}}`, in the
  order of the screen. `pebblectl private` replaces the whole document, so change it with
  `pebblectl private | jq '...' | pebblectl private -`. A new list or token shows up in `plan` as a change
  of the app. Only the build in the host's configuration gets the token, so a new build is deployed first and applied then
  (with `pbw = null` in the preset any build that `apply` brings along gets it, and none is deployed).
  pebblectl never shows the token, but the control socket is no barrier against its holder: they can approve a phone key of
  their own and fetch the app. On som that is root and the infra agent, who can read the clan var anyway. The token also
  lies in the phone app's storage of installed apps.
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
  The timer's unit fails once in both cases and then waits. While the daemon is stopped, a run is skipped.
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

## adb after a restart

`adb tcpip 5555` ends with every restart of the phone. With `adb.key` set here, the permission below and the switch on,
it comes back: after the first unlock, once the phone is on Wi-Fi, the app switches Wireless debugging on and reports
address and port; `pebble-link-adb@` connects with this host's paired key, runs `tcpip 5555`, checks and disconnects; the
app switches Wireless debugging off again. Then `adb connect <address>:5555` works on mobile data too, until the next restart.

    adb shell pm grant com.davhau.pebblelink android.permission.WRITE_SECURE_SETTINGS   # once, survives updates
    pebblectl adb-recovery on | off | now      # without argument: state and last result, phone and server

- Events start it (Wi-Fi joined, link opened), nothing polls. One attempt per Wi-Fi connection and address set, a lost
  server connection up to three. While 5555 is open, it does nothing.
- The app finds the port on the phone itself (`AdbPort.kt`): it tests which of the ports 32768 to 60999 are in use and
  sends adb's greeting to those; the one that demands TLS is taken. Other apps' listeners there get three greetings per
  attempt, in a long one another every 15 s; one that waits for a single connection could lose it. Ports from
  1024 that are announced get the same. From Android 27Q2 this may need the permission `USE_LOOPBACK_INTERFACE`. Android's mDNS search is only a hint: on a Pixel 8a
  (Android 17) the app found nothing with it for 2 minutes, while another host on the network saw the announcement and
  logged in. Why is not known; the emulator does not show it.
- `seen` in the answer says what the last attempt saw: how long it searched, how long one test of all ports took,
  ports in use, the port, adbd's properties as far as an app may read them, and after its end Android's mDNS view (`own`:
  ports announced with an address of this phone; other devices are only counted). With no port after 15 s, `now` returns with the likely
  reason, and the attempt goes on.
- A Wi-Fi network new to Android: the phone asks "Allow wireless debugging on this network?", at every connection until
  someone says "Always allow" (never while 5555 is open). The app waits 2 minutes. A yes after that can leave the port of
  Wireless debugging open with the setting off: `pebblectl adb-recovery now` puts that right while 5555 is closed,
  otherwise switch Wireless debugging on and off by hand.
- Developer options off: the app does nothing. USB debugging off: the recovery works all the same, but Wireless debugging
  stays on, as switching it off would end adb altogether, 5555 included. Whatever is on after an interrupted attempt
  goes off at the next event, also if someone switched it on by hand in between.
- Android forgets an adb key that was not used for 7 days. A login over Wireless debugging, so a recovery too, does not count
  as use, one on 5555 does. So a recovery sets `adb_allowed_connection_time` to 0 ("Disable adb authorization timeout"): no
  key expires any more, those of other computers included. Each stays good until it is removed on the phone (Wireless
  debugging, Paired devices, or "Revoke USB debugging authorizations" for all).
- "does not know this server's adb key" in the result: pair again. On the phone Developer options, Wireless debugging, "Pair
  device with pairing code"; while that window is open, as root here: `pebble-link-adb-pair`, the code on stdin. It finds the
  phone by its announcement if it is the only one in the home network that offers to be paired, otherwise give it the
  window's `address:port`. Not `adb pair`: that pairs the
  key of whoever runs the adb server on this host.
- The server believes no address: it dials only `adb.networks`, logs in only over TLS, and before it changes anything the
  other end must show the random number that the app sent over the link and that only the phone's adb shell can read.

What it exposes: port 5555 is open on every network the phone joins, for anybody who reaches it. A stranger can make the
phone ask "Allow USB debugging?", and whoever says yes there gives the phone away; without that yes or a paired key nobody
can log in. With USB debugging off the port of Wireless debugging stays open too, on the Wi-Fi networks allowed for it, over
TLS and for paired keys only. But 5555 is not encrypted: who sits between the phone and a host that is using it can read and take over that
session, so connect through the mesh, not over a foreign Wi-Fi. Android recognises an allowed Wi-Fi network by its name
alone. The permission lets the app change any secure setting, and an approved
app key can make this host dial `adb.networks`, no more. The same holds after a `tcpip 5555` by hand.

## Settings

`pebblectl settings` lists what the app knows. Others that the firmware syncs (`s_syncable_settings` in PebbleOS'
`settings_blob_db.c`) take raw bytes: `pebblectl settings speakerVolume=hex:32`. What is not in that list (Bluetooth
pairing, debug switches, text style, time source) is watch-only and needs patched firmware.

## Heart rate variability

    watch: 100 Hz green light -> time of every beat -> data logging (tag 0x485256) -> phone: raw store -> RMSSD per window -> one value per night -> Health Connect

Needs our PebbleOS build with the beat detector (`ppg_beats.c`, `activity_hrv.c`) and is off until a schedule is set:

    pebblectl hrv schedule continuous --start 23:00 --end 07:00    # the sensor stays on; no SpO2 in that time
    pebblectl hrv schedule windows --window 5 --every 15           # or: off
    pebblectl hrv measure 5 --wait                                 # one window now, with its quality
    pebblectl hrv measure 5 --raw --wait                           # with every sample of the sensor, at most 10 minutes
    pebblectl hrv show --start 7d                                  # windows with the reason where one does not count, nights, trend
    pebblectl hrv export FILE                                      # every beat; with --raw the samples: health data, keep it private
    pebblectl hrv rules minCoveredSeconds=200                      # recomputes every stored night

- **Order:** update the phone app before switching this on. An app without it confirms the records and drops them.
- The watch measures nothing off the wrist, on the charger, at low battery or with heart rate monitoring off. It keeps up
  to 256 KB for an absent phone, then stops measuring. The phone confirms after storing.
- **Why our own detector:** Goodix' library gives a smoothed value once a second, not one per beat, so its values add up
  to more than the time that passed. The first firmware logged those (record version 1): shown, never counted.
- A beat is the steepest rise of the pulse, timed between the samples on the sensor's sample counter, so intervals add up to
  the time that passed. Its quality is the likeness with the wearer's average pulse in percent; `minQuality` 90 decides.
- **How good it is:** against ECG on public wrist recordings, tuned on GalaxyPPG, then with the same settings on PPG-DaLiA.
  There 12 of 15 five-minute windows of sitting still count, with a median RMSSD error of 1.6 ms, at worst 3 ms. Of all
  391 windows with a usable ECG, sports included, 42 count: median 2.8 ms, a tenth of them off by more than 13 ms. On
  GalaxyPPG at rest the median is 2.3 ms for the Empatica E4 (4 of 55 off by more than 10 ms, at worst 49) and 5.7 ms for
  the Galaxy Watch at 25 Hz (7 of 39, at worst 79). Large errors at rest are
  always too high. In motion most windows do not count.
  Those are other sensors at 25 or 64 Hz on people awake: how it does on this watch at night, only a capture with
  `--raw` and a chest strap can tell.
- `Hrv.kt` holds the whole computation: artifacts after Lipponen & Tarvainen 2019 (compared with NeuroKit2 in the tests),
  differences only between neighbouring good beats, a window needs 240 of 300 s, a night 20 windows. A window whose
  intervals add up to more than its time, or with more beats than their length allows, never counts. A rhythm that looks
  irregular gives no value; that is a filter, not a diagnosis. Motion is stored but decides nothing yet.
- Health Connect gets one record per night, because readers average all records of a day. It needs
  `WRITE_HEART_RATE_VARIABILITY` (in `GRANTS`) and `pebblectl health-connect on`.
- Test: `e2e/run.py --hrv`, with images of that firmware.

## Voice

A double tap on a watch with our firmware talks to the voice assistant (`docs/voice-sophon-v2.md`, "The Pebble watch on
Sophon"). The app passes messages between the watch and `/v1/voice` and keeps nothing; the words of the reply it shows in a
notification of its own while the conversation runs (`Caption.kt`; channel "Reply on the watch as text"). The daemon passes them to
`voiceSocket`. A second connection next to the link, open only during a conversation, so commands go on meanwhile. The app
holds a wake lock for that time and needs no permission it does not have already; the phone's microphone is not used.

- When there is no conversation the watch says why: no internet, server not reachable, not allowed (key not approved, or a
  server without voice).
- Test: `e2e/run.py --voice` with `VOICE_PYTHON` and `VOICE_SOPHON` (header of `e2e/voice.py`).

## Workouts

Our PebbleOS build sends a workout with its real end and up to 8 pauses (session record version 5). Upstream's sends the
length without the pauses, so the end comes out too early. An app older than versionCode 7 reads the new end and
drops the pauses. The phone keeps pauses in the link's own database (`ExtraHealthStore.kt`), `pebblectl health` lists them,
and Health Connect gets them as segments of type pause between active ones.

    pebblectl workout-correct 2026-01-31T09:00 --end 2026-01-31T11:30 --pause 2026-01-31T10:00 2026-01-31T10:20    # shows the change
    pebblectl workout-correct ... --apply                                                                          # makes it

- It changes what is given, here and in Health Connect: `--end` and `--pause`, `--active-kcal N` (as the watch showed them)
  or `--estimate-calories`. The start has to match to the minute. `--end` without `--pause` removes the pauses.
- `--estimate-calories` applies the firmware's formula to the heart rate stored per minute. The result is marked
  (`caloriesEstimated`, and a note on the workout in Health Connect).
- The old Health Connect record is deleted by its start time, because health-kmp gives the records no id of ours.
- If a workout is delivered twice, the longer one wins with its pauses. So a longer copy undoes a
  correction to an earlier end here, while its session in Health Connect keeps the corrected end until a
  `resend`, which adds a second session: repeat the correction instead. A correction to a later end stays.
- Health Connect gets sessions in the order of their start. One that arrives after a later one needs
  `pebblectl health-connect resend`.
- **Calories:** the watch counts a workout's active calories from the heart rate. Health Connect gets them as active and total
  calories, one record for each part between pauses. The minutes count steps only and do not go there, so nothing counts twice;
  Gravel's own day adds what the workout has beyond its minutes. Without these records a reader shows Health Connect's guess
  for the time, the resting burn of an average person (65 kcal an hour).
- That needs two permissions, both in `GRANTS`. Without them everything else is still exported, `pebblectl status` names them
  under `missing`, and what is missing follows once they are there:

      adb shell pm grant com.davhau.pebblelink android.permission.health.WRITE_ACTIVE_CALORIES_BURNED
      adb shell pm grant com.davhau.pebblelink android.permission.health.WRITE_TOTAL_CALORIES_BURNED
      pebblectl health-connect on

- Health Connect's totals only count apps in its priority list (Health Connect, Data sources and priority, Activity). A
  permission granted over adb puts no app there; a restart of the phone does, but only while the list is empty and once
  the app has written activity data. The steps use the same list. OpenVitals keeps a total it once read until a record behind
  it changes, at most 7 days: after a change of the list, `pebblectl health-connect resend` makes it read again.
- An app older than versionCode 11 drops steps, calories and distance of an open workout, and the watch sends a workout
  once. Walks and runs stored by it keep a distance 100 times too small.
- Test: `e2e/run.py --workout`, with images of that firmware.

## Why a night was recorded as it was

Our firmware logs with every minute how it looked for sleep. `pebblectl health` has it as `sleep` of a minute, which
other firmware lacks: the change of the wrist angle every 5 s in degrees (`angleChanges`, 15 for more), whether the minute that
ended 4 minutes before counts as asleep, the minutes awake in a row, the length of the possible sleep and why it ended, and
whether the watch counts as worn (charger, off-wrist report, or still for hours).

    pebblectl health FILE --start 14h                       # health data: keep it private, delete it after use
    python3 tools/activity/sleep_replay.py FILE --minutes   # in the source tree of the watch's firmware

The replay lists every possible sleep with its end, and each minute where the source decides otherwise than the watch did.
The phone keeps these fields for a year in its own database (`SleepLogStore.kt`), outside Android's backup.
Test: `e2e/run.py --sleep-log`, with images of that firmware and its demo app.

## Changing the app

- Trying things out: `nix run .#pebble-link-apk.dev -- debug` (or `release`) at the root of the checkout. It keeps a gradle
  tree outside the sandbox (`android/dev.sh`), builds only what changed and prints the APK for `e2e/run.py --apk`.
- For the phone: raise `versionCode`, `nix build .#pebble-link-apk`, run the end-to-end test on that APK, land, then
  `pebblectl release-app` (next section); no deploy needed.
  A change in `android/link` continues from the prebuilt upstream tree (`pebble-link-apk.base`); a change to the patches,
  the lock or `android/link/build.gradle.kts` builds that again first. `pebble-link-apk.scratch` builds all in one go and
  must give the same APK, byte for byte.

## Releasing the app without a deploy

    pebblectl release-app [COMMIT]                    # default: main's tip; --sign-only leaves the phone alone

som (`release.nix`) checks that the commit is on GitHub's main, builds the attribute a deploy would sign, checks the APK,
signs it with the unit a deploy uses, and answers with the signed file; then the phone updates itself and the command
waits until it reports the new versionCode and the watch is connected. Asking again is safe and continues where it was.

- The caller chooses a commit of main and nothing else. Refused: another applicationId, another server address or
  certificate than the deployed one (that takes a deploy, with a raised versionCode), a lower versionCode, a used
  versionCode with other contents. The key stays in `android-apps-sign.service`.
- A deploy and a release give the same file. Whichever has the higher versionCode stays, so a deploy of an older commit
  does not bring the older app back. Bad version out: raise `versionCode` on the fix or the revert, as Android wants anyway.
- A release that cannot be signed is dropped, and the version before it stays. The deployed system's own app, or one that
  was signed before, makes the unit fail instead; what is served stays.
- What the server needs from a deploy (daemon, CLI, nginx) is not part of it: an app that needs a new server waits for one.
- Log: `journalctl -u 'pebble-release@*'` on som. Releases: `/nix/var/nix/gcroots/android-apps/pebble-link/<versionCode>`.

## Updating Gravel

In a clone: `git am` the patches on the new tag, `git format-patch` them back, change `gravel` and the hash in
`android/package.nix`, raise `versionCode`, refresh the lock (its header says how), run the end-to-end test. Patches that
upstream has by then drop out.
