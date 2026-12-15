# Webtor's web-ui (the Go server inside ghcr.io/webtor-io/self-hosted),
# built from the commit the pinned image carries, with ./web-ui-resolve.patch
# for the Stremio add-on:
#   - /resolve registers a stream's magnet with rest-api before it picks the
#     file to play (upstream picks first: a Torznab result Webtor had not
#     stored answered 404 "torrent has no video file");
#   - that store is detached from the request (2 min, coalesced per hash):
#     a player giving up after a few seconds no longer cancels the metadata
#     fetch, its retry finds the torrent; /resolve waits at most 25 s;
#   - a stream list starts the metadata fetch of its first 5 uncached
#     indexer results, so the one picked is usually there already;
#   - Torznab results are capped per resolution (4k 8, 1080p 8, 720p 4,
#     other 4) instead of 30 by seeders (1080p pushed every UHD release
#     out), the stream name carries HDR/DV, and the default resolution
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
#   - ./web-ui-vault-catalog.patch: "Webtor vault" catalogs (movie, series)
#     of the user's Vault pledges with Stremio ids (bitmagnet by infohash,
#     else the name in Cinemeta; Cinemeta's name/poster; unidentified ones
#     as wtv:<infohash> with their own meta), the vault torrents first in
#     every matching stream list, every catalog named (manifest 0.2.0);
#     env STREMIO_VAULT_BITMAGNET_URL / STREMIO_VAULT_CINEMETA_URL;
#   - ./web-ui-webdav-vault.patch: /webdav/vault/ (token scope webdav:read
#     only), a READ-ONLY WebDAV tree of the token owner's Vault (one folder
#     per kept torrent, its files inside; a file GET is a 307 to its signed
#     link, Range is the file server's; every writing method 405), hrefs
#     rooted at /webdav (the public path ../nuvio-addon/front.nix serves it
#     on, never the token); upstream's PROPFIND now lists the collection
#     itself first (RFC 4918; players read it; this also changes upstream's
#     /webdav/fs/ and S3-less listings: keep it on the next rebase). Upstream's library tree
#     (/webdav/fs/, webdav:read+write) is untouched and unexposed;
#   - WEBTOR_EXTERNAL_AUTH=true: an instance without an administrator
#     password is not flagged "open" (no "set a password" banner on every
#     page): pocket-id gates access in front. The auto-admin stays.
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

  # ghcr.io/webtor-io/web-ui:main@sha256:08f0a64f... in self-hosted v2.2.3's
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
    ./web-ui-webdav-vault.patch
  ];

  vendorHash = "sha256-60tbZF2DukYZd2FN8OwuFWY3VwMhPyWqR0luNT+tdWQ=";

  # the self-hosted image (pin `webtor`) whose web-ui this is
  passthru.forImage = "sha256:0aa8bff5ca4b7ef13290e87d3c45f442e56ecc6074350271ff60441afe56bfc0";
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
  # catalogs: grouping, ids, posters, empty vault, vault-first streams; unknown
  # torrent stored before its listing, store outlives a cancelled request,
  # UHD kept, other episodes and other works dropped, Wikidata names, no open-instance banner with
  # WEBTOR_EXTERNAL_AUTH, upstream's own auth tests; the WebDAV vault tree:
  # only the owner's vault, read-only, token scope, no token in hrefs); upstream's other
  # packages are not ours to gate.
  checkPhase = ''
    runHook preCheck
    go test -ldflags=-X=google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore \
      github.com/webtor-io/web-ui/services/link_resolver/... \
      github.com/webtor-io/web-ui/services/stremio \
      github.com/webtor-io/web-ui/services/torznab \
      github.com/webtor-io/web-ui/services/auth \
      github.com/webtor-io/web-ui/services/libfs \
      github.com/webtor-io/web-ui/services/webdav/... \
      github.com/webtor-io/web-ui/handlers/webdav \
      github.com/webtor-io/web-ui/handlers/stremio \
      github.com/webtor-io/web-ui/models
    runHook postCheck
  '';

  meta = {
    description = "Webtor web-ui with the add-on resolve fix";
    homepage = "https://github.com/webtor-io/web-ui";
    license = lib.licenses.mit;
    mainProgram = "web-ui";
  };
})
