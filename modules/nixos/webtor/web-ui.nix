# Webtor's web-ui (the Go server inside ghcr.io/webtor-io/self-hosted),
# built from the commit the pinned image carries, with ./web-ui-resolve.patch
# for the Stremio add-on:
#   - /resolve registers a stream's magnet with rest-api before it picks the
#     file to play (upstream picks first: a Torznab result Webtor had not
#     stored answered 404 "torrent has no video file");
#   - that store is detached from the request (2 min, coalesced per hash):
#     a player giving up after a few seconds no longer cancels the metadata
#     fetch, its retry finds the torrent (waits: ./web-ui-cold.patch);
#   - a stream list starts the metadata fetch of its first 5 uncached
#     indexer results, so the one picked is usually there already;
#   - a Torznab search reads every page (offset=, page size from the feed's
#     caps, 4 pages at a time (one first when the size is guessed), at most
#     1000 results, later pages within half the time left, deduped by
#     infohash): bitmagnet answers 100 per page, newest first, and a film's
#     best remux sat on page two; the old cap of 30 by seeders before the
#     resolution caps is gone (default 1000);
#   - Torznab results are capped per resolution (4k 8, 1080p 8, 720p 4,
#     other 4) instead of 30 by seeders (1080p pushed every UHD release
#     out), the stream name carries HDR/DV (Dolby Vision or HDR10+ alone
#     also says "HDR" for Discover's 4K + HDR chips, except DV profile 5 by
#     Discover's own name rule: no HDR10 layer), and the default resolution
#     preferences keep 4k (the add-on's players decode HEVC/HDR);
#   - an episode request keeps only results naming that episode (S01E02,
#     1x02, "Season 1 Episode 2", ranges like S01E01-E03) or none (packs:
#     the link carries s/e, /resolve picks the episode's file): indexers
#     taking season/ep do not all honour ep (Jackett's aggregate feed
#     answered every episode of the season), upstream filters seasons only;
#   - a title-searched result is kept only when its name starts with a
#     known name of the work (Cinemeta's, Wikidata's labels and aliases of
#     the IMDb id) followed by a tag, a film's year within 1 of its own:
#     Jackett's sites answer anything sharing a word ("Master of the
#     House" for "Master Eder and His Pumuckl"); id matches are not checked;
#   - ./web-ui-vault-catalog.patch: "Webtor vault" catalogs (movie, series;
#     named "Vault" since ./web-ui-vault-labels.patch)
#     of the user's Vault pledges with Stremio ids (bitmagnet by infohash,
#     else the name in Cinemeta; titles compared as release names spell
#     them: "Dune.Part.One.2021" = Cinemeta's "Dune" (2021), Part One/1/I,
#     subtitles, Wikidata's names; vault_match.go); Cinemeta's name/poster;
#     unidentified ones
#     as wtv:<infohash> with their own meta), the vault torrents first in
#     every matching stream list, every catalog named (manifest 0.2.0);
#     env STREMIO_VAULT_BITMAGNET_URL / STREMIO_VAULT_CINEMETA_URL;
#   - WEBTOR_EXTERNAL_AUTH=true: an instance without an administrator
#     password is not flagged "open" (no "set a password" banner on every
#     page): pocket-id gates access in front. The auto-admin stays.
#   - ./web-ui-discover.patch, Discover (its JS bundle too: pkgs/webtor's
#     web-ui assets build applies these patches, and ./default.nix mounts it
#     over the image's): the Watchlist lists every saved title (upstream's
#     list inner-joined TMDB/OMDB metadata this instance never has, so its
#     badge counted every saved title and the list stayed empty), cards without metadata
#     filled from Cinemeta, a type tab without titles says so; an "IMDb
#     rating" sort for catalogs, search and the watchlist (?sort=rating);
#     Back stays in Discover: its URLs are always /discover (one reached via
#     the logo's redirected "/" wrote "/?id=..." and Back left for the old
#     front page), an async link records where its redirect landed, closing
#     a title pushes instead of replacing, and a torrent page opened from
#     Discover has "‹ Back to Discover" to the exact view (lib/discoverReturn.js);
#     its JS tests (npm test, upstream's and ours) are checks.webtor-web-ui-js,
#     which puts ./web-ui-js-tests.patch on top: tests only, never shipped.
#   - ./web-ui-latency.patch (Dave 2026-12-20: Dune's list took 8 s, a
#     torrent page failed then opened on the third click):
#     - a stream list waits for an indexer TORZNAB_WAIT, not its whole
#       TORZNAB_TIMEOUT; the search runs on, and every search's last good
#       answer (6 h, services/stremio/stale_streams.go) serves the lists
#       that stop waiting or whose search failed; Discover shows the first
#       list and asks once more when an indexer was pending;
#     - the magnet wait (jobs/scripts/load_wait.go) holds the whole minute
#       or ten minutes it shows: a failed store ("failed to push", the
#       torrent-store's S3 write slow) is started again, the resource is
#       looked up every 5 s (a fetch that landed late opens the page), a
#       lookup rest-api cannot answer (500, timeout) is no verdict, stores
#       run detached and shared per hash (a second click joins); the dead
#       card is not replayed to the next click.
#   - ./web-ui-filters.patch (Dave 2026-12-20): Discover's stream list gets a
#     "Remux" chip (Blu-ray remuxes by name: REMUX, BDRemux, BD-Remux, UHD /
#     Blu-ray Remux; not Remastered, not DVD) and size chips 0–6, 6–12,
#     12–25, 25 GB+ (GB = 1024^3, as the titles print sizes; several OR'd,
#     unknown size hidden while one is on), AND'd with the label chips and
#     stored in discover-prefs (lib/discover/release-filter.js); indexer
#     stream names say "Remux" (add-on lists too). Discover's indexer list
#     keeps, besides the per-resolution caps, the best 3 of every chip cell
#     (resolution x size chip x Remux x HDR) so a "4K + 6–12 GB" pick finds
#     the small UHD releases bigger remuxes outranked; the add-on's lists
#     keep the per-resolution caps alone (one search shared by both).
#   - ./web-ui-vault-labels.patch (Dave 2026-12-20, Nuvio): the vault's rows
#     and catalogs are named just "Vault" (the add-on's name says whose);
#     a vault stream's name carries the same labels as an indexer's
#     (releaseLabel: resolution, DV/HDR, Remux), its title the played
#     file's size ("💾 64.29 GB", the largest video or the episode's file),
#     and every vault and indexer stream sets behaviorHints.videoSize
#     (Nuvio's size chip; Discover's size filter reads it too).
#   - ./web-ui-packs.patch (Dave 2026-12-21: bitmagnet's two Pumuckl 1982
#     season packs never listed): an episode list also asks an id-capable
#     indexer for the season without ep (bitmagnet's tvsearch keeps only
#     torrents whose parse lists the episode, a pack lists none) and keeps
#     that answer's packs; each pack's file list (bitmagnet GraphQL, the
#     vault catalog's bitmagnetUrl, <= 100 files) maps files to episodes by
#     marker, Cinemeta's episode names or the offset of absolute numbering
#     ("S02.E30 - Das Segelboot" = S02E04): a complete list holding other
#     episodes only drops the pack, the file holding it rides to /resolve
#     as claim fn (and behaviorHints filename/videoSize); unreadable packs
#     stay listed as before.
#   - ./web-ui-cold.patch (2026-12-28: a torrent Webtor had never seen
#     answered 404 after 10 s and did not start in Nuvio): a lookup rest-api
#     could not answer in time goes on to the magnet store instead of
#     failing /resolve, lookup and store run detached from the request, a
#     store that failed for a passing reason is tried again (2 min in all);
#     /resolve holds a request 10 s (Nuvio's player drops it at 15 s), then
#     503 + Retry-After, which ../nuvio-addon turns into a redirect back to
#     itself; 404 only when there is nothing to play, 403 for a refusal;
#     links that name their file take the same path.
#     Warm-ups: at most 10 fetches at once over all lists, one per torrent,
#     .torrent files only, and never every store slot.
#   - ./web-ui-unmatched.patch (2027-01-01: bitmagnet has all 52 episodes of
#     a series, Webtor listed 12): beside the id query, an indexer
#     that is the bitmagnet of `vaultCatalog.bitmagnetUrl` is searched by the
#     work's names (Cinemeta's and the two most languages use, one page each,
#     with the episode or the year in the query) for torrents it never matched
#     to an IMDb id: mangled names ("s-01-e-01"), site prefixes, packs. A wrong
#     entry is worse than a missing one, so each is listed only on proof:
#     full title, exact year (films), the episode's own file saying so, no
#     other work of that name (Cinemeta's search) it could be; anything
#     unclear is dropped (services/stremio/unmatched.go has the rules). The
#     list waits at most 2 s for it; the answer then serves the next lists.
#     It replaces the looser title query there, and a site's title-search
#     results (Jackett) need the same proof by their names. Cinemeta is asked at
#     STREMIO_VAULT_CINEMETA_URL for all of this.
#   - ./web-ui-vault-partial.patch (2027-01-01, with
#     ../../../pkgs/webtor/vault-partial.patch): a torrent the vault holds
#     only some files of says so ("41 of 52 files stored", how many wait for
#     pieces nobody offers, that the others play) instead of "Transfer
#     failed"; the reaper's transfer timeout (7 days funded, not vaulted)
#     deletes nothing while the vault holds files of it or does not answer.
#   - ./web-ui-vault-files.patch: /stremio/vault/files.json (the add-on's
#     token): every film and episode file STORED in the vault with title,
#     year, poster, season/episode (packEpisodeFile's reading) and its
#     /resolve link; a torrent it could not read is named in `failed`, an
#     unreadable vault is a 503. ../nuvio-addon makes Kodi's folders of it.
# `templates` (passthru): upstream's templates with ./web-ui-dub.patch, the
# "Dub (AI)" form on a video's file card (../dubbing, docs/ai-dubbing.md),
# and ./web-ui-landing.patch, Discover's link to the old front page
# (`/?home`: ./front.nix sends a plain visit of / to Discover);
# templates only, so the binary above stays as tested. Every template is
# parsed in the build (text/template/parse), so a broken patch fails here.
# ./default.nix mounts this binary over the image's /app/web-ui/web-ui. Drop
# parts once upstream has them; an image bump fails the assertion in
# ./default.nix until `rev` (and its hashes) follow the new image's web-ui
# commit.
{
  lib,
  buildGoModule,
  fetchFromGitHub,
  runCommand,
  go,
}:
buildGoModule (finalAttrs: {
  pname = "webtor-web-ui";
  version = "0-unstable-2026-11-25";

  # ghcr.io/webtor-io/web-ui:main@sha256:08f0a64f... in self-hosted v2.2.4's
  # Dockerfile; the binary's module list matches this commit's go.mod.
  src = fetchFromGitHub {
    owner = "webtor-io";
    repo = "web-ui";
    rev = "0fd55c4c94e0e894fff7ba0a563974a1f5765a78";
    hash = "sha256-x52QmjKbpiTcDYsPDOar2mV2yHAJSgy2eav71LpzFPw=";
  };

  patches = [
    ./web-ui-resolve.patch
    ./web-ui-vault-catalog.patch
    ./web-ui-discover.patch
    ./web-ui-latency.patch
    ./web-ui-filters.patch
    ./web-ui-vault-labels.patch
    ./web-ui-packs.patch
    ./web-ui-cold.patch
    ./web-ui-vault-partial.patch
    ./web-ui-vault-files.patch
    ./web-ui-unmatched.patch
  ];

  vendorHash = "sha256-60tbZF2DukYZd2FN8OwuFWY3VwMhPyWqR0luNT+tdWQ=";

  # the self-hosted image (pin `webtor`) whose web-ui this is
  passthru.forImage = "sha256:86ba8f83b6d19cc499db955adfdc956ad2f07b2cdffca075d2fb41bdf1d48083";
  passthru.templates =
    runCommand "webtor-web-ui-templates"
      {
        nativeBuildInputs = [ go ];
        src = finalAttrs.src;
      }
      ''
        cp -r $src/templates templates
        chmod -R u+w templates
        patch -p1 < ${./web-ui-dub.patch}
        patch -p1 < ${./web-ui-landing.patch}
        grep -q 'action="/dub/new"' templates/partials/file.html
        grep -q 'id="hyper-old-front"' templates/views/discover/index.html
        export HOME=$TMPDIR GOCACHE=$TMPDIR/go GOFLAGS=-mod=mod GO111MODULE=off
        cat > check.go <<'EOF'
        package main

        import (
        	"os"
        	"path/filepath"
        	"strings"
        	"text/template/parse"
        )

        func main() {
        	err := filepath.Walk("templates", func(p string, i os.FileInfo, err error) error {
        		if err != nil || i.IsDir() || !strings.HasSuffix(p, ".html") {
        			return err
        		}
        		b, err := os.ReadFile(p)
        		if err != nil {
        			return err
        		}
        		t := parse.New(p)
        		t.Mode = parse.SkipFuncCheck | parse.ParseComments
        		_, err = t.Parse(string(b), "{{", "}}", map[string]*parse.Tree{})
        		return err
        	})
        	if err != nil {
        		panic(err)
        	}
        }
        EOF
        go run check.go
        cp -r templates $out
      '';

  env.CGO_ENABLED = 0;
  # upstream's Dockerfile: two protobuf packages register the same file
  ldflags = [
    "-s"
    "-w"
    "-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore"
  ];
  subPackages = [ "." ];

  # The patched packages' tests, the regression tests among them (vault
  # catalogs: grouping, ids, posters, empty vault, vault-first streams,
  # release-name title variants (Dune Part One 2021 -> tt1160419); unknown
  # torrent stored before its listing, store outlives a cancelled request,
  # every Torznab page read (page two's release kept, dedupe, slow pages cut),
  # season packs in episode lists (Pumuckl's S2_Pack1 on S02E04-E14 only,
  # by its E30-E40 file names, its file passed to /resolve),
  # torrents bitmagnet never matched found by name (mangled names,
  # a whole run by its file names) and the other works' ones refused,
  # DV/HDR10+ named HDR, UHD kept, other episodes and other works dropped, Wikidata names,
  # a slow indexer's late answer serving the next list, the magnet wait
  # retrying a failed store and finding late metadata, no replayed dead card, no open-instance banner with
  # WEBTOR_EXTERNAL_AUTH, a cold torrent's first try behind a slow
  # torrent-store, bounded warm-ups, upstream's own auth tests); upstream's other
  # packages are not ours to gate.
  checkPhase = ''
    runHook preCheck
    go test -ldflags=-X=google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore \
      github.com/webtor-io/web-ui/services/link_resolver/... \
      github.com/webtor-io/web-ui/services/stremio \
      github.com/webtor-io/web-ui/services/torznab \
      github.com/webtor-io/web-ui/services/auth \
      github.com/webtor-io/web-ui/services/vault \
      github.com/webtor-io/web-ui/handlers/stremio \
      github.com/webtor-io/web-ui/handlers/discover \
      github.com/webtor-io/web-ui/jobs \
      github.com/webtor-io/web-ui/jobs/scripts \
      github.com/webtor-io/web-ui/models
    go test -ldflags=-X=google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore \
      -run 'TestReaper|TestStatus_PartlyStored|TestResolveStatus|TestEveryLocale|TestNoLocale' \
      github.com/webtor-io/web-ui \
      github.com/webtor-io/web-ui/handlers/resource \
      github.com/webtor-io/web-ui/services/i18n
    runHook postCheck
  '';

  meta = {
    description = "Webtor web-ui with the add-on resolve fix";
    homepage = "https://github.com/webtor-io/web-ui";
    license = lib.licenses.mit;
    mainProgram = "web-ui";
  };
})
