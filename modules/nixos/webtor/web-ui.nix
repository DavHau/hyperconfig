# Webtor's web-ui (the Go server inside ghcr.io/webtor-io/self-hosted),
# built from the commit the pinned image carries, with ./web-ui-resolve.patch:
# the Stremio add-on's /resolve registers a stream's magnet with rest-api
# before it picks the file to play. Upstream picks first, so a Torznab
# result (bitmagnet) Webtor has not stored yet answered 404 ("torrent has
# no video file"). ./default.nix mounts this binary over the image's
# /app/web-ui/web-ui. Drop it once upstream fixes the order; an image bump
# fails the assertion in ./default.nix until `rev` (and its hashes) follow
# the new image's web-ui commit.
{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:
buildGoModule {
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

  patches = [ ./web-ui-resolve.patch ];

  vendorHash = "sha256-60tbZF2DukYZd2FN8OwuFWY3VwMhPyWqR0luNT+tdWQ=";

  # the self-hosted image (pin `webtor`) whose web-ui this is
  passthru.forImage = "sha256:0aa8bff5ca4b7ef13290e87d3c45f442e56ecc6074350271ff60441afe56bfc0";

  env.CGO_ENABLED = 0;
  # upstream's Dockerfile: two protobuf packages register the same file
  ldflags = [
    "-s"
    "-w"
    "-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore"
  ];
  subPackages = [ "." ];

  # The patched package's tests, the regression test among them (an unknown
  # torrent's magnet is stored before its listing); upstream's other
  # packages are not ours to gate (some need a database).
  checkPhase = ''
    runHook preCheck
    go test -ldflags=-X=google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore \
      github.com/webtor-io/web-ui/services/link_resolver/...
    runHook postCheck
  '';

  meta = {
    description = "Webtor web-ui with the add-on resolve fix";
    homepage = "https://github.com/webtor-io/web-ui";
    license = lib.licenses.mit;
    mainProgram = "web-ui";
  };
}
