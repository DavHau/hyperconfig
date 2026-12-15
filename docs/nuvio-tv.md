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

- Webtor's streams: the vault first, then the `[WT]` indexer results;
- the AI dubs (`<Language> dub (AI)`, started with the "Dub (AI)" button
  on webtor.davhau.com, `docs/ai-dubbing.md`);
- subtitles: `Thai (AI)` first, then English (the AI add-on's and
  OpenSubtitles'), then OpenSubtitles' other languages;
- catalogs: the two "Webtor vault" rows and Cinemeta's (Popular, New,
  Featured; search through Popular), and Cinemeta's details pages.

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

## WebDAV: the vault in other TV players (Kodi, VLC, Nova)

For players without Nuvio, the films in Webtor's vault are a read-only
network folder at **`https://tv.davhau.com/webdav/`** (HTTP Basic over
HTTPS; plain HTTP is refused before any credentials matter). Each film is
a folder named after its torrent, its files inside; seeking works (Range).

- Login: the user name is the person's pocket-id account (any case), the
  password one they make themselves on the setup page, section "Films in
  the vault on other TV apps (WebDAV)": 20 characters (a-z, 2-9, ~99
  bits), shown once, stored only as a keyed hash in `state.json`. Off until
  made; "Make a new password" replaces it, "Switch WebDAV off" ends it,
  Dave's revoke ends it too (a restore does not bring it back). The admin
  table shows per account whether it is on and when it was last used.
- Content: exactly the vault (the token owner's `vault.pledge`, expired
  ones left out), never the rest of Webtor. Read-only: only GET, HEAD,
  PROPFIND, OPTIONS pass nginx; Webtor's own tree refuses every write.
- How: nginx asks the add-on (`/dav-auth`, the client's Authorization
  header) and proxies to Webtor's vault tree
  (`modules/nixos/webtor/web-ui-webdav-vault.patch`,
  `/token/<webtor-webdav token>/webdav/vault/`, scope `webdav:read`; the
  token stays on som). A file's 307 to Webtor's signed link is followed by
  nginx itself, so the player never holds a link that outlives a revoke.
  Webtor's error pages are replaced by plain ones; 20 requests/s per
  client (burst 200); wrong logins are counted in the journal per minute.
- Upstream Webtor has its own WebDAV (profile page, `/s/<code>/webdav/`):
  it lists Webtor's Library (empty here, not the vault), its token can
  write, and it sits behind pocket-id; it stays unexposed.

Setting up a player (the setup page shows the same steps):
- Kodi: Videos, Files, Add videos..., Browse, Add network location;
  protocol "WebDAV server (HTTPS)", server `tv.davhau.com`, remote path
  `webdav`, port 443, user name and password.
- VLC (Android TV): Browse, + (new favourite), protocol WebDAVS, server
  `tv.davhau.com`, path `/webdav/`, user name and password.
- Nova Video Player: Network, add a share, WebDAV (HTTPS), server
  `tv.davhau.com`, path `/webdav/`, port 443, user name and password.

Check it after a deploy, without anyone's password:
`ssh som.d bash -s < modules/nixos/nuvio-addon/webdav-probe.sh` makes a
password for a probe account through the setup page's socket, checks the
public URL (401 without/with a wrong login, the vault listed, a Range read
at the start and in the middle of the biggest file of a film, writes 403,
rclone), then switches the probe off and revokes it; it prints statuses and
sizes only.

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

| In Nuvio's stream list | Add-on | Who downloads the torrent | What the TV gets |
|---|---|---|---|
| `Webtor vault` / `[WT] bitmagnet 1080p` | the person's address (Webtor, `docs/stremio-webtor.md`) | som, behind Mullvad | plain HTTPS from tv.davhau.com |
| `Comet (bitmagnet)` / `[TORRENT] Comet 1080p` | Comet (`modules/nixos/comet`) | the TV itself (Nuvio's P2P engine) | an infoHash; the TV joins the swarm |

Both search the same index, som's bitmagnet (Torznab by IMDb id), so they
list the same releases.

- **(A) Webtor, server streams.** Works from anywhere. som fetches the
  torrent through Mullvad and the TV only sees HTTPS. Start-up waits for
  som to get the first pieces; seeking is served from som's cache. Pick
  this by default. "P2P streams" stays off for it.
- **(B) Comet, the TV streams.** LAN only (`http://som.lan:3344/s/<token>/
  manifest.json`), Dave's TV only, not on the setup page. Nuvio's own
  torrent engine downloads on the TV; needs "P2P streams" on (Settings >
  Playback; Nuvio asks once with its P2P consent dialog). **Privacy: the
  TV joins torrent swarms from the home IP (no Mullvad on the TV).** Dave
  chose to have this path. Pick it when som/Webtor is busy or down, or
  for a well-seeded release.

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

Comet's token: `/run/secrets/per-machine/som/comet-addon/env` (line
`PUBLIC_API_TOKEN=`) on som, or `clan vars get som comet-addon/token`.
A `stremio://` link becomes `https://`; Comet on the LAN is plain HTTP,
so it is added in Nuvio's Addons screen instead ("Install addon": the
`http://som.lan:3344/s/<token>/manifest.json` URL typed with `adb shell
input text` from a script on som that reads the token there). Either way
the TV must be free.

Nuvio stores add-ons in its app data (DataStore, not writable over adb
without root), so there is no silent pre-seeding.

## Verification

- The per-person add-on: `checks.x86_64-linux.nuvio-addon` (the page,
  merging, playback with Range, dubs, subtitles, revocation, one backend
  down, rate limit, no token or code in answers and logs). On som:
  `curl -s https://tv.davhau.com/<code>/manifest.json | jq '.resources[].name'`
  lists catalog, meta, stream, subtitles; an unknown code is a 404.
- A: Memento (tt0209144) > Play > a Webtor entry plays
  (`dumpsys media_session`: com.nuvio.tv PLAYING). Verified 2026-12-13
  with the shared-token add-on.
- Webtor's manifest needs catalog names for Nuvio (named in
  `modules/nixos/webtor/web-ui-vault-catalog.patch`): after a Webtor image update check
  `curl -s https://webtor.davhau.com/token/<t>/stremio/manifest.json | jq '.catalogs[].name'`
  is not null, else Nuvio refuses the add-on.
- B: on som, `curl -s http://127.0.0.1:3344/s/<token>/stream/movie/tt0209144.json -H 'Host: som.lan' | jq '.streams[0].infoHash'`;
  on the TV, a Comet entry plays with P2P on.
