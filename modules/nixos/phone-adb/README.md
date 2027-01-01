# Phone adb: adb that comes back by itself

`adb tcpip 5555` ends with every restart of a phone, and a phone's address changes. This Android app, paired once with the
phone's own adb, opens port 5555 again after each restart without any computer, and keeps one outgoing TLS connection to
our server. Whoever is allowed to use the server's end runs plain adb there, over Wi-Fi or mobile data, without a mesh.

    agent: adb -> adb.sock -> phone_adbd.py -> nginx (TLS) <- phone app -> 127.0.0.1:5555 on the phone (adbd)

## Using it

    phoneadb status              # JSON: connected and since when, adb open, what somebody has to do on the phone
    phoneadb connect             # prints the serial
    adb -s "$(phoneadb connect)" shell

- `personMustDo` says in one sentence what only the person at the phone can do, otherwise it is null. The app shows
  the same in a notification.
- `connect` uses the caller's own adb key. The first time the phone asks "Allow USB debugging?"; someone taps "Always allow"
  there. The phone has to be unlocked for that.
- An app may replace itself: `adb install` of Phone adb through its own tunnel works, but the tunnel ends before adb hears the
  result. Look at `version` in the status.
- `phoneadb adb shell` (`push`, `install`, ...) saves the serial. scrcpy: `scrcpy -s "$(phoneadb connect)"`.
- For root on the server: `phoneadb-<person>`, which keeps an adb server of its own that only root reaches. In a space `phoneadb`
  does the same for its one account (`~/.android/phoneadb`). Both servers leave USB devices and emulators to others
  (`ADB_USB=0`, `ADB_EMU=0`); root's ends with each restart of the instance's service. The infra agent uses the usual adb server, which listens on a port:
  whoever else has an account in its container can use the phone while the agent does.

## Setting up a phone

1. Install the app (`https://hermes.davhau.com/apps/`, the file with the person's name: each one knows only its own server).
   GrapheneOS: leave the app its Network permission.
2. Open it and follow the text. It asks for notifications, then opens the developer options: switch on "Wireless debugging",
   choose "Always allow" for the network, open it, tap "Pair device with pairing code", pull down the notifications and
   type the code into the app's one. (Android closes the window with the code when another app comes to the front, therefore
   a notification.) The rest it does itself: it gives itself the permission for the settings and the battery exemption,
   ends the expiry of adb keys, switches USB debugging on, opens 5555, switches Wireless debugging off.
3. On the server: `phoneadb status` lists the phone's key under `pending`; compare it with the one in the app, then
   `phoneadb approve <key>`. Once per installation.

Another person: an instance (`hyper.phoneAdb.instances.<person>` with `uid`, `host` and, for an agent in a space, `space`),
its vars, a deploy, an installation. In a space the agent also gets `skill/`, the rules for somebody's private phone.

On a phone managed by our MDM (`docs/headwind-mdm.md`) step 1 needs no browser: `mdmctl install` of the same file, by the person's own
agent. That grants no permission: notifications are asked for by the app, and GrapheneOS's Network permission is on for a new
app unless somebody takes it away. So nothing of it is fixed by policy, and the person can take back both. The agent app sets no restriction on developer options or
debugging; only the column `restrictions` of the phone's configuration could (`no_debugging_features`), which our setup leaves empty.

**The key under `pending` proves nothing.** The app file is public, so anybody can have a key listed there. The proof is the 16 digits
at the bottom of the person's app, which they tell over a way that is surely theirs, without having been shown ours first.

## What the app does after a restart

- Android starts it after the first unlock. Once the phone is on Wi-Fi it switches Wireless debugging on, finds its port,
  logs in with its key, runs `tcpip:5555`, checks that adbd has that port, and switches Wireless debugging off. After that adb
  works on mobile data too. In the emulator 12 to 13 s after the unlock.
- Events start it: start, Wi-Fi joined, a change of the three settings involved. A failed attempt is repeated after 20 s,
  2 and 10 minutes, then with the next Wi-Fi connection, every hour (once a day where Android would ask) or by "Try again". While 5555 is open it does nothing.
- **"Open" means: adbd has port 5555.** The app holds an idle connection to it, and adb's shell has looked up whose the other end is.
  When it ends (adbd or the app restarts), the tunnel stops until that is checked again. This too needs Wi-Fi: after an update of the
  app or a crash away from Wi-Fi, adb waits until the phone is on Wi-Fi.
- **Without Wi-Fi nothing can be opened:** Android has Wireless debugging only there. `state` is `no-wifi` until then.
- A Wi-Fi network new to Android: it asks "Allow wireless debugging on this network?", and `personMustDo` says so. After
  "Always allow" the app goes on, for 2 minutes at once, later at its next look, at most 10 minutes on.
- Finding the port, and why not by mDNS: `AdbPort.kt`. It greets every listening port from 32768 up on the phone, a few
  times at most. Wrong pairing codes count: Android closes its window after several.
- USB debugging has to stay on, or adbd ends together with Wireless debugging. The app switches it on.
- The tunnel is for bytes only. The server pings every 4 minutes, which wakes a dozing phone; an alarm every 10 minutes notices
  silence. After a loss it tries every 3 s for up to 5 minutes, then ever more rarely, at least every 10 minutes (`Retry.kt`).

## Who can do what

- **Two keys.** The app's key for the server only opens the tunnel; it has to be approved there. Inside it, adbd asks
  for an adb key that the phone knows. A server that lies can offer bytes to adbd, no more. The app does not offer to let a key in
  by itself: it could (its adb session may write files of the shell), but that would be a silent way in.
- **On the server** the two sockets belong to the instance's user in 0700 directories and are handed to one agent. Other
  accounts, containers and instances do not reach them. **Root on the server can**, and it can read and take over a
  session: TLS ends at nginx, and adb on 5555 has no encryption of its own. Root are the server's admins and the two agents that deploy
  it (the infra agent, the Agave with the fleet role), for every instance, one in somebody's space included. The person has to know that before they pair.
- **In somebody's Agave every member uses the same agent**, in one conversation that all of them can read. So whoever the owner invites can
  ask it for something on the phone and read what it found. Only the agent's rules (`skill/`: the owner alone says yes) stand against that.
- **On the way** it is TLS 1.3 with a pinned certificate. No CA can stand in.
- **The app's keys** are made in the Android Keystore and cannot be read out; the app has no backup. The adb key gives
  shell rights on this phone to whoever can use it. The app itself runs only the fixed commands in `Recovery.kt`, and nothing from the
  server or another app gets into them. Only its launcher screen is exported.
- **Another app on the phone** can listen on 5555 before adbd does and pass a login on, as adb's login there is not bound to the
  connection. So the app never logs in on 5555, only over TLS, and lets the agent's login through only while adbd is known to have the
  port. Such an app can still keep adb closed; `lastRecovery` then says that another app uses the port, or that it did not open.
  An app that somebody gave the permission `DUMP` over adb can deceive this check.
- **The permission** `WRITE_SECURE_SETTINGS` allows an app to change any secure setting. This one writes three:
  Wireless debugging, USB debugging, the expiry of adb keys.
- **Port 5555 is open on every network the phone joins.** adb cannot be told to listen on the phone itself only: that takes the property
  `service.adb.listen_addrs`, which adb's shell may not set (Android 17's `property_contexts` and `shell.te`). A stranger
  in the same network can make the phone ask "Allow USB debugging?", and whoever says yes gives the phone away. Without that yes or a known
  key nobody gets in. Whoever uses 5555 directly over a foreign network can be overheard; through the tunnel not.
- **No adb key expires any more** on this phone (`adb_allowed_connection_time` 0), those of other computers included. Without that
  the app's own key would be gone after 7 days. "Revoke USB debugging authorizations" removes all, then pair again.
- **Off:** the switch in the app ends the tunnel, closes 5555 and stops everything; a restart changes nothing about that. Without Wi-Fi
  the port stays open until the next restart, and the app says so. Whoever answers "Allow" to Android's old question about the network after
  that opens the port of Wireless debugging: switch it on and off once. USB debugging stays as it is. Uninstalling the app leaves 5555 open until the next restart: switch off first.
- A lost phone: `phoneadb revoke <key>` cuts it off from the server.

Two apps that both switch Wireless debugging get in each other's way: where Gravel's recovery is on (../pebble-link),
switch it off first (`pebblectl adb-recovery off`).

## Changing it

- App: platform APIs only, and the Java part of [spake2-java](https://github.com/MuntashirAkon/spake2-java) (LGPL-3.0) for the
  pairing, compiled from source. `Adb.kt` speaks the little of adb's protocol that is needed. Raise `versionCode` in
  `android/package.nix` with every build for a phone.
- `targetSdk` stays at 36 until somebody has looked at 37: from there on Android wants a permission of its own for addresses
  in the phone's own network, and at home the server is in it.
- Checks: `phone-adb` (server, two instances, VM), `phone-adb-space` (handed to a space, VM), `phone-adb-app-units`. By hand, before a release, the whole
  way on an emulated Android 17 phone: `e2e/run.py` (its header says how; the emulator is the one of ../pebble-link).
- Not covered by any of them: GrapheneOS, real Wi-Fi and mobile networks, a night of doze.
