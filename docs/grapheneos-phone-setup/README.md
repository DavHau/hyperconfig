# GrapheneOS phone setup via a member's laptop (operator runbook)

Install official GrapheneOS (stable) on a family member's new Pixel and make
our own signed MDM agent its device owner, remotely: the phone is plugged
into the member's NixOS laptop, the operator drives it as root over the
member's Agave (`agave-member-run.sh`). The person only does the on-phone
steps of `anleitung-handy.md` (German, one page).

Nothing here changes the laptop's NixOS config: adb/fastboot come from the
laptop's own nixpkgs at runtime (`androidenv.androidPkgs.platform-tools`,
37.0.3 = the version https://grapheneos.org/install/cli pins; that page
requires fastboot >= 35.0.1), built with `--no-link` (no GC root). adb and
fastboot run as root, so no udev rules are needed. The adb server runs in the
transient unit `gos-adb-server`; long phases run in `gos-<phase>` units with
logs in `/root/grapheneos/log/<phase>.{log,rc}`, so nothing depends on the
ssh hop staying up.

| file | what |
|---|---|
| `scripts/gos-remote.sh` | operator side: ships the scripts (+ `$TMPDIR/gos-enroll.env`) to `/root/grapheneos/bin` and runs one phase |
| `scripts/gos-install.sh` | GrapheneOS CLI install, phases (below) |
| `scripts/gos-enroll.sh` | device-owner enrollment, phases (below) |
| `scripts/gos-common.sh` | shared helpers (tools, adb unit, detached phases) |
| `scripts/enroll.env.example` | template for the enrollment settings |
| `anleitung-handy.md` | the person's sheet (German) |

`gos-remote.sh` ships the scripts (+ env) as one `tar | gzip | base64` blob
(the runner nests it in more base64 layers in one argv string, capped at
128 KiB by the kernel: ~45 KB now, the per-file layout was ~126 KB). It ends
with the remote phase's exit status (the Agave hops
lose it otherwise; it prints `remote-exit=<rc>`) and keeps the last output
in `$TMPDIR/gos-remote.last`. Every phase can also run detached:
`R install start <phase>` then `R install wait <phase> 300` (repeat until
`phase=<phase> exit=<rc>`); use that whenever a step may outlast your
terminal's call limit (flash always, unlock/lock if the person is slow).

Defaults: instance 18, machine `computer-a`, device `stallion` (Pixel 10a);
override with `--instance/--machine` or `GOS_DEVICE`. Below, `R` stands for
`docs/grapheneos-phone-setup/scripts/gos-remote.sh` (run from a checkout of main).

## 0. Before (no phone needed)

```
R install tools               # adb/fastboot versions, adb unit up, "adb devices:" empty
R install status              # "release staged: <ver>", sha256 of the zip
```
If nothing is staged or a newer stable exists: `R install start prepare`, then
`R install wait prepare 300` until `phase=prepare exit=0` (2.4 GB download,
verification, extraction to `/root/grapheneos/stallion-install-<ver>/`).
prepare verifies `allowed_signers` against the ed25519 key pinned from the
GrapheneOS docs, then the zip with `ssh-keygen -Y verify ... -n "factory
images"`, and requires the success line naming ECDSA key
`SHA256:76bgcCAUVFSZK6VuQm/f1VyzoXGATL7R9ib+b8RIzDc`.

Fill the enrollment settings: `cp scripts/enroll.env.example $TMPDIR/gos-enroll.env`;
certificate hash and server are already filled in (check the hash against
`https://mdm.davhau.com/agent.json`); put in the device number, and as
`MDM_BASE_URL` the phone's own server if it has one. `AGENT_APK_SHA256` is
`apkSha256` from there. The APK URL is per enrollment: `ssh som.d systemctl start headwind-mdm-enroll-window`, then put
the URL from `/run/headwind-mdm-enroll.url` (root only, open 2 h) into
`AGENT_APK_URL`. `enroll fetch` refuses while URL or hash is `PLACEHOLDER`,
`enroll configure` without a device number.
Close the window after `verify`: `ssh som.d systemctl stop
headwind-mdm-enroll-window`.

## 1. Install (person did sheet part A, says "fertig, Handy hängt dran")

| step | command | expect | on failure |
|---|---|---|---|
| 1 | `R install to-fastboot` | `adb device authorized`, `phone in fastboot mode` | `unauthorized`: person ticks "Von diesem Computer immer zulassen" + taps "Erlauben". No device: cable (data cable, no hub), USB debugging on. Fallback without adb: person powers the phone off, holds **volume down** while pressing power until "Fastboot Mode" |
| 2 | `R install check` | `product=stallion unlocked=no ... unlock_ability=1`, `check passed` | `OEM unlocking is OFF`: person boots normally (power key on "Start"), connects to Wi-Fi (stock checks carrier lock online), toggles OEM unlocking, then step 1 again. `found 0`: cable / fwupd (the script stops `fwupd.service` and restarts it in cleanup) |
| 3 | tell the person "jetzt entsperren", then `R install unlock` | `bootloader unlocked (data wiped)` within 300 s | declined or timed out: rerun `unlock`. **Abort point:** before this nothing on the phone changed |
| 4 | `R install start flash`, then `R install wait flash 300` (repeat until done) | `flashed GrapheneOS <ver>`, `phase=flash exit=0` (~5-10 min) | person must not touch the phone. On error: read the log, rerun `start flash` (unlocked phone with half-flashed images just gets flashed again; the bootloader stays reachable) |
| 5 | "jetzt sperren", `R install lock` | `bootloader locked` | declined: rerun. Never lock without a successful flash: the script refuses unless `FLASHED` records the staged release AND this phone's fastboot serial |
| 6 | `R install boot` (refuses unless `unlocked=no`; `boot --unlocked` overrides) | phone boots; yellow screen ID starts with `d8f879d1` (full `d8f879d10419eddc9fcda6280718be763f6bf12299e1f72df3ea8ad8a8eb7f80`) | another ID: stop, do not enroll, reflash after unlocking |

Then the person runs the GrapheneOS setup wizard (sheet part C). Its own
screens are English only (GrapheneOS SetupWizard2 ships no translations; Wi-Fi
and PIN pages are Settings and follow the language): Welcome (language) ->
Wi-Fi -> Date and time -> Location services -> PIN/fingerprint -> Security
preview releases (Updater) -> Restore apps & data (Skip) -> Swipe gestures
(Skip) -> "You're all set now!" with "Disable OEM unlocking" checked -> Start.
There is no account step. Then USB debugging on again, prompt accepted.

## 2. Enrollment (person says "fertig, GrapheneOS läuft")

| step | command | expect | on failure |
|---|---|---|---|
| 1 | `R enroll preflight` | `screen stays on while on USB`, `device=stallion`, `verifiedbootstate=yellow flash.locked=1`, `dpm list-owners: no owners` (Android 17 prints nothing: `<empty>`), `no owner, no accounts, one user` | an account was added: person removes it (Settings > Passwords & accounts); if that fails, factory reset and redo the wizard (no reinstall needed). Extra user/private space: remove it |
| 2 | `R enroll fetch` | `sha256 <x>`, `signed by <cert>` | hash or cert mismatch: STOP, the published APK is not ours |
| 3 | `R enroll install` | `sha256 <x>`, `signed by <cert>` (verified again), `installed <version>` | mismatch: STOP, as in step 2 |
| 4 | `R enroll owner` | `Device Owner ... com.hmdm.launcher` in list-owners | "already some accounts": back to step 1; "not allowed ... already provisioned": factory reset needed (wizard again) |
| 5 | `R enroll configure` | `agent started`, `agent got its configuration from the server` (waits up to 120 s) | `server refused the agent`: device number not registered on the server, or the APK's request signature differs from the server's. `cannot reach`: phone offline or server down (the agent keeps retrying; rerun `verify` later). The agent reads `hmdm_init.json` (server URL + device number) from `Download/` on first start while its device id is empty |
| 6 | `R enroll verify` | device owner, agent running, `last server contact: configuration updated`, `home screen app:` not the agent, `screen timeout back to normal`; device shows on the server (lastUpdate set) | |
| 7 | `R install cleanup` | adb unit stopped, fwupd restarted | |

GrapheneOS's USB-C port default is "charging-only when locked": a screen lock
during enrollment drops adb. preflight/install/owner/configure set `svc power
stayon usb`; verify, `enroll cleanup` and any failing phase reset it
(`svc power stayon false`); the sheet also tells the person to keep the screen
unlocked. configure refuses a device number outside `[A-Za-z0-9._-]` or a
non-https URL, and removes `Download/hmdm_init.json` on any exit.

`R enroll all` runs 1-6 in one go once the settings are known. Finally the
person turns **USB debugging off** (sheet part D): GrapheneOS advises keeping
it off, as it exposes a privileged shell to anything the phone is plugged into.

Timing: prepare ~10 min (done ahead), install ~20 min incl. the person's
taps, wizard ~10 min, enrollment ~5 min.

## Rollback / abort

- Before `unlock`: nothing changed; unplug.
- After `unlock`, before `lock`: phone is wiped and unlocked; reflash
  (`start flash`) is always possible from fastboot.
- After `lock`: GrapheneOS installed and locked; a wrong device owner is undone
  only by a factory reset (Settings > System > Reset), then wizard + enrollment again.
- Back to stock: see "Replacing GrapheneOS with the stock OS" in the
  GrapheneOS CLI guide (`fastboot erase avb_custom_key` while unlocked).

## One-time grants possible only now (not done; "start simple")

Device owner can do most later from the server. Things that need adb or a
fresh phone, listed for later decisions:
- a second admin/owner app: none needed, ownership can move later with
  `transferOwnership` (the agent's `device_admin.xml` declares `<support-transfer-ownership/>`).
- `appops`/`pm grant` of adb-only permissions to the agent (e.g.
  `WRITE_SECURE_SETTINGS`, `android:get_usage_stats`); a device owner can
  already grant runtime permissions to itself and others.
- disallowing factory reset / safe boot / adding users and accounts from the
  start (user restrictions), set by the agent's policy rather than adb.

## Tested / not tested

Tested without a phone on the laptop: tools (adb 1.0.41 / 37.0.3,
fastboot 37.0.3-16887417, empty device lists, adb unit survives the ssh
session), `prepare` end to end with signature verification (and its rerun:
skips the download, verifies again), `enroll fetch` refusing placeholders,
exit status through the hops, cleanup.

Enrollment end to end on a headless AOSP emulator (Android 17 `default`
x86_64 image, no Google services, fresh `-wipe-data`): preflight, fetch
(sha256 + signer), install, owner, configure, verify, and reruns
(idempotent), with upstream hmdm-android 6.42 (not our build) against a local
Headwind server where the device number was registered: the agent read
`hmdm_init.json`, got its configuration and appeared on the server
(`lastUpdate` set); GrapheneOS's launcher stayed the home app. The
emulator has no bootloader, so preflight ran with `GOS_EMULATOR_TEST=1`,
which skips only the device/fingerprint/verified-boot checks (and lets
configure accept plain http) and refuses to run unless `ro.boot.qemu=1`.
gos-install.sh's control flow ran against a fake `fastboot`/`adb` (getvar
product/unlocked/serialno, get_unlock_ability 0/1, confirmation accepted,
declined, confirmed after fastboot returned an error, wrong product, no
device, flash-all success/failure, lock on another serial, boot refused while
unlocked). The wizard screens of sheet part C were checked against the
GrapheneOS SetupWizard2 / Updater / Settings / SystemUI sources (branch 17),
not on a GrapheneOS build (an emulator build needs ~300 GB and hours).

Not testable without the phone: the real bootloader (fastboot output on a
Pixel 10a, the unlock/lock screens, flash-all, the yellow boot screen),
verified-boot props on GrapheneOS, and our own signed agent build.
