# The Hermes phone apps (Android): our builds

Dave's phone runs these third-party Hermes clients. We build them from their
release tags with our patches, sign them with our own key and serve them
for Obtainium. Upstream's releases (signed by upstream) no longer install
over ours, nor ours over theirs, without an uninstall.

| app | package | source | base |
|---|---|---|---|
| Hermes Relay | `com.axiomlabs.hermesrelay.sideload` | github.com/Codename-11/hermes-relay | tag `android-v1.19.0`, flavor `sideload` |
| Hermes Mobile | `com.m57.hermescontrol` | github.com/Hy4ri/hermes-mobile | tag `v5.6.0` |
| Kyllene | `dev.herald.android` | github.com/Giton22/kyllene | tag `v0.24.0`, flavor `foss` |

## Where they come from

- `default.nix`: release builds in the Nix sandbox (gradle deps from the
  lock files `deps-<app>.json` through nixpkgs' mitm-cache; the Android
  SDK from androidenv, its own aapt2), UNSIGNED and zip-aligned; flake
  outputs `hyperhermes#hermes-mobile`, `#hermes-relay`, `#kyllene`.
- `../../modules/android-apps.nix` (on som, `machines/som/hermes-agents.nix`):
  `android-apps-sign.service` signs them with the shared clan vars
  generator `android-app-signing` (never in the store) and nginx serves
  them without sign-in at `https://hermes.davhau.com/apps/<app>-<version>.apk`,
  index `https://hermes.davhau.com/apps/`.
- Back up the key: `clan vars get som android-app-signing/keystore.p12`
  and `/password`. Without it the next build only installs after an
  uninstall, which drops the app's data.

## Obtainium

Add app -> URL `https://hermes.davhau.com/apps/`, override source type
**HTML**; in the additional options set "Filter APKs by regular
expression" to `hermes-mobile-.*\.apk` (one entry) or
`hermes-relay-.*\.apk` (the other). The version comes from the file name. Voice Unlock
(hyperconfig `modules/nixos/voice-gateway/android`, built with
`builder.nix` here, served from som next to these) is
`voice-unlock-.*\.apk`. Kyllene is `kyllene-.*\.apk`.
Replacing an upstream install needs an uninstall first (other signer);
sign in again afterwards.

## The patches

Shared cause, on the phone: Android destroys a backgrounded app's TCP
sockets seconds after it leaves the screen, so each brief switch costs a
`/api/auth/ws-ticket` + `/api/ws` upgrade + history reload, 3-6 s over
mobile data. The server side (`../../modules/dashboards/`) has no idle
timeout involved (1 h proxy timeouts, 20 s pings); it now gzips the
history reload (1-3 MB of JSON, two or three times per return).

- `hermes-relay-keep-composer-on-resume.patch`: the composer is gated on
  the gateway being Ready; the resume probe's "signed in, socket decides"
  verdict replaced Ready while the socket redialed. It now keeps Ready on
  the same route while the client is only redialing (a send waits for the
  dial; a failed dial still downgrades).
- `hermes-mobile-keep-socket-on-app-switch.patch`: `onStop` closed an
  idle socket at once and the text field was disabled until it was back.
  The socket now outlives the background for 60 s, a dropped one is
  redialed at once on return (no backoff wait), and the text field stays
  editable while reconnecting (only Send waits).
- `hermes-relay-unsigned-release.patch`: the release build type signs
  with nothing (upstream wants its CI keystore, or falls back to the debug
  key); the module signs. Hermes Mobile needs none since v4: its release
  build type signs with nothing upstream already.
- `hermes-mobile-queue-unpark-on-send.patch`,
  `hermes-relay-queue-unpark-on-send.patch`: messages a Stop paused stayed
  paused while the user went on writing in the chat. Their next message now
  releases them, oldest first (as in the desktop app,
  `../hermes-desktop/patches/desktop-queue-unpark-on-send.patch`).
- `hermes-mobile-assist-no-listen-for-apps.patch`: since v5.5.0 the assist
  entry starts the microphone without a tap, and other apps could open it.
  A request that Android marks as coming from an app now only opens Hermes.
  Lost: the gesture on systems that send it as a plain `ACTION_ASSIST` intent.
  Untested: whether an app can call the system's hidden `launchAssist()`,
  which looks like the user's gesture.
- `hermes-relay-queue-server-turn.patch`: a message queued behind a turn the
  server started was stuck, with no Resume, once the chat was left before that
  turn ended. It is now paused and saved, and shows Resume on return.

Upstream: not reported yet; ready-to-paste PR texts for the first two are in
infra-space's `~/.local/share/reminders/hermes-app-prs/`.

## Kyllene

The `foss` flavor, because upstream's GitHub APKs are the `full` one with
Google Play Services in it. Built without `-PreleasesRepo`, so it never asks
GitHub for updates; ours come through Obtainium. Its build checks that no
Play Services, Firebase or ML Kit class is in the APK.

`kyllene-harden.patch`, from our security review of the tag:

- The bridge to Kyllene's own Pebble app is removed: while no Pebble app it knows
  is installed, another app could get through it and start turns on the gateway
  (found by reading the code; we use Pebble Link).
- https only, and only the system's certificate authorities, not
  ones a user or a profile installed.
- Dictation goes through the gateway by default; on the device it can end up at
  Google's recognizer.

Gateways can be added without typing: "Import a backup" on its first page
reads a JSON file with their addresses and names (no sign-in in it), then each
one is signed in to once in the browser.

## Updating

Bump `version`, `tag` and `hash` in `default.nix` (a changed patch alone: the
last part of `version`, our patch level, or Obtainium offers no update), rebase the patches
(`git am` on the new tag, `git format-patch`; the ones without a mail
header: `git apply`, `git diff`), then refresh the locks.
The apps build from their own nixpkgs, the hyperhermes input
`nixpkgs-android-apps` (pinned by rev): the locks hold exactly what its
gradle fetches, so the nightly nixpkgs bump never touches them. To move
it, change the rev in `hyperhermes/flake.nix`, `nix flake update
hyperhermes` at the repo root, and re-record from `hyperhermes/`:
`nix build .#<app>.mitmCache.updateScript -o upd &&
NIXPKGS_ALLOW_UNFREE=1 ./upd` (`USE_BWRAP=0` where bwrap is missing; two
at once need different `mitmCachePort`s). A build with a stale lock fails
instead of downloading. That script runs the app's own gradle build as you,
with your home (without bwrap). For a source not to be trusted with that
(Kyllene), record in the Nix sandbox instead: `nix build
.#<app>.recordedDeps` always ends in a hash mismatch. The file it made stays in
the store; with the hash after `got:` copy it over `deps-<app>.json`:

    cp "$(nix-store --print-fixed-path sha256 "$(nix hash convert \
      --hash-algo sha256 --to nix32 <got>)" <app>-recorded-deps.json)" deps-<app>.json
