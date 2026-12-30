# Headwind MDM on som (mdm.davhau.com)

Self-hosted Headwind MDM Community Edition for the family's phones, first
a Pixel 10a on GrapheneOS, with our own source-built agent signed with
our own key, so the device owner can later move to another app of ours
(`transferOwnership`) without a factory reset.

Code: `modules/nixos/headwind-mdm/` (server `server.nix`, agent signing
`agent-sign.nix`, agent build `agent/package.nix`, nginx rules `web.nix`,
test `test.nix`), som's settings `machines/som/headwind-mdm.nix`, the APK
package `modules/flake-parts/headwind-mdm.nix`
(`packages.headwind-mdm-agent-apk`), check `checks.x86_64-linux.headwind-mdm`.

## Design

| part | choice |
|---|---|
| server | Headwind MDM CE v7 7.06.1, upstream WAR + 7.06 shared-lib bundle pinned by hash, nixpkgs Tomcat 11 / JDK 21, own PostgreSQL 17 instance; uid `headwind-mdm` (1228); loopback ports 3342 (Tomcat), 3343 (PostgreSQL), gated to that uid (+ nginx for Tomcat) |
| state | ZFS `zroot/root/headwind-mdm` at `/var/lib/headwind-mdm`, quota 10G, clan state `headwind-mdm` (nightly borg) with `pg_dumpall` before each backup |
| admin UI | `https://mdm.davhau.com/` behind pocket-id (lan-front), then Headwind's login `mdm-admin` / `clan vars get som headwind-mdm/admin-password`; upstream `admin/admin` is overwritten at every start |
| device API | public without pocket-id: allowlist of method+path from the agent source (configuration, status report, notifications/long polling, files), 5 r/s per IP (burst 40), 16 connections, 2 MB bodies; `secure.enrollment=1`: configuration, push and file calls signed with `hash.secret` (clan vars); no devices created on demand: only pre-registered numbers enroll. Known gap (upstream): the status report `POST /rest/public/sync/info` is unsigned, so whoever knows a device number can spoof that device's reported info; the devicelog/deviceinfo plugin routes (unsigned upstream too) are not exposed |
| push | HTTPS long polling on the same vhost; MQTT broker off (no port 31000): long polling covers config pushes for a handful of phones |
| agent | hmdm-android v6.42 from source with our changes (`agent/package.nix`; gradle via mitm-cache lock), BASE_URL `https://mdm.davhau.com`, project path empty, no server prompt; secrets (hash secret, library key) added at signing on som, never in the store; signed on som with the `headwind-mdm-agent` keystore |
| APK download | `/files/<apk>` (Headwind's main-app URL, for later updates) only with the agent's request signature; first install: `/enroll/<random>.apk` while `headwind-mdm-enroll-window.service` runs (max 2 h, fresh name per window in `/run/headwind-mdm-enroll.url`, each request logged, `journalctl -t headwind_enroll`) |
| hashes | `https://mdm.davhau.com/agent.json` and `/var/lib/headwind-mdm/agent/agent.json`: package, device-admin component, version, APK SHA-256, signing-cert SHA-256 (hex + base64url) |
| config | configuration `agent-mode`: our agent as main app, not the launcher (GrapheneOS's launcher stays home), no kiosk, permissive, polling push; no phone is on it at the moment |

Device owner component: `com.hmdm.launcher/.AdminReceiver`
(`adb shell dpm set-device-owner com.hmdm.launcher/.AdminReceiver`).
App label on the phone: "MDM Agent".

## Never rotate

- `headwind-mdm-agent` (the signing keystore): Android only updates an
  app signed with the same key, and a device owner app cannot be
  uninstalled. A new key = factory reset of every enrolled phone. Back it
  up with the rest of clan vars; never `clan vars generate --regenerate`
  it.
- `headwind-mdm/hash-secret`: built into every installed agent; a new one
  locks out enrolled phones until they get an agent signed with it, which
  they cannot download (the download is signed with the old one).

## Status

| step | status |
|---|---|
| server module, agent build, signing, nginx split, enroll window | landed |
| container test (`checks.headwind-mdm`) | green: gate, vars login, signed device API, APK gate, enroll window, no signature leak in logs, loopback gates |
| clan vars `headwind-mdm`, `headwind-mdm-agent` generated | done (signing cert SHA-256 `85613464fa60fa9d4210ee5116d1a95a8ad1e42977c4b056ab73c428151da67e`, `vars/per-machine/som/headwind-mdm-agent/cert-sha256/value`) |
| independent security review | three rounds; findings fixed (see commit body) |
| deploy som; `mdm.davhau.com` resolves publicly, cert issued | parent |
| end-to-end enrollment against the live server (Android 17 emulator, test number, our signed APK from the enroll window) | done: owner set, label "MDM Agent", config fetched, AOSP launcher stays home, push `configUpdated` via `POST /rest/private/push` reached the agent in ~1 s (long polling) |
| enroll `papa-pixel10a` (GrapheneOS, adb on a laptop) | done, `docs/grapheneos-phone-setup/`; moved to its owner's own server since ("His own server") |

## Enrolling a phone

1. Add it: `hyper.headwindMdm.devices.<number> = { configuration = "agent-mode"; };`
   in `machines/som/headwind-mdm.nix`, deploy som.
2. `ssh som.d systemctl start headwind-mdm-enroll-window` (open 2 h), the
   URL (fresh per window) is in `/run/headwind-mdm-enroll.url` on som.
3. On the freshly set-up phone (no accounts), from the laptop it is
   plugged into: `docs/grapheneos-phone-setup/` (`gos-enroll.sh`, phases
   preflight fetch install owner configure verify; settings in
   `scripts/enroll.env.example`, `AGENT_APK_URL` = that URL). It downloads
   the URL, checks SHA-256 and signing cert against the values in
   `enroll.env` (copied from `/agent.json`),
   `adb install`, `dpm set-device-owner com.hmdm.launcher/.AdminReceiver`,
   pushes `{"com.hmdm.BASE_URL": ..., "com.hmdm.DEVICE_ID": "<number>"}` as
   `/sdcard/Download/hmdm_init.json` (read once on the first start, removed
   after), starts the agent and waits for its "Configuration updated".
4. `ssh som.d systemctl stop headwind-mdm-enroll-window`.

## Apps and policies later

Pinned apps are declarative: `hyper.headwindMdm.apps.<package>` (official
URL, APK SHA-256, signing-cert SHA-256; fetched and checked with
apksigner/aapt2 at build time; data in
`modules/nixos/headwind-mdm/apps.nix`) and
`configurations.<name>.apps = [ "<package>" ... ]`. headwind-mdm-setup
copies the APKs to `files/<package>_<versionCode>.apk`, upserts each as
the app's latest version, links it to the configuration as "install" and
queues a `configUpdated` push for its phones when a link changed. Bump =
new versionCode/url/sha256 from F-Droid's signed index, deploy. On som:
F-Droid (`org.fdroid.fdroid`) and Aurora Store (`com.aurora.store`, F-Droid's
build) on `agent-mode`, installed silently.

Who updates them afterwards (Android 14+ update ownership): the agent
installs as device owner without claiming update ownership, so F-Droid and
Aurora can update apps they install themselves; their own self-updates
(and updates of the MDM-installed apps by another store) may show a
confirmation prompt on the phone. Bumping the pin updates silently.

## An app this host signs, and what `mdmctl` can do

`hyper.headwindMdm.signedApps.<package>` takes the newest APK out of
`/var/lib/android-apps` at runtime (signer, package name and JSON assets
checked) and hands it to the configurations that list it. No deploy per
release: a path unit runs when the directory changes. The agent never
installs an older versionCode, so an app that updates itself is no conflict.

`configurations.<name>.reportApps` names packages the phone should report as
present. The agent never sends the list of all apps, only packages named in
its configuration.

As root on som, `mdmctl` (`mdmctl --help`): `status`, `sync`, `start`,
`expect`/`forget` (a token for one phone), `screen` (opens a settings page for
the person to decide on) and `uninstall --person-agreed`. Nothing in it locks
or wipes a phone. What `status` shows is the phone's own report, which is
unsigned (known gap above): somebody who knows the number can forge it.

What a device owner cannot do on Android 17, so the person has to: the battery
exemption, notification access, permission for an app to install apps, and
Bluetooth pairing. Runtime permissions are granted by the agent after each
install: all that the app asks for, and the person cannot take them away in
the settings. `configurations.<name>.permissions.<package>` limits that to a
list and leaves the rest to the person. It needs an agent that knows it
(versionCode 16421), so the evaluation refuses a phone with an older one.
Update the agent first, and move a phone to such a configuration only when
`mdmctl status` shows the new agent on it: the old one installs apps before it
updates itself, and can grant them everything. The configuration's app
permissions become "ask all" with it, also for the agent's own location, and
stay that when the option goes.

## Who can manage papa-pixel10a

Its owner's own Agave (the space `agave-roman`), with a server of its own there
("His own server" below): `mdmctl` for this phone only, with status, sync, start,
screen, install an APK, remove, uninstall (the boundary: `phone-service.nix`;
`journalctl -t headwind-mdm-phone` in the space).

`devices.<number>.space` (`phone-access.nix`) gives a space the same `mdmctl`
for one phone on som's server; his was there first. The phone then has a
configuration of its own, `phone-<number>`, a copy of the declared one, and
Dave's side keeps its access. Before you declare a new package for such a phone,
look for it in `installedFromHere` of its owner's `mdmctl status`: the declared
permissions go by name, not by signer.

### His own server

`own-server.nix`: a Headwind server in his Agave's space with its own
database, at its own name. som keeps the TLS front (no admin UI there, nobody
has its admin password) and the signing of the agent. His `mdmctl` and skill
stay the same. What root on som can still do: enter the space, read the
phone's traffic at the TLS front, read the nightly copy of his database, and
sign an agent. Both servers share the hash secret, because it is built into the
installed agent: the space's root can sign requests for every phone with this
agent. Enroll no other person's phone here before it has an agent with a
secret of its own.

The move, one deploy each, no factory reset. Go on only when the check is good:

1. `ownServers.<number>`: his server runs. Check in the space:
   `systemctl is-active headwind-mdm-setup` within a few minutes (it starts after
   the deploy has returned); and from outside:
   `https://<his host>/rest/public/sync/configuration/<number>` answers 200 or
   403, not 502 (then nginx doesn't reach it).
2. `devices.<number>.moveTo = "https://<his host>"`, then `mdmctl sync
   <number>`. The phone goes only if his server answers with a configuration
   for it, else it stays here. Then its owner restarts the phone: until then it
   still asks this server for messages. Check, as root on som: `systemd-run -M
   <space> --pipe --wait --uid=<user> -E
   MDMCTL_SOCKET=/run/headwind-mdm-phone/<number>.sock
   /run/current-system/sw/bin/mdmctl status` shows a report newer than the
   restart. Without one don't go on: his `mdmctl` would talk to a server that
   doesn't have the phone.
3. `ownServers.<number>.active = true`, and for `devices.<number>`
   `space = null` with `ownConfiguration = true` (`moveTo` needs it):
   his `mdmctl` uses his server. Check there: `mdmctl sync`, then `mdmctl
   status` with `waiting` 0 and a new report.
4. Take `devices.<number>` away and put the number into `removedDevices`: this
   server refuses the phone.

papa-pixel10a is past step 4. If it is ever reset, enroll it with
`MDM_BASE_URL` = his host; the APK and its hashes still come from som.

Way back before step 4: `devices.<number>.moveTo = null` and
`ownServers.<number>.moveTo = "https://mdm.davhau.com"`; the deploy tells
the phone by itself. Then restart the phone. After step 3 also, once the phone reports here: `active =
false` and `space` as before, or his `mdmctl` talks to the server without the
phone. `space` needs `phone-access.nix`, whose import went from som with step 3:
revert that commit and set the two `moveTo` as above. After step 4 first declare
the device here again and take its number out of `removedDevices` (for
papa-pixel10a: revert the commit that did step 4, it also took away his
configuration `agent-mode-watch`).

The watch app stays installed with its permissions, but nobody updates it by
itself any more: his server doesn't know it, and the app may not install its own
updates before its owner allows that (`pebblectl status` in the space then lists
"install permission" under `missing`). Without a tap, his agent does it:
`pebblectl release-app --sign-only --output F.apk`, then `mdmctl install F.apk`.
Or he allows it once (`mdmctl screen com.davhau.pebblelink updates`), then
`pebblectl release-app` is enough. A permission that a newer version adds is his
to grant.

Apps that he installed through `mdmctl` before the move
stay on the phone, too, but `remove` there doesn't know them; `uninstall` does.

Nightly backup: `headwind-mdm-backup-<number>` on som writes
`/var/backup/headwind-mdm/<number>/state.tar` (`dump/all.sql` from pg_dumpall,
`work/files`). A restore has not been tried. Without one the server starts
empty and registers the phone again by itself: same number and hash secret, so
the phone stays managed; lost are his apps' entries there.

## Pebble watch app

For a phone on som's server; none has the app at the moment, and the one phone
that got it this way has moved (updates there: "His own server"). It needs a
configuration with `signedApps."com.davhau.pebblelink"`, `permissions` and
`reportApps`, last seen as `agent-mode-watch` in the history of
`machines/som/headwind-mdm.nix`, `devices.<number>.configuration` and a deploy.
As root on som, with `P=com.davhau.pebblelink` and `N=<device number>`:

1. `mdmctl sync $N`, then `mdmctl status $N` until its last report is newer
   than that: only then `present` says whether another Pebble app is there.
   Settle that before the phone gets the configuration: beside an app with the
   same provider or permissions and another signer (`coredevices.coreapp`)
   Android refuses ours. Ask its owner before
   `mdmctl uninstall $N <package> --person-agreed`. If the install was refused
   already, the agent skips the app at every later sync, also when the other
   one is gone, until it gets the message `clearDownloadHistory`; then one
   `mdmctl sync $N`.
2. Wait until `managed.$P.installed` is the version in `wanted`.
3. `mdmctl expect $N $P` prints a hash; `pebblectl-roman expect <hash>`.
4. `mdmctl start $N $P` opens the app. `pebblectl-roman devices` then lists its
   key with `"proven": true`: only this phone was given the token. Approve that
   key, never one with `false`: the APK is a public download.
5. `mdmctl forget $N $P`, then `mdmctl screen $N $P battery` and
   `mdmctl screen $N $P notifications --listener
   io.rebble.libpebblecommon.notification.LibPebbleNotificationListener`,
   each while the person looks at the phone. Both wait for `waiting: 0` in
   `mdmctl status`: the agent can go to the home screen at the end of a
   configuration update, installs included, which would cover them.
6. `pebblectl-roman connect`, `pebblectl-roman status`.

What the token does not prove: other apps on that phone can read it while it
is set, and whoever has the agent's request signature and the device number
can fetch the configuration. Two pending keys with it: none is `proven`; then
compare the digits in the app's notification. An app that reads the token and
knocks before the watch app does would be the only one, so after `approve`
check that `connected` in `pebblectl-roman devices` fills; if it stays empty
while the app is open, it was the wrong key: `pebblectl-roman revoke <key>`.

Test: `modules/nixos/headwind-mdm/e2e/watch.py` (emulated Android 17 phone and
watch, by hand, not in the flake checks). It and `move.py` need the units of a
som that declares such a configuration.

Ad hoc, in the admin UI (pocket-id, then `mdm-admin`): upload an APK under
Applications, add it to configuration `agent-mode` (or a new one), the
phones install it at their next sync. Note that `headwind-mdm-setup`
re-asserts on every start only what `server.nix` sets for the declared
configurations (main app, not launcher, no kiosk, permissive, polling,
device password, the pinned apps); everything else made in the UI stays.

Agent updates: bump `upstream`/`version`/`hash` and `versionCode`
(upstream's or, for a change of ours, higher) in `agent/package.nix`,
refresh `agent/deps.json` (command in its header), deploy: the signing
unit publishes the new file and points the main app at it; phones update
silently at their next configuration update. Same signing key and hash secret,
so device owner, device number and settings stay; nobody enrolls again.

Server updates: bump `serverVersion` and the hashes in `server.nix` (WAR
and the matching `hmdm-<x.y>-install-ubuntu.zip`), run the check, deploy.
