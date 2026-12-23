# HyCanvas (https://github.com/hyscaler/HyCanvas, AGPL-3.0): a design editor
# (React/Next.js) and its Go server in one binary, built from the release tag
# without any change (its trademark policy lets only unmodified builds keep
# the name). Used by ../../modules/nixos/hycanvas.
#
# `frontend` is the static Next.js export; the server embeds it (go:embed,
# tag `embed`), as upstream's Dockerfile does. Video export calls `ffmpeg`
# from PATH: the service adds it.
{
  lib,
  buildNpmPackage,
  buildGo126Module,
  fetchFromGitHub,
  fetchurl,
  nodejs_24,
  python3,
  replaceVars,
}:
let
  version = "0.4.1";
  src = fetchFromGitHub {
    owner = "hyscaler";
    repo = "HyCanvas";
    tag = "v${version}";
    hash = "sha256-FmzOVJFLT8Gq4ig5h2rZpPwiyztI3wRB5mBZGJ/GFds=";
  };
  # The UI font upstream's build downloads from Google Fonts (next/font),
  # handed in through Next's own hook for builds without network; Turbopack
  # takes the font file itself only over HTTP, so the build serves it on the
  # sandbox's loopback.
  uiFont = fetchurl {
    url = "https://fonts.gstatic.com/s/plusjakartasans/v12/LDIoaomQNQcsA88c7O9yZ4KMCoOg4Ko20yygg_vb.woff2";
    hash = "sha256-zY25DNlQ4mvIdh9l0yNYi9XNES0ybW0yK8fI6oZ3EhU=";
  };
  fontPort = 8099;
  frontend = buildNpmPackage {
    pname = "hycanvas-frontend";
    inherit version src;
    nodejs = nodejs_24;
    npmDepsHash = "sha256-RFPeCadD+aKkQI8pJEPM8WuzgqO/IFRG6Hx7cMBtmvI=";
    nativeBuildInputs = [ python3 ];
    npmFlags = [ "--ignore-scripts" ];
    env = {
      NEXT_TELEMETRY_DISABLED = "1";
      NEXT_FONT_GOOGLE_MOCKED_RESPONSES = replaceVars ./google-font-responses.js {
        font = "http://127.0.0.1:${toString fontPort}/plus-jakarta-sans.woff2";
      };
    };
    buildPhase = ''
      runHook preBuild
      mkdir fonts-served
      cp ${uiFont} fonts-served/plus-jakarta-sans.woff2
      python3 -m http.server --bind 127.0.0.1 --directory fonts-served ${toString fontPort} &
      fontServer=$!
      npm run build:packages
      npm run build:dist -w frontend
      kill "$fontServer"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      cp -r frontend/out $out
      test -s $out/login/index.html
      runHook postInstall
    '';
    dontFixup = true;
  };
in
buildGo126Module {
  pname = "hycanvas";
  inherit version src;
  modRoot = "backend";
  vendorHash = "sha256-LWw+FPRn6J6d858QwUw2YWvQmhEs5Z2aQSxmGMASr40=";
  subPackages = [ "cmd/api" ];
  tags = [ "embed" ];
  env.CGO_ENABLED = 0;
  ldflags = [
    "-s"
    "-w"
    "-X main.version=${version}"
  ];
  preBuild = ''
    rm -rf internal/webui/public
    cp -r --no-preserve=mode ${frontend} internal/webui/public
  '';
  postInstall = ''
    mv $out/bin/api $out/bin/hycanvas
  '';
  passthru = { inherit frontend; };
  meta = {
    description = "Self-hosted design editor";
    homepage = "https://github.com/hyscaler/HyCanvas";
    license = lib.licenses.agpl3Only;
    mainProgram = "hycanvas";
  };
}
