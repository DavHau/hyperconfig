# Optional patches for PebbleOS v4.48.4

The maker's own release is the default, and it is enough for faces, apps and settings. Each patch needs
the ones before it: `pebble-workshop firmware tree NAME --patches N` takes the first N.

| N | what changes | without it |
|---|---|---|
| 1 | Back on the watchface opens Health when nothing is pinned to the bottom of the face | Back does nothing there |
| 2 | the watch can record every heart beat interval in chosen hours and send them to the phone (`pebblectl hrv`); off until a schedule is set | no heart rate variability |
| 3 | the beats for 2 are found by our own detector; the sensor maker's values do not add up to the time that passed. Take 2 and 3 together or neither | values of 2 that must not be trusted |
| 4 | a workout goes on when its app is closed, resumes after a restart, and reaches the phone with its real end and pauses | a workout ends an hour after its app was left |

- 2 and 3 need the phone app of this link, and that app updated first: another one confirms the records and drops them.
- They ran for days on one Pebble Time 2. The emulator does not prove sensors, Bluetooth or power use.
- A self-built firmware outranks every release when the watch starts. Going back to a release goes through the
  recovery firmware: possible, but one more step than between releases.
- A new release needs the patches moved to it: `git am` them on its tag, build, `firmware try`, compare.
- They change open source code (Apache 2.0) of https://github.com/coredevices/PebbleOS.
