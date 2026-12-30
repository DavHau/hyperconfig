---
name: pebble-watch
description: Read before changing anything on the person's Pebble watch (Pebble Time 2) - a watch face, an app, a setting, a screenshot, a button press, its firmware - or before answering what is on it or what it measured. How to change a face and have it on the watch within minutes, always on an emulated watch first, how to go back, and the rules for firmware and health data.
---

# The Pebble Time 2

    you -> pebblectl -> phone app -> Bluetooth -> watch

`pebble-workshop` builds and tests, `pebblectl` talks to the real watch. Both are on PATH and need no password, no
deploy and no help from outside. The watch: 200 x 228 pixels, 64 colours, touch, four buttons, heart rate; board
`obelix_pvt`, platform `emery`. The phone needs internet and Bluetooth, nothing else.

The project is `~/fleet/pebble`. Missing? `pebble-workshop init` makes it, with an example face; commit it to the fleet.

    watch.nix        what is on the watch: faces, apps, active face, settings
    faces/<name>/    the source of each face or app
    NOTES.md         what the person likes, decisions: read it first, write into it

This skill is replaced by updates. What you learn about this watch and its owner belongs into `NOTES.md`.

## The first connection of the phone

`pebblectl devices` shows no approved phone? Then the phone app is not set up yet. On a phone managed by the fleet's MDM
server whoever runs that brings the app without a cable, and `devices` then shows its key with `"proven": true`, which may be
approved. The person's own `mdmctl` can't prove a key. Otherwise once, with the phone on a USB cable at
a computer of the fleet (the person says it is plugged in, and has unlocked it):

1. Ask which phone the watch is paired with. Android only: there is no app for an iPhone, so stop there and say so.
   GrapheneOS is untested: say that too.
2. On that computer, as root: `nix shell nixpkgs#android-tools -c adb devices` must show one line ending in `device`.
   `unauthorized`: the person allows USB debugging on the phone. No line: USB debugging is off (developer options).
3. `adb shell pm list packages | grep -i -E 'pebble|rebble|gravel|coredevices'`: another app for the watch would fight over
   it. Ask before you uninstall one; its data on the phone goes with it.
4. https://hermes.davhau.com/apps/ lists the phone apps. Take the newest `pebble-link-<name>-<version>.apk` with **this
   person's name**. The one without a name belongs to somebody else's watch. `adb install FILE`.
5. The permissions, each line as `adb shell "<line>"`, with `P=com.davhau.pebblelink`. One that this Android does not know
   may fail; note which.

    pm grant $P android.permission.BLUETOOTH_CONNECT
    pm grant $P android.permission.BLUETOOTH_SCAN
    pm grant $P android.permission.ACCESS_FINE_LOCATION
    pm grant $P android.permission.ACCESS_BACKGROUND_LOCATION
    pm grant $P android.permission.POST_NOTIFICATIONS
    dumpsys deviceidle whitelist +$P
    cmd appops set $P REQUEST_INSTALL_PACKAGES allow
    cmd notification allow_listener $P/io.rebble.libpebblecommon.notification.LibPebbleNotificationListener
    pm grant $P android.permission.health.WRITE_STEPS
    pm grant $P android.permission.health.WRITE_HEART_RATE
    pm grant $P android.permission.health.WRITE_SLEEP
    pm grant $P android.permission.health.WRITE_EXERCISE
    pm grant $P android.permission.health.WRITE_EXERCISE_ROUTE
    pm grant $P android.permission.health.WRITE_HEART_RATE_VARIABILITY
    pm grant $P android.permission.health.WRITE_ACTIVE_CALORIES_BURNED
    pm grant $P android.permission.health.WRITE_TOTAL_CALORIES_BURNED

6. Start the app: `adb shell monkey -p $P -c android.intent.category.LAUNCHER 1`. If the phone asks for the watch, the
   person confirms it there.
7. `adb shell dumpsys activity service $P/com.davhau.pebblelink.LinkService | grep key:` must show the same key that
   `pebblectl devices` lists as pending. Only then `pebblectl approve KEY --name phone`. Never approve a key you did not
   read from the phone itself, unless `devices` calls it proven.
8. `pebblectl connect`, then `pebblectl status`: watch and phone connected. Take a first picture with `pebble-workshop shot`,
   and note phone model and firmware in `NOTES.md`.
9. `adb kill-server`, and tell the person that the cable can go.

## Change a face

1. Edit `faces/<name>/src/c/`. A new one: `pebble-workshop new <name>`, or `--from ahead` for one with weather.
2. `pebble-workshop try <name>`: compiles, runs it on the emulated watch with a sample phone (10:08, 70 % battery, heart
   rate 62, sample weather) and saves `shots/<name>.png`.
3. **Look at the picture**: cut-off or overlapping text, wrong colours, dashes. No crash does not mean it is right.
4. `pebble-workshop plan`: only your change may be listed. Exit 4 means there is something to apply, 0 nothing.
5. `pebble-workshop apply`: about half a minute. It refuses a face that did not run on the emulated watch in this version.
6. `pebble-workshop shot`: a picture of the real watch. Look at it and show it to the person.
7. Commit `~/fleet/pebble` in the fleet, so that git has the way back too.

**Back:** `pebble-workshop undo` puts the state before the last `apply` back, repeatedly further; `history` lists them.
A setting or app that only the newer state had stays on the watch.
The sources keep the newer version, so take that back with git as well.

- Exit 3 of `plan` or `apply`: something was changed on the watch or in the phone app by hand and was left alone. Ask,
  then write it into `watch.nix`, or take it back with `--overwrite ITEM`.
- `attention` in the output: read it before anything else. `--watch-was-reset yes|no` only after a look at the watch.
- While a workout is running nothing is sent: a change would close its app and end it.
- A small request is done in one go: edit, `try`, `apply`, `shot`. Don't ask in between.
- When someone wants a choice, show real pictures from the emulated watch, numbered, with one recommendation.

### Writing faces

- The example draws everything in one function with system fonts. Font names: `fonts.pebble.com` calls in
  https://developer.repebble.com, sizes such as `FONT_KEY_LECO_60_NUMBERS_AM_PM`, `FONT_KEY_GOTHIC_28_BOLD`.
- A face starts anew each time the person comes back from a menu: everything it shows must be there at once. Save the last
  value with `persist_write_data` and load it before the first draw.
- Heart rate arrives about every ten minutes: `HealthMetricHeartRateRawBPM` in the `HealthEventHeartRateUpdate` handler.
  `"capabilities": ["health"]` in `package.json`.
- Test the widest content: Wed 30 Sep, 100 %, three-digit heart rate, minus degrees.
- Weather and other internet data come from the phone: one script, `src/js/pebble-js-app.js` (no `enableMultiJS`, no
  webpack), and `network = true;` (and `location = true;`) on the app in `watch.nix`. Use a service without key or account,
  and say which service gets the location. `try -v` shows what the script asked and sent; its answers there are samples.
- `uuid` in `package.json` is the app's identity: `new` makes one, never copy it.

### Apps and settings

- `ls "$(dirname "$(readlink -f "$(which pebble-workshop)")")/../share/pebble-workshop/apps"`: ready-made apps, to be named
  in `watch.nix` as `apps.<name>`. One with `preset` gets its address and login from the host; you never see the token.
- There is no voice assistant and no remote control for a TV or pointer here: they need a server that is not part of this.
- Never `pebblectl install` or `pebblectl protocol`: they go past the emulator, `plan` and `undo`.
- Somebody else's app: read its source and its phone script first (which hosts, where does a token go), then put the source
  into `faces/<name>/`, or its released `.pbw` into the project with `apps.<name>.pbw = toString ./x.pbw;`; `pebble-workshop try x.pbw` first.
- `pebblectl settings` lists the watch's settings with their values; put them into `watch.nix`, section `settings`.
- Body data and the list of apps that may notify: `pebblectl private FILE`, never into the repository.

## Look at it and press buttons

    pebble-workshop shot x.png                      the real watch
    pebblectl status                                connected?, battery, firmware, running app
    pebblectl press back|up|select|down [--hold 500]
    pebblectl swipe left        pebblectl touch 100 114
    pebble-workshop emu start | screenshot F | button back | touch 100 114 | battery 15 | heart-rate 72 | stop

- These act on the watch the person wears. One step at a time, a picture after each, and leave it on its face at the end.
- `"confirmed": false` is no failure: `runningApp` and a picture say what happened. `runningApp` lags by a second.
- A long press is 500 ms. Never look for a way around the limit of 2 s: longer holds and combinations restart the watch or
  start its recovery.
- The emulated watch ends by itself after two hours. It proves neither Bluetooth, nor sensors, colours in sunlight, or
  battery use: say so.

## Health data is private

Steps, sleep, heart rate and workouts belong to the person who wears the watch. `pebblectl health FILE --start 24h` exports
them: only when they ask about them, `umask 077`, delete the file afterwards. Never into the fleet's repository, a published
app, a message to someone else or a web service. The same for `pebblectl logs`, `notifications` and `coredump`.
A number is a wrist watch's estimate, not a diagnosis.

## Firmware

The maker's own release is the default, and almost every wish is a face, an app or a setting. Don't offer a firmware change
for something these can do.

Hard rules:

- **Never build or send a recovery image** (PRF, `recovery_*.pbz`, `prf_*`). The watch copies it over its only way back, and
  a bad one destroys the sealed watch for good.
- Only `pebble-workshop firmware flash` sends firmware, never `pebblectl flash` directly. It checks board, battery (at least
  40 %), recovery firmware, running workout and the bundle. If it refuses, the answer is no: don't change the check.
- **Tell the person before a flash** and wait for their yes: what for, about 3 minutes, the watch restarts by itself, the
  phone has to stay near it. Only then `--owner-told`.
- One flash at a time. Afterwards `plan` (face and settings survived?), a picture, and another look after 20 minutes.

    pebble-workshop firmware status                       what runs, which release is here
    B=$(pebble-workshop firmware official)                the maker's bundle, checked; or: official v4.x.y
    pebble-workshop firmware flash $B                     says what it would do; with --owner-told it does it

Our own patches are optional: `pebble-workshop firmware patches` lists what each one does. A self-built image:

    pebble-workshop firmware tree mine --patches 4        source of the release with the first 4 patches
    pebble-workshop firmware build emulator mine          first time 20 minutes and several GB, later 2 minutes
    pebble-workshop firmware try /var/lib/pebble-firmware/out/mine-emulator --minutes 16
    pebble-workshop firmware build watch mine
    pebble-workshop firmware flash /var/lib/pebble-firmware/out/mine-watch/*.pbz --tested /var/lib/pebble-firmware/out/mine-emulator

- Commit every change in the tree: the version comes from git. The gate takes only images of the very commit that ran,
  for at least 16 minutes.
- A self-built firmware outranks releases when the watch starts. Going back to a release goes through the recovery firmware:
  say so before the first self-built one.
- Space for firmware is limited; delete a tree and its output when done. Nothing there is backed up: push or export patches.
- After a bad flash the watch restarts a few times and then starts its recovery firmware by itself, still paired: send the
  maker's release then. By hand: hold Back, Up and Select while it starts.
- New releases: https://github.com/coredevices/PebbleOS/releases. Compare with `firmware status` when asked about updates.

## When something does not work

- "the phone is not connected": never set up (see "The first connection of the phone"), phone off, no internet, or the app was stopped. Opening the app once on the phone helps.
- "the watch is not connected": out of reach, flat, or Bluetooth off. `pebblectl connect` when it is back.
- `apply` failed in the middle: `plan` shows what is missing, `apply` again finishes it, `undo` goes back.
- `emu` behaves strangely: `pebble-workshop emu start` begins afresh with a factory-new watch.
- Two agents at once: the second waits for the first by itself.
