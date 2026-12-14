# Nuvio on the living-room TV: two ways to stream a torrent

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

Catalogs/metadata: Nuvio's default Cinemeta add-on (browse, search,
posters). Subtitles: Nuvio's default OpenSubtitles v3 add-on; the
player's Subtitles button lists them per language; preferred subtitle
language is set to German (Settings > Playback). Thai subtitles: the
`AI Subtitles (Thai)` add-on (`modules/nixos/subtitle-ai`), installed from
`https://subtitles.davhau.com/token/<token>/manifest.json` (token: `clan
vars get som subtitle-ai-addon/token`); its `Thai (AI)` entry is
translated from the English OpenSubtitles file when playback starts
(about a minute for a whole film). If it shows "re-select this
subtitle", pick another track and then `Thai (AI)` again.

## The two add-ons

| In Nuvio's stream list | Add-on | Who downloads the torrent | What the TV gets |
|---|---|---|---|
| `Webtor.io` / `[WT] bitmagnet 1080p` | Webtor (`docs/stremio-webtor.md`) | som, behind Mullvad | plain HTTP from webtor.davhau.com |
| `Comet (bitmagnet)` / `[TORRENT] Comet 1080p` | Comet (`modules/nixos/comet`) | the TV itself (Nuvio's P2P engine) | an infoHash; the TV joins the swarm |

Both search the same index, som's bitmagnet (Torznab by IMDb id), so they
list the same releases.

- **(A) Webtor, server streams.** Works from anywhere (public add-on URL
  with its token). som fetches the torrent through Mullvad and the TV
  only sees HTTPS from webtor.davhau.com. Start-up waits for som to get
  the first pieces; seeking is served from som's cache. Pick this by
  default.
- **(B) Comet, the TV streams.** LAN only (`http://som.lan:3344/s/<token>/
  manifest.json`). Nuvio's own torrent engine downloads on the TV;
  needs "P2P streams" on (Settings > Playback; Nuvio asks once with its
  P2P consent dialog). **Privacy: the TV joins torrent swarms from the
  home IP (no Mullvad on the TV).** Dave chose to have this path. Pick it
  when som/Webtor is busy or down, or for a well-seeded release.

## Installing an add-on on the TV

Nuvio installs an add-on from a `stremio://<host>/<path>/manifest.json`
deep link without a confirmation (only a toast); it works reliably only
on a cold start, so force-stop first (NOT silent: the screen changes).
The token URLs never go into chat or logs: read the token on som inside
the script that runs adb.

```
# on som, as root (bash); webtor shown, Comet the same with its URL
T=$(cat /run/secrets/per-machine/som/webtor-stremio/token)
set -- shell "am force-stop com.nuvio.tv; am start -W -a android.intent.action.VIEW -d stremio://webtor.davhau.com/token/$T/stremio/manifest.json com.nuvio.tv"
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

- A: Memento (tt0209144) > Play > `Webtor.io` entry plays
  (`dumpsys media_session`: com.nuvio.tv PLAYING). Verified 2026-12-13.
- Webtor's manifest needs catalog names for Nuvio (named in
  `modules/nixos/webtor/web-ui-vault-catalog.patch`): after a Webtor image update check
  `curl -s https://webtor.davhau.com/token/<t>/stremio/manifest.json | jq '.catalogs[].name'`
  is not null, else Nuvio refuses the add-on.
- B: on som, `curl -s http://127.0.0.1:3344/s/<token>/stream/movie/tt0209144.json -H 'Host: som.lan' | jq '.streams[0].infoHash'`;
  on the TV, a Comet entry plays with P2P on.
