# Webtor: browser and Stremio add-on (som)

Webtor (`modules/nixos/webtor/`) streams torrents in the browser at
https://webtor.davhau.com/ and serves a Stremio add-on that any
Stremio-protocol app can install. Its Torznab indexers are bitmagnet
(`modules/nixos/bitmagnet/`, som's own DHT index) and Jackett
(`modules/nixos/jackett/`, public torrent sites searched by title through
the torrent clients' VPN tunnel); entries are named after the site that found them.

## Who can use it

- **Browser:** every pocket-id user. pocket-id is the only login; Webtor's
  own password is off, so there is no second sign-in after pocket-id.
- **Add-on, per person (use this):** every pocket-id account gets its
  own address on https://webtor.davhau.com/setup/, which also brings the
  AI subtitles, the AI dubs, OpenSubtitles and Cinemeta (one add-on
  instead of three; `docs/nuvio-tv.md`, `modules/nixos/nuvio-addon`).
  Dave revokes one person there without touching anyone else.
- **Add-on, shared (old):** whoever holds the add-on URL. It carries a secret token
  (clan var `webtor-stremio/token`, scope `stremio:read`), so it needs no
  login, which media apps cannot do. Treat the URL like a password; a new
  token = regenerating that var plus a som deploy (every installed copy
  then stops working).
- **Agents:** the API on the LAN port with `WEBTOR_API_KEY` (skill
  `webtor`).

## Add-on URL

```
https://webtor.davhau.com/token/<token>/stremio/manifest.json
```

`<token>`: `clan vars get som webtor-stremio/token` (infra prints it for
you on request). Webtor's own "generate add-on URL" button on the profile
page is switched off: the token is declarative.

## Install in Nuvio (Android/iOS, open source)

For people: the setup page above (their own address). The shared URL
below is for Dave's devices until they move to their own address.
Nuvio (github.com/NuvioMedia/NuvioMobile) installs Stremio add-ons by URL:

1. Settings -> Content & Discovery -> Addons.
2. Paste the add-on URL into "Addon URL", tap "Install Addon" (Nuvio
   checks the manifest first, then shows "Addon Installed").
3. Open a movie or episode (Nuvio's own catalogs work): the stream list
   shows Webtor's entries, found through bitmagnet. Tap one to play.

## Your Vault in Nuvio

What you save to Vault on webtor.davhau.com shows up in Nuvio as two
**Home rows** (and Discover catalogs) named **"Vault"** (films,
series), newest first, with the film's poster and Nuvio's normal detail
page; the vault torrent is the first (⭐) stream of that film or episode.
Webtor finds each torrent's IMDb id itself (bitmagnet's match of the
infohash, else the torrent name in Cinemeta); a torrent nothing identifies
is listed under its own name without a poster and still plays. (The
lookups send the vault torrents' names to Stremio's public Cinemeta,
`hyper.webtor.vaultCatalog.cinemetaUrl`; null turns that off.)

Nuvio's **Library** page is not this: it is the app's own list (titles you
"Add to library" in Nuvio, or synced from Trakt/Simkl). Add-ons cannot
fill it, so Webtor's vault never appears there.

If the rows are missing after the add-on was installed before this
feature: Settings -> Content & Discovery -> Addons, reinstall (or refresh)
Webtor so Nuvio reads the new manifest; then check the rows are enabled
under the Home catalog settings (Settings -> Content & Discovery ->
Catalogs / Home layout). An empty vault shows no row.

A `stremio://webtor.davhau.com/token/...` link works too (Nuvio rewrites it
to https).

## Stremio (closed source alternative)

Stremio on Android and Android TV takes the same URL: Add-ons -> paste the
URL into the search field -> Install. Stremio is closed source and wants a
Stremio account; Nuvio needs neither. Stremio Web and the desktop app load
add-ons from a web view (cross-site browser requests), which the public
front refuses (Fetch Metadata gate): use Nuvio or the Android app.

## Browser fallback

https://webtor.davhau.com/ opens Discover (films and series from the
catalogs of the add-ons in Webtor's profile) after the pocket-id login: a
plain visit of `/` or a language root (`/de/`) is redirected to `/discover`
by the front (`modules/nixos/webtor/front.nix`) before the login, so the
login also comes back to Discover. The old front page, with the big magnet
box, the .torrent drop zone and "Continue Watching", stays at
`https://webtor.davhau.com/?home`, linked from Discover's header ("Add
torrent · Continue Watching", `web-ui-landing.patch`); the loupe in the top
bar of every other page (Discover included) has the same magnet field and
upload. Paste a magnet
link, a bare 40-character infohash (or `urn:btih:<hash>`) into the box, or
drop a .torrent file. A URL of the form
`https://webtor.davhau.com/magnet:?xt=urn:btih:<hash>` opens it directly.

`https://webtor.davhau.com/<hash>` alone is not an "add" route: it only
opens a torrent Webtor already has, and is a 404 for a hash it has never
seen (that is why a bare-hash URL fails while Sintel, added before, opens).
Use the paste box or the `/magnet:?...` form for a new torrent.

Discover's own fixes (`web-ui-discover.patch`, its JS bundle mounted over
the image's): the **Watchlist** lists every saved title, named and rated
from Cinemeta (upstream's list needed TMDB/OMDB metadata this instance
has no keys for: the badge counted the titles, the list stayed empty); a
type tab without saved titles says so. **Sort** "IMDb rating" (Cinemeta's
imdbRating, unrated last; it orders the titles loaded so far and re-sorts
with each "Load more") for catalogs, search and the Watchlist, kept in
the URL as `?sort=rating`. **Back** stays in Discover: tab, filters, search,
the series, its season and episode are each a history entry under
`/discover` (entering through the logo's `/` used to write them under `/`,
and Back then fell out to the old front page); a torrent page opened from a
stream list has "‹ Back to Discover" to the exact view, also after Save to
Vault. Tested in headless Chromium in `checks.webtor-native`
(`modules/nixos/webtor/discover-browser-test.py`).

**Stream filter chips** (`web-ui-filters.patch`): above a title's stream
list, after the quality chips (4K, HDR, DV, ...), a **Remux** chip (Blu-ray
and UHD Blu-ray remuxes by name: REMUX, BDRemux, BD-Remux, "UHD Remux",
"Blu-ray Remux"; not Remastered, not DVD remuxes) and the size chips
**0–6 GB, 6–12 GB, 12–25 GB, 25 GB+** (GB = 1024³ bytes, as the rows print
sizes; lower bound inclusive). Only chips the list has are shown. Several
size chips together mean "any of these"; every chip group combines with
the others (4K + HDR + 6–12 GB = 4K HDR releases of 6 to 12 GB). A release
whose size is unknown is hidden while a size chip is on. Choices are kept
in the browser (`discover-prefs` in local storage), like the other chips.
Indexer stream names say "Remux" (also in Nuvio/Stremio). Discover's
indexer list keeps, on top of the per-resolution caps, the best seeded 3
of every resolution × size × Remux × HDR combination, so a filtered view
is not empty just because bigger, better seeded releases took the cap.

## Limits

- **One shared library:** without Webtor's own accounts, every pocket-id
  user and the add-on act as the same Webtor account: library, watch
  history and settings are shared by everyone. Don't use it for anything a
  member should not see from another.
- Account pages that would bring back a second login or leak tokens
  (password, delete, e-mail, export, add-on URL generation) are refused.
- The add-on and the file links are reachable without pocket-id (they are
  token- or signature-protected) and rate-limited per address; a media app
  streaming a file is well within the limit.
- Results depend on bitmagnet's index (only what the crawler has seen,
  matched by title; no TMDB enrichment), on what Jackett's sites answer
  within 3 s (a list waits that long per indexer; a slower search runs on
  for up to 30 s and its answer, kept 6 h as the last good one, serves the
  next lists of that title),
  and on live peers: a torrent without seeders lists but does not play.
- The first tap on a stream Webtor has never stored fetches the torrent's
  metadata through the torrent tunnel (a few seconds). Webtor answers 503
  with Retry-After after 10 s while the fetch keeps going: Nuvio's personal
  add-on waits on (docs/nuvio-tv.md), a player on Webtor's own add-on
  address may give up: tap again. Webtor 2.2.3 picked
  the file before storing the magnet, so every such tap was a 404; som
  runs a patched web-ui (`modules/nixos/webtor/web-ui.nix`) until
  upstream fixes the order.
- A stream list starts fetching the metadata of its first five indexer
  results right away, and a tap's fetch keeps going when the player gives
  up, so a second tap finds it. An indexer search reads every page of
  the answer (bitmagnet gives 100 per page, newest first, so a film with
  260 torrents had its best remux on page two; at most 1000 results, the
  later pages within half the time left), then results are kept per
  resolution (4K 8, 1080p 8, 720p 4, other 4, best seeded first); the
  stream name shows the resolution and DV/HDR10+/HDR, and Dolby Vision or
  HDR10+ alone also says HDR, so Discover's 4K + HDR chips keep it (not
  DV profile 5 by name, e.g. a WEB release saying only DV: it has no HDR10
  layer, and Discover's DV5 warning reads that name).
- Jackett's sites search by title, so their answers hold anything
  sharing a word ("Master of the House" for "Master Eder and His
  Pumuckl"). A stream list keeps a title-searched result only when its
  name starts with a known name of the work: Cinemeta's, or one of
  Wikidata's labels and aliases for the IMDb id in any language (the
  original title, romaji anime names, short forms like "Pumuckl"; looked
  up beside the search, cached a day, a failure for a minute, at most
  4 s), followed by nothing or a tag (episode marker, year, quality,
  language, country of the work like "The Office US", "2nd Season",
  "Folge 13", "Komplette Serie", another known name). A film's year must
  be within 1 of one of its Wikidata release dates; a year right after a
  series' name must be within 1 of its start or of a year the requested
  season aired, or be its last year on a whole-run pack ("Doctor Who
  2023" is not the 2005 series, "The Bear (2024) S03" is The Bear).
  Wikidata down, or no item or release date there: main name only and
  no film year check. Names in a
  script none of the known names uses (Thai with no Thai alias) can't be
  compared and stay; so do results found by IMDb id (bitmagnet's own
  match). Measured on 41 live requests (generic names like Lost, You,
  It, Up, Dark; remakes; later seasons; German, Thai, Korean, anime): of
  1829 wrong results today's filters kept, 1 stays ("IT - Stephen King
  1990 Remake 2017", the 2017 film per its year and labelled wrong only
  by the strict label rule); 7 of 1863 right ones go (names Wikidata
  doesn't list: "Shvatka Heat", "IT A Coisa", "Oldboy Hämnden", and the
  re-upload "Attack On Titan US"). Without Wikidata names: 40 wrong
  kept, 88 right dropped. Dropped results are logged at debug level
  with the reason.
- bitmagnet answers an IMDb id only with torrents it matched to it itself;
  a mangled name ("the.-title.of.-it.-s-01-e-01") or a site's
  name in front ("www.UIndex.org - ...") leaves one unmatched. A list
  therefore also searches bitmagnet's text index by the work's names
  (`web-ui-unmatched.patch`). Nothing vouches for such a result, and a wrong
  entry is worse than a missing one, so it is listed only on proof: the
  full title (Cinemeta's, or one of the two names most languages use, of two
  words or more) at the start of the name; for a film its exact year next
  to the title and a file named after it; for an episode a video file whose
  own name says so, by marker or by Cinemeta's name of the episode; and no
  other work of the same name it could be (then the exact year or the
  episode's name must decide). Not listed: anything unclear, music, several
  films in one torrent, trailers and extras, what bitmagnet matched to
  another work. Of an mkv and an mp4 of one episode the larger plays. The
  list waits at most 2 s for this search; a later answer serves the lists
  of the next ten minutes. Why a torrent is not listed is logged at debug
  level ("unmatched torrent not listed"). A film's name of one word ("Star")
  also needs bitmagnet's own match of another torrent of that name. The
  release mails (the poller) do not use this search: its finds are mostly
  old and would be mailed as new.
- A site without IMDb ids (Jackett's trackers) is searched by title; its
  results pass the same proof as far as a name can give it ("title-search
  result not listed"), since nobody has seen their files.
- Whatever an indexer answers, also by IMDb id, is held against the files
  bitmagnet knows of that torrent and against its own name: trailers, games,
  torrents without a video, files of another film or show, another year,
  country or longer title ("Law and Order LA") are not listed ("result not
  listed"). This also loses some right ones: a season with a title of its
  own before the marker, an author's name in front of the title. If bitmagnet does not answer,
  the last good list is served.
- An episode's list keeps only results naming that episode, a range or
  season pack holding it (the player picks the file), or none.
