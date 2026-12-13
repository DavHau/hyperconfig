# Headwind MDM on som (mdm.davhau.com)

Self-hosted Headwind MDM Community Edition for the family's phones, first
dad's Pixel 10a on GrapheneOS, with our own source-built agent signed with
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
| agent | hmdm-android v6.42 from source (gradle via mitm-cache lock), BASE_URL `https://mdm.davhau.com`, project path empty, no server prompt; secrets (hash secret, library key) added at signing on som, never in the store; signed on som with the `headwind-mdm-agent` keystore |
| APK download | `/files/<apk>` (Headwind's main-app URL, for later updates) only with the agent's request signature; first install: `/enroll/<random>.apk` while `headwind-mdm-enroll-window.service` runs (max 2 h, fresh name per window in `/run/headwind-mdm-enroll.url`, each request logged, `journalctl -t headwind_enroll`) |
| hashes | `https://mdm.davhau.com/agent.json` and `/var/lib/headwind-mdm/agent/agent.json`: package, device-admin component, version, APK SHA-256, signing-cert SHA-256 (hex + base64url) |
| config | configuration `agent-mode`: our agent as main app, not the launcher (GrapheneOS's launcher stays home), no kiosk, permissive, polling push; device `papa-pixel10a` on it |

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
| enroll `papa-pixel10a` (GrapheneOS, adb on dad's laptop) | `docs/grapheneos-phone-setup/` |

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
build) on `agent-mode`, installed silently on `papa-pixel10a`.

Who updates them afterwards (Android 14+ update ownership): the agent
installs as device owner without claiming update ownership, so F-Droid and
Aurora can update apps they install themselves; their own self-updates
(and updates of the MDM-installed apps by another store) may show a
confirmation prompt on the phone. Bumping the pin updates silently.

Ad hoc, in the admin UI (pocket-id, then `mdm-admin`): upload an APK under
Applications, add it to configuration `agent-mode` (or a new one), the
phones install it at their next sync. Note that `headwind-mdm-setup`
re-asserts on every start only what `server.nix` sets for the declared
configurations (main app, not launcher, no kiosk, permissive, polling,
device password, the pinned apps); everything else made in the UI stays.

Agent updates: bump `version`/`tag`/`hash` and `passthru.versionCode`
(the new APK's) in `agent/package.nix`,
refresh `agent/deps.json` (command in its header), deploy: the signing
unit publishes the new file and points the main app at it; phones update.

Server updates: bump `serverVersion` and the hashes in `server.nix` (WAR
and the matching `hmdm-<x.y>-install-ubuntu.zip`), run the check, deploy.
