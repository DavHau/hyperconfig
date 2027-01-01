# Nuvio on the TV and phone: one add-on per person

NuvioTV (github.com/NuvioMedia/NuvioTV, GPL-3.0) on the TCL C755
(Android 14, 32-bit: `app-full-armeabi-v7a-release.apk`), installed with
`adb install --user 0` through the TV skill script
(`fleet-change-delegation/scripts/tv-adb.sh`). Version 1.1.1 (versionCode
1081), APK sha256 `66692cda6435dbc84ce7ca0f7af645ef2b925aa9ebcc865d13d123a8b11e2222`,
signing certificate SHA-256
`1cba06fbdf978d0e3f9ad58de6ba3d69e24a948384adde3aed95451e830e5210`
(CN=NuvioTV). Nuvio updates itself (it holds
UPDATE_PACKAGES_WITHOUT_USER_ACTION): a later APK must carry the same
certificate. No Nuvio account ("Continue without account"), "Essential"
settings mode.

## One address per person (`modules/nixos/nuvio-addon`)

Every pocket-id account gets its own add-on address,
`https://tv.davhau.com/<code>` (12 characters, a-z and 2-9 without i, l,
o), shown on **https://webtor.davhau.com/setup/** (behind pocket-id: the
page for friends, with install steps, a copy button, a QR code and an
"Open in Nuvio" link). That one address is all a person adds. It serves:

- Webtor's streams: the vault first, then the indexer results (see
  "How a stream reads" below);
- the AI dubs (`<Language> dub (AI)`, started with the "Dub (AI)" button
  on webtor.davhau.com, `docs/ai-dubbing.md`);
- subtitles: `Thai (AI)` first, then English (the AI add-on's and
  OpenSubtitles'), then OpenSubtitles' other languages;
- catalogs: the two "Vault" rows and Cinemeta's (Popular, New,
  Featured; search through Popular), and Cinemeta's details pages.

The add-on is named **Webtor** (option `hyper.nuvioAddon.addonName`; it was
"Dave's films", which read as if it were only the vault). The manifest id
stays `com.davhau.nuvio`, so an installed add-on renames itself at the
next cold start of the app (see "Manifest changes" below; NuvioMobile
likewise); a phone signed in to Nuvio sync may keep the old name until the
add-on is renamed there or reinstalled. A second add-on on the same
address, **Local torrent** (`<code>/local`), lists the same releases for
the device's own torrent engine ("The two ways to stream").

### How a stream reads in Nuvio

Nuvio shows a stream's `name` in bold, its `description` (else `title`)
below, the add-on's name beside it (TV) or as a group header (phone), and a
size chip from `behaviorHints.videoSize`. It does not parse, sort or filter
plain add-on streams by quality (those settings are for debrid results
only); the user's own auto-play regex and badge rules read name and
description. So the add-on (`core.present_stream`) sends:

| field | vault row | search row |
|---|---|---|
| name | `Vault · 4K DV HDR Remux` | `bitmagnet · 4K HDR` (`⚡ ` when already on som) |
| description | release name, then `💾 64.3 GB · ~55 Mbit/s` | release name, then `💾 7.4 GB · ~6.4 Mbit/s · 👤 233` |
| videoSize | the played file (largest video or the episode's) | the torrent's size |

Webtor's other rows keep their marker: `⭐ ⚡ Library · 1080p` (the person's
Webtor library), `P2P · ...` / `RD · ...` for streams som does not serve.

The labels are Webtor Discover's chips (resolution, DV/HDR, Remux: Go
`releaseLabel` in `web-ui-vault-labels.patch`); "2160p" reads "4K".
The bitrate is size x 8 / Cinemeta's runtime, hence `~`; it is left out
without a runtime and for season packs (one episode's runtime). Webtor's
media probe (exact bit rate) is not used: it runs only when a file is
played in the browser and is not stored.

The TV installs Cinemeta and OpenSubtitles v3 by default; they can be
removed (otherwise rows and subtitles show twice). The phone app installs
no add-on by itself, so the one address is all it needs.

What to type: on the phone `tv.davhau.com/<code>` is enough (Nuvio adds
`https://` and `/manifest.json`); the TV's "Install addon" field needs
`https://` in front. The TV's "Manage from phone" QR opens a page on the
TV where the phone can paste the address instead. A browser opening the
address (a scanned QR code) gets a small page with the "Open in Nuvio"
(`stremio://`) button. `https://tv.davhau.com/apk` sends the TV's
Downloader app to NuvioTV's universal APK (the version in
`hyper.nuvioAddon.tvApkUrl`).

How it works: the service asks the three add-ons (Webtor, subtitle-ai,
dubd) on som's loopback with their shared tokens, which never leave som,
and Cinemeta and OpenSubtitles through the Mullvad tunnel, all at once
(Webtor's list up to 15 s, dubs 4 s, AI subtitles 6 s, the internet 8 s);
a backend that fails or is slow is left out of that answer and logged.
Every URL the app gets is under the person's code: a film is
`/<code>/play/...`, then `/<code>/f/<sealed link>/<file>` (Webtor's file
link, encrypted, valid 12 h, Range requests pass), dubs `/<code>/d/...`,
subtitle files `/<code>/sub/...`.

Revoke or reset: Dave (`hyper.nuvioAddon.admins`) sees every account with
its last use on the setup page and can revoke (the address and every film
link made with it stop at the next request; the setup page then says it
is switched off) or restore (a new address). A person can get a new
address there themselves ("Get a new address"). Nobody else's address
changes. Codes are not stored: `/var/lib/nuvio-addon/state.json` (0600)
holds a random value per account, the code is derived from it and the
key (clan var `nuvio-addon-key`; a new key changes every address).

Security: a code is a bearer secret (59 bits). Unknown and revoked codes
get the same 404; requests are rate-limited per address (10/s add-on,
40/s files) and for the whole host (400/s); tv.davhau.com logs no request
and only critical errors; every answer has `Referrer-Policy: no-referrer`.

## Kodi: the vault in its library

`https://tv.davhau.com/kodi/` lists the vault as folders for Kodi: `movies/`
and `shows/<name>/`, each file with an `.nfo` (title, plot, poster, episode
number), so Kodi's own Movies and TV shows fill without any scraping of
release names (`modules/nixos/nuvio-addon/app/nuvio_addon/kodi.py`; the files
come from Webtor's `vault/files.json`, `web-ui-vault-files.patch`).

- **Login:** HTTP Basic, any user name, password = the person's 12-character
  code, the last part of their address (setup page, section "Kodi"). Without
  it: 401, from everywhere. A revoked or reset address ends it. GET and HEAD
  only.
- **Playing** is the original file with Range, no transcoding, from the same
  Webtor link as in Nuvio, so it counts as watched for the vault's cleaner.
  Listing and HEAD never reach Webtor: a library scan is not watching. Kodi
  must not read films during a scan either: `myvideos.extractflags`,
  `extractthumb` and `extractchapterthumbs` stay off.
- **What is listed:** files stored in the vault, those of a torrent that is
  still being stored too. Webtor down = 503 (Kodi keeps its library), never an
  empty list. Names stay the same once given (only a torrent nothing had
  identified moves to its real title), since a renamed file is a new,
  unwatched film to Kodi; a show's folder date moves when its files change.
  `/kodi/version` changes whenever there is something to scan.

**On the TV** (`tools/tv-kodi/`): `deploy.sh setup` writes the two sources,
the login, the home menu (Movies, TV shows, Videos, settings), English menus,
German sound where a file has it, and no update pop-ups, into Kodi's files
over adb. It refuses while Kodi runs, keeps a backup on som first and prints
the way back (`deploy.sh restore <backup>`). `deploy.sh stick` does it without
the vault. Its small service add-on (`service.vault.refresh`) asks
`/kodi/version` every 5 minutes, scans and cleans up when it changed and
nothing plays, and opens a USB stick plugged in on the home screen. A new
address for the person needs `deploy.sh setup` again.

Why not WebDAV (there was one until 2026-12-16): it showed the torrents' own
names, which Kodi's scrapers guess from; `.strm` files would need a writer on
the TV; an add-on on the Stremio address has no library, resume or "watched".

## The add-ons with shared tokens (old, still working)

Until Dave's TV and phone use their own address, the three add-ons with
one shared token each stay: Webtor
`https://webtor.davhau.com/token/<token>/stremio/manifest.json`
(`webtor-stremio/token`), Thai subtitles
`https://subtitles.davhau.com/token/<token>/manifest.json`
(`subtitle-ai-addon/token`), dubs
`https://webtor.davhau.com/dub/addon/<token>/manifest.json`
(`dubbing-addon/token`). Rotating one of these tokens cuts everyone who
installed it, and changes nothing for the per-person addresses (the
service reads the new token when it restarts).

## The two ways to stream

Each person's address carries two add-ons (Dave, 2026-12-21: "instead of
`Comet` and `Dave's Films` ... `webtor` and `local torrent`"). Nuvio groups
the stream list by add-on (the group label is the manifest's `name`; one
add-on cannot make two groups), so the two ways are two add-ons:

| Group in Nuvio's stream list | Address | Who downloads the torrent | What the TV gets |
|---|---|---|---|
| `Webtor`: `Vault · 4K DV HDR Remux`, `bitmagnet · 1080p`, `The Pirate Bay · 1080p` | `https://tv.davhau.com/<code>` | som, through its VPN tunnel | plain HTTPS from tv.davhau.com |
| `Local torrent`: `Local torrent · 4K HDR`, ... | `https://tv.davhau.com/<code>/local` | the TV itself (Nuvio's P2P engine) | an infoHash (+ file index, trackers) |

Both list the same releases: the Local torrent add-on asks the same
Webtor stream list (vault rows, bitmagnet and Jackett results, in Webtor's
order) and reads each row's torrent out of Webtor's resolve token (its
payload names the infohash and, where known, the file). Jackett results
that only had a .torrent link are in it when Webtor resolved them, which
it does for every row it lists. The description line says where the
release was found (`Vault`, the indexer's site), then size, bitrate and
seeders, from the same code as the Webtor rows.

- **Webtor, server streams.** Works from anywhere; som fetches the
  torrent through its VPN tunnel and the TV only sees HTTPS. Start-up
  waits for som to get the first pieces; seeking is served from som's
  cache. The default; it also carries the catalogues, details,
  subtitles and dubs.
- **Local torrent, the TV streams.** Every person, on the setup page
  under the address (Dave: generic unless privacy/security says
  otherwise). Streams only (no catalogues, details or subtitle files: those
  come from the Webtor add-on). Nuvio's own torrent engine downloads on
  the device; Nuvio shows these rows with "P2P streams" off too and asks
  once with its P2P consent dialog on the first play. **Privacy: the
  device joins torrent swarms from its own internet connection, without a
  VPN** (the setup page says so). Pick it when som/Webtor is busy or slow,
  or for a well-seeded release. Rows: `fileIdx` where Webtor knows the
  file (vault rows); without one Nuvio's engine plays the largest video
  file, so for an episode a torrent without a known file is listed only
  when its release names that one episode (season packs are left out).
  `sources` = `tracker:` for `hyper.webtor.trackers` (Nuvio adds ~20 of
  its own) plus `dht:<hash>`; `behaviorHints.videoSize` and `bingeGroup`
  as usual. Its subtitle resource is always empty: Nuvio's request for it
  tells the vault's cleaner that a film is watched
  (docs/webtor-vault-storage.md, "Films nobody watches").

Comet (a LAN-only add-on on som:3344 with bitmagnet only) did the same
for Dave's TV until 2026-12-21; it was removed on Dave's request (module,
package, tests, docs). Don't rebuild it: the Local torrent add-on replaces
it for everyone and lists Jackett and the vault too.

Manifest changes: every manifest.json answers `Cache-Control: no-cache`
with an ETag (304 on `If-None-Match`). NuvioTV re-fetches an installed
add-on's manifest only on a cold start of the app (Force stop, or after
the TV reboots) through its OkHttp cache, so a manifest change (name,
rows) reaches a TV at the next cold start; bumping `version` forces
nothing. Reinstalling an add-on moves it to the end of the list. The
add-on order (Move up/down in Nuvio's Addon Manager) decides the order of
the stream groups: Webtor first, then Local torrent.

Thai subtitles are translated from the English OpenSubtitles file when
playback starts (about a minute for a whole film). If one shows
"re-select this subtitle", pick another track and then `Thai (AI)` again.
Settings for Dave's use: Settings > Playback, subtitle language Thai
(secondary English), audio language English.

## The standard Stremio app (TVs without Android)

Samsung, LG and Hisense (VIDAA) TVs run Stremio but not Nuvio. The same
personal address works there, with two differences: Stremio needs the
address with `/manifest.json` (stremio-core builds every resource URL by
replacing that ending, a bare base fails), and a TV's add-ons come from
the Stremio account. So the setup page's "Stremio" section shows the
`.../manifest.json` address, a `stremio://` button, a
`web.stremio.com/#/addons?addon=<url>` button and a copy button: install
once on web.stremio.com or a phone/desktop Stremio signed in with the
TV's account, then restart Stremio on the TV. Codes typed on a TV
keyboard often come in capitals: the add-on folds the code to lower case
(the code space stays the same: I, L, O, 0 and 1 are still not in it).
Stremio fetches add-ons with plain GETs and no custom headers (no CORS
preflight); `Access-Control-Allow-Origin: *` on the answers is enough,
OPTIONS stays refused. Thai (AI) subtitles and the vault rows show up;
dubs are HLS and untested on TV Stremio. Stremio stores the address (with
the code) in the account's add-on collection on Stremio's servers; a
reset on the setup page is still the remedy for a leaked one.

## Installing an add-on on the TV

Nuvio installs an add-on from a `stremio://<host>/<path>/manifest.json`
deep link without a confirmation (only a toast); it works reliably only
on a cold start, so force-stop first (NOT silent: the screen changes).
Add-on addresses never go into chat or logs: a script that runs adb reads
the address on som itself.

```
# on som, as root (bash): Dave's own address, minted by opening the setup
# page once as dave; then `set -- shell "am force-stop com.nuvio.tv; am
# start -W -a android.intent.action.VIEW -d stremio://tv.davhau.com/<code>/manifest.json com.nuvio.tv"`
# ...followed by the body of tv-adb.sh
```

The Local torrent add-on is installed the same way:
`stremio://tv.davhau.com/<code>/local/manifest.json`, or typed into
"Install addon" as `https://tv.davhau.com/<code>/local`. Either way the
TV must be free.

Nuvio stores add-ons in its app data (DataStore, not writable over adb
without root), so there is no silent pre-seeding.

## Verification

- The per-person add-on: `checks.x86_64-linux.nuvio-addon` (the page,
  merging, playback with Range, dubs, subtitles, revocation, one backend
  down, rate limit, no token or code in answers and logs, the Local
  torrent add-on, manifest ETag/304). On som:
  `curl -s https://tv.davhau.com/<code>/manifest.json | jq '.resources[].name'`
  lists catalog, meta, stream, subtitles; an unknown code is a 404.
- A: Memento (tt0209144) > Play > a Webtor entry plays
  (`dumpsys media_session`: com.nuvio.tv PLAYING). Verified 2026-12-13
  with the shared-token add-on.
- Webtor's manifest needs catalog names for Nuvio (named in
  `modules/nixos/webtor/web-ui-vault-catalog.patch`): after a Webtor image update check
  `curl -s https://webtor.davhau.com/token/<t>/stremio/manifest.json | jq '.catalogs[].name'`
  is not null, else Nuvio refuses the add-on.
- Local torrent: `curl -s https://tv.davhau.com/<code>/local/stream/movie/tt0209144.json | jq '.streams[] | [.name, .infoHash, .fileIdx]'`
  lists the same releases as `/<code>/stream/...` (minus dubs); on the TV,
  a `Local torrent` entry plays after the P2P consent.

## A torrent Webtor has never seen

NuvioTV's player (1.2.0-beta.6, read in its source) drops a request that
stays silent for 15 s, takes a 404 as final, repeats a 5xx six times and
follows redirects, each with a fresh 15 s. So Webtor's /resolve holds a
request for 10 s and then answers 503 while the fetch goes on
(web-ui-cold.patch), and the add-on's `play/` turns that into a redirect to
itself, four times: about 50 s for the .torrent to arrive, then 404 (a 5xx
would start the player over, six times). Webtor's own 404 means there is
nothing to play in the torrent. The first 5 torrents of a
delivered list are fetched ahead (.torrent files only, 10 at once in all).

Webtor's S3 store runs without O_TMPFILE (`modules/nixos/webtor/s3-env.nix`):
on ZFS each save waited for the pool's transaction group and every lookup
of an unknown torrent waited behind the saves.

## Started by voice (tv_play)

`modules/nixos/tv-remote/tv_play.py` (HA script `tv_play`) opens Nuvio's
stream list of a title with the launcher intent (`nuvio://auth` plus
`launchMode stream`, `contentId`, `contentType`, `videoId`) or a series'
page (`nuvio://series/<imdb id>`, whose Play button is the next episode),
reads the cards with `uiautomator dump` and presses the first fitting one
of the add-ons in `hyper.tvRemote.nuvioSources`: what Webtor marks as
already on som (`Vault`, `⚡`) before the rest. A dead stream moves on to
the next one, without a named title to the next title, for 48 s in all.
OK is pressed only on a card the screen showed focused just before.
Playing means: MediaSession PLAYING and a started audio player of the
app's uid, twice in a row.

Measured on the TV (2026-12-28, request to proven playback): 11-29 s when
som knows the torrent. One it has never seen takes as long as its swarm
needs to hand over the .torrent (som, 49 torrents: half within 5 s, 43
within 25 s, 5 never); see "A torrent Webtor has never seen".
Keep Nuvio's stream auto-play and "Reuse last link" off (the defaults):
with them Nuvio picks the stream itself and `nuvioSources` does not apply.
A film and a series of exactly the same name: without `kind` the higher
search hit wins, the film on a tie (Westworld is the 1973 film).
After a Nuvio update check one `tv_play`: the intent extras and the card
layout are the app's internals.

### Testing it on the real TV

`modules/nixos/tv-remote/live_test.py` changes nothing in the user's lists:
it never presses OK and never removes an entry.

- **Film (Nuvio):** only up to the start. It checks that `tv_play` finds the
  title and focuses a stream of an allowed add-on, then stops. Whether the
  film plays is not tested: playing writes into "Continue watching", also on
  the sync server, and removing that entry deletes the title's progress.
  Before it, look in Nuvio's settings that automatic stream selection is
  "manual" and "reuse last link" and "reuse binge group" are off (the
  default): with one of them on a film can start by itself and change its
  resume point. The last two show only in Advanced mode (Essential hides
  them, their values stay in force), "reuse binge group" only while "prefer
  binge group" is on. The test cannot read them (private files; on the settings
  page only after an OK), so it refuses without `--autoplay-off`.
- **Video (SmartTube):** really plays one fixed, free video with the intent
  flag `INCOGNITO_INTENT` and compares YouTube's history before and after.
  SmartTube may keep that video's position on the TV. It plays only in
  SmartTube versions whose flag is proven (`INCOGNITO_KNOWN` in `tv_play.py`).

SmartTube updates itself. The day after an update to a new version the unit
`tv-remote-smarttube` on cm-pi fails (one silent read a day, alert "Systemd
unit failed" in the morning digest), and the video test refuses to run. It
fails too when it could not read the version for two weeks. Playing on request goes on
unchanged: `tv_play` never sets the flag, what somebody asks for belongs in
the history. To make the test usable again:

1. `modules/nixos/tv-remote/incognito-proof.sh <version>` on som plays the
   test video in that release on an emulator without an account, with and
   without the flag, and counts the history records the app sends (its own
   log). It ends with `PROVEN` only if records come without the flag and none
   with it.
2. The emulator has no account, so look in the source that a signed-in app has
   no other way into the history: in a clone of github.com/yuliskov/SmartTube
   (releases are the tags `<version>s`) and its submodule MediaServiceCore,
   `git diff` the last proven tag against the new one for `mIncognito`,
   `updateHistory` and `TrackingService`. In 32.99 only
   `VideoStateController.updateHistory` writes by itself, and it returns when
   `mIncognito` is set. The live test compares the real history as well, but
   sees an entry only once it is there.
3. If both hold, add the version to `INCOGNITO_KNOWN`, land and deploy cm-pi, then
   `systemctl start tv-remote-smarttube` there. Otherwise leave it out.

It needs a sleeping TV that was switched off on its home screen, with a volume
of at most 30, silences it before an app opens and puts volume, mute and sleep back, also after a kill or a lost
connection (`ExecStopPost`). `"restored": "yes"` comes only after the TV stayed
that way for 8 s, 30 s after a lost connection. When somebody uses the TV
meanwhile the test notices at its next own command, then sends nothing more,
so the TV may be on and muted at volume 0. Voice commands get "busy" while it
runs. As root on cm-pi, with `live_test.py`, `tv_control.py` and `tv_play.py`
in a directory `hass` can read:

    <python> live_test.py <tv-remote.json> start film --autoplay-off "<title>"
    <python> live_test.py <tv-remote.json> start video

`<python>` and `<tv-remote.json>` stand in
`/etc/tv-remote/tv-control`. Requests through the voice agent really play and leave
their entries.
