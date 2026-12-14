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
- **Add-on:** whoever holds the add-on URL. It carries a secret token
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

Nuvio (github.com/tapframe/NuvioMobile) installs Stremio add-ons by URL:

1. Settings -> Content & Discovery -> Addons.
2. Paste the add-on URL into "Addon URL", tap "Install Addon" (Nuvio
   checks the manifest first, then shows "Addon Installed").
3. Open a movie or episode (Nuvio's own catalogs work): the stream list
   shows Webtor's entries, found through bitmagnet. Tap one to play.

## Your Vault in Nuvio

What you save to Vault on webtor.davhau.com shows up in Nuvio as two
**Home rows** (and Discover catalogs) named **"Webtor vault"** (films,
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
  within 8 s (the list waits that long at most for the slowest indexer),
  and on live peers: a torrent without seeders lists but does not play.
- The first tap on a stream Webtor has never stored fetches the torrent's
  metadata through Mullvad (a few seconds; the player may give up first
  and say "link expired": tap again, the fetch keeps going). Webtor 2.2.3 picked
  the file before storing the magnet, so every such tap was a 404; som
  runs a patched web-ui (`modules/nixos/webtor/web-ui.nix`) until
  upstream fixes the order.
- A stream list starts fetching the metadata of its first five indexer
  results right away, and a tap's fetch keeps going when the player gives
  up, so a second tap finds it. Indexer results are kept per resolution
  (4K 8, 1080p 8, 720p 4, other 4, best seeded first); the stream name
  shows the resolution and HDR10+/HDR/DV.
