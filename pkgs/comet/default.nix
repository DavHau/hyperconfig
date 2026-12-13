# Comet (github.com/g0ldyy/comet, GPL-3.0), the Stremio/Nuvio add-on, built
# from the commit the pinned image carries (../../modules/nixos/comet/
# image.nix: v2.59.0 = a3b75ecb; pins.json `comet-native`, frozen: it moves
# with that image) for the native Comet (../../modules/nixos/comet/native.nix).
# Upstream's image installs uv.lock's packages into a venv and runs
# `python -m comet.main` in /app; here nixpkgs' python3Packages supply every
# dependency but three, packaged below at the versions uv.lock names
# (passthru, so each builds on its own):
#   - demagnetize (0.3.0, PyPI) and its click-loglevel (0.7.0),
#   - mediaflow-proxy (2.4.1, PyPI; Comet pins it exactly),
#   - torrent-parse-rank (git 65c24c70, Rust/PyO3 via maturin; the `RTN`
#     and `PTT` modules Comet imports).
# nixpkgs' versions of the rest differ from uv.lock's (newer, as the nightly
# bump moves them); the import check below and checks.comet-native gate it.
# Comet reads comet/templates and comet/assets relative to its working
# directory, so the package keeps the source tree under share/comet (the
# unit's WorkingDirectory) and `comet` runs `python -m comet.main` there
# with the dependencies on PYTHONPATH; its data/ (SQLite) is configured by
# absolute path (DATABASE_PATH) in the module.
{
  lib,
  python313Packages,
  fetchFromGitHub,
  fetchPypi,
  rustPlatform,
  pcre2,
  pkg-config,
  makeWrapper,
}:
let
  # upstream runs CPython 3.13 (requires-python >= 3.13, the image is
  # python:3.13); nixpkgs' default python3 is newer
  ps = python313Packages;
  click-loglevel = ps.buildPythonPackage rec {
    pname = "click-loglevel";
    version = "0.7.0";
    pyproject = true;
    src = fetchPypi {
      pname = "click_loglevel";
      inherit version;
      hash = "sha256-oKYj++Ndh/Za4mb4qyfcx+feEBXAsr3KRcV/PvAfYfU=";
    };
    build-system = [ ps.hatchling ];
    dependencies = [ ps.click ];
    pythonImportsCheck = [ "click_loglevel" ];
    meta.license = lib.licenses.mit;
  };
  demagnetize = ps.buildPythonPackage rec {
    pname = "demagnetize";
    version = "0.3.0";
    pyproject = true;
    src = fetchPypi {
      inherit pname version;
      hash = "sha256-qwI/9y0DzC7TaelKodbVE+V3RzXDre6bxm4nToIHr04=";
    };
    build-system = [ ps.hatchling ];
    dependencies = with ps; [
      anyio
      attrs
      click
      click-loglevel
      colorlog
      httpx
      torf
      yarl
    ];
    pythonRelaxDeps = true;
    pythonImportsCheck = [ "demagnetize.core" ];
    meta.license = lib.licenses.mit;
  };
  mediaflow-proxy = ps.buildPythonPackage rec {
    pname = "mediaflow-proxy";
    version = "2.4.1";
    pyproject = true;
    src = fetchPypi {
      pname = "mediaflow_proxy";
      inherit version;
      hash = "sha256-tDXMABZgp8MpUuxd1eZinO/l/LmoU0/fCQAL+g//2y0=";
    };
    build-system = [ ps.hatchling ];
    dependencies = with ps; [
      fastapi
      aiohttp
      aiohttp-socks
      tenacity
      xmltodict
      pydantic-settings
      gunicorn
      pycryptodome
      uvicorn
      tqdm
      aiofiles
      beautifulsoup4
      lxml
      psutil
    ];
    pythonRelaxDeps = true;
    # what Comet imports (its settings read the environment at import)
    pythonImportsCheck = [
      "mediaflow_proxy.handlers"
      "mediaflow_proxy.utils.http_utils"
    ];
    meta.license = lib.licenses.mit;
  };
  torrent-parse-rank = ps.buildPythonPackage rec {
    pname = "torrent-parse-rank";
    version = "0.1.0-unstable-2026-11-18";
    pyproject = true;
    src = fetchFromGitHub {
      owner = "g0ldyy";
      repo = "torrent-parse-rank";
      rev = "65c24c70e93509a086481959f4ebce5a68a38196";
      hash = "sha256-f88tLrkyCJ8uQaFirsTRSg2r5nBXJYl3qRNX8XUjpHs=";
    };
    cargoDeps = rustPlatform.fetchCargoVendor {
      inherit pname version src;
      hash = "sha256-FvDhSq/8pA5eTdefnI7iyHIsPlhtreA9SBmOPhmOTF4=";
    };
    nativeBuildInputs = [
      rustPlatform.cargoSetupHook
      rustPlatform.maturinBuildHook
      pkg-config
    ];
    buildInputs = [ pcre2 ];
    dependencies = with ps; [
      orjson
      pydantic
      regex
    ];
    pythonRelaxDeps = true;
    pythonImportsCheck = [
      "RTN"
      "PTT"
    ];
    meta.license = lib.licenses.gpl3Plus;
  };

  pin = import ../../modules/nixos/comet/image.nix;
  inherit (pin) rev;
  deps = with ps; [
    aiohttp
    aiohttp-socks
    aiosqlite
    asyncpg
    bencode-py
    curl-cffi
    databases
    demagnetize
    fastapi
    gunicorn
    jinja2
    loguru
    mediaflow-proxy
    orjson
    pydantic-settings
    prometheus-client
    python-multipart
    uvicorn
    xxhash
    cryptography
    websockets
    msgpack
    miniupnpc
    aiofiles
    torrent-parse-rank
  ];
  pythonEnv = ps.python.withPackages (_: deps);
in
ps.buildPythonApplication {
  pname = "comet";
  inherit (pin) version;
  # no build backend: an app tree run from its directory, as upstream's image
  format = "other";
  src = fetchFromGitHub {
    owner = "g0ldyy";
    repo = "comet";
    inherit rev;
    hash = "sha256-wuOBuTsJgGvv3UpmjwJG/jQvfQXDIVWOimaVGfrjn30=";
  };
  nativeBuildInputs = [ makeWrapper ];
  dependencies = deps;
  dontBuild = true;
  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/comet $out/bin
    cp -r comet $out/share/comet/
    # upstream's image: COMET_COMMIT_HASH names the build in the logs and
    # stops the update check from guessing
    makeWrapper ${pythonEnv.interpreter} $out/bin/comet \
      --chdir $out/share/comet \
      --set-default COMET_COMMIT_HASH ${rev} \
      --set-default COMET_BRANCH main \
      --set PYTHONDONTWRITEBYTECODE 1 \
      --set PYTHONUNBUFFERED 1 \
      --add-flags "-m comet.main"
    makeWrapper ${pythonEnv.interpreter} $out/bin/comet-healthcheck \
      --chdir $out/share/comet \
      --add-flags "-m comet.healthcheck"
    runHook postInstall
  '';
  # nixpkgs' dependency versions are not uv.lock's: the whole app must
  # import (settings, routes, every module the API pulls in); the add-on's
  # behaviour is checks.comet-native's.
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    export HOME=$TMPDIR
    ${pythonEnv.interpreter} -c 'import comet.core.models, comet.api.app; print("comet imports ok")'
    runHook postCheck
  '';
  passthru = {
    inherit
      demagnetize
      click-loglevel
      mediaflow-proxy
      torrent-parse-rank
      pythonEnv
      ;
  };
  meta = {
    description = "Stremio add-on answering torrent streams (Comet)";
    homepage = "https://github.com/g0ldyy/comet";
    license = lib.licenses.gpl3Only;
    mainProgram = "comet";
    platforms = lib.platforms.linux;
  };
}
