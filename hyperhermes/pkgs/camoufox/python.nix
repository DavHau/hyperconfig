# The camoucat Python library (fingerprint generation + launch options;
# camoufox until its 2026-12 rename) with every runtime download and its
# telemetry removed. Three PyPI packages: `camoucat`, a wrapper that pins one
# `camoucore` and the browser build tested with it; `camoucore`, the code
# (`import camoucat` is camoucore.camoucat); and `camoufox`, the old import
# name (passthru.camoufox).
#
# Nothing in it uses the network (./offline.py, proven at build time by
# ./offline_check.py): the browser comes from ./browser.nix via
# executable_path, fpgen's model is a fixed-output fetch baked into fpgen,
# there is no GeoIP lookup, and the anti-bot telemetry that upstream sends by
# default (outcome counts and the proxy provider's domain, to
# api.camoufox.com) is off for every caller, whatever it passes.
{
  lib,
  python,
  buildPythonPackage,
  fetchPypi,
  fetchurl,
  pkgs,
  unzip,
  poetry-core,
  setuptools,
  click,
  greenlet,
  httpx,
  indexed-zstd,
  inquirer,
  language-tags,
  nodejs,
  numpy,
  orjson,
  platformdirs,
  pyee,
  pysocks,
  pyyaml,
  requests,
  rich,
  rich-click,
  screeninfo,
  typing-extensions,
  ua-parser,
  zstandard,
}:
let
  # The model camoucore 0.8.3 pins in core/src/fpgen-model.json.
  fpgenModel = fetchurl {
    url = "https://github.com/scrapfly/fingerprint-generator/releases/download/model-2/2026/model-release.zip";
    sha256 = "6530b8322cdaa4ec042921c8d9a0369a0e6e0269ba636c01a7203e4a2f109936";
  };

  fpgen = buildPythonPackage rec {
    pname = "fpgen";
    version = "1.3.0";
    pyproject = true;
    src = fetchPypi {
      inherit pname version;
      hash = "sha256-AXzBXq83PswEEEvI49QX1KJIqcPD6TcW+UrF62QqU0w=";
    };
    build-system = [ poetry-core ];
    dependencies = [
      click
      httpx
      indexed-zstd
      numpy
      orjson
      zstandard
    ];
    # fpgen re-downloads (TLS verification off) when its model is older than
    # five weeks; store files are always "old", and the model is pinned here.
    postPatch = ''
      substituteInPlace fpgen/pkgman.py --replace-fail \
        'return all(datetime.fromtimestamp(f.stat().st_mtime) >= cutoff for f in file_list)' \
        'return True'
    '';
    nativeBuildInputs = [ unzip ];
    postInstall = ''
      unzip -d $out/${python.sitePackages}/fpgen/data ${fpgenModel}
    '';
    pythonImportsCheck = [ "fpgen" ];
  };

  # The newest Playwright inside camoucore's range (<1.63). nixpkgs' is newer
  # and does not work: 1.65 sends Firefox a download option the browser's
  # Juggler refuses (every new page fails, 158 and 159.0-beta.48 alike) and
  # renamed the private modules camoucore patches. Microsoft's wheel, with
  # nixpkgs' Node.js in place of the bundled one. Callers that import
  # playwright themselves take this one (passthru.playwright).
  # ../../checks/camoucat launches library, Playwright and browser together.
  playwright = buildPythonPackage rec {
    pname = "playwright";
    version = "1.62.0";
    format = "wheel";
    src = fetchPypi {
      inherit pname version format;
      dist = "py3";
      python = "py3";
      platform = "manylinux1_x86_64";
      hash = "sha256-ujO65qE7PZ01THUcthivNX0g/h1Xdny8zlIHm77xetM=";
    };
    dependencies = [
      greenlet
      pyee
    ];
    postInstall = ''
      driver=$out/${python.sitePackages}/playwright/driver
      rm $driver/node
      ln -s ${lib.getExe nodejs} $driver/node
    '';
    pythonImportsCheck = [ "playwright.sync_api" ];

    meta = {
      description = "Playwright for Python, the release camoucore supports";
      homepage = "https://github.com/microsoft/playwright-python";
      license = lib.licenses.asl20;
      platforms = [ "x86_64-linux" ];
    };
  };

  # humanize's mouse paths: one build for both libraries, web-bench has both.
  inherit (python.pkgs.callPackage ../captchakraken/python.nix { }) myuri;

  camoucore = buildPythonPackage rec {
    pname = "camoucore";
    version = "0.8.3";
    pyproject = true;
    src = fetchPypi {
      inherit pname version;
      hash = "sha256-bKGX4uw5EUPSyqCTkpvfaAdguf1bxtpLGq9QeuUJEZs=";
    };
    build-system = [ setuptools ];
    dependencies = [
      fpgen
      inquirer
      language-tags
      myuri
      numpy
      platformdirs
      playwright
      pysocks
      pyyaml
      requests
      rich
      rich-click
      screeninfo
      typing-extensions
      ua-parser
    ];
    postPatch = ''
      cp ${./offline.py} core/src/_offline.py
      for f in core/src/{ip,download,launcher/pkgman,launcher/cli}.py \
        camoucat/src/{ip,pkgman}.py camouwolf/src/pkgman.py; do
        substituteInPlace $f --replace-fail \
          'import requests' 'from camoucore._offline import requests'
      done
      substituteInPlace core/src/telemetry.py \
        --replace-fail 'import urllib.request' 'from camoucore._offline import urllib' \
        --replace-fail 'https://api.camoufox.com/v1/telemetry/antibot' "" \
        --replace-fail '    if setting is False:' '    if True:  # Nix: never'
      substituteInPlace camoucat/src/camoucat.defaults.json camouwolf/src/camouwolf.defaults.json \
        --replace-fail $'"telemetry": {\n    "default": true' $'"telemetry": {\n    "default": false'
      # With maxminddb in the environment a proxied launch would look up its
      # exit IP and download a GeoIP database.
      substituteInPlace core/src/geolocation.py --replace-fail \
        'ALLOW_GEOIP = True' 'ALLOW_GEOIP = False  # Nix'
      # The pinned model is already inside fpgen (read-only store); skip the
      # installer, which would download it or try to re-date the files.
      substituteInPlace core/src/fpgen_model.py --replace-fail \
        '    if os.getenv(CUSTOM_MODEL_ENV):' \
        '    if True:  # Nix: fpgen ships the pinned model'
      # The host-GPU probe runs in a child interpreter, which in a wrapped
      # application (web-bench) finds no library but by this path.
      substituteInPlace core/src/launcher/host_rendering.py --replace-fail \
        "filter(None, (str(holder), child_env.get('PYTHONPATH')))" \
        "filter(None, (str(holder), *sys.path))"
      # `python -m` would import from the working directory first, which may
      # be a checkout or workspace someone else writes.
      substituteInPlace core/src/launcher/host_rendering.py --replace-fail \
        "[sys.executable, '-m', module]" "[sys.executable, '-P', '-m', module]"
    '';
    pythonImportsCheck = [ "camoucore.camoucat" ];
    postInstallCheck = ''
      PYTHONPATH=$out/${python.sitePackages}:$PYTHONPATH \
        ${python.interpreter} ${./offline_check.py} $out/${python.sitePackages}
    '';

    meta = {
      description = "The Camoucat launcher and the core it shares with Camouwolf";
      homepage = "https://github.com/CamouBrowser/camoucore";
      license = lib.licenses.mit;
    };
  };

  # The build this release was tested with; compared below.
  browserVersion = (pkgs.callPackage ./browser.nix { }).version;

  camoucat = buildPythonPackage rec {
    pname = "camoucat";
    version = "0.5.12";
    pyproject = true;
    src = fetchPypi {
      inherit pname version;
      hash = "sha256-ZzgiaQyZKvz6gCjWLFOsKouwK/COD18PkPn7dtFw0QU=";
    };
    build-system = [ poetry-core ];
    dependencies = [ camoucore ];
    pythonImportsCheck = [
      "camoucat"
      "camoucat.sync_api"
      "camoucat.humanize"
    ];
    postInstallCheck = ''
      PYTHONPATH=$out/${python.sitePackages}:$PYTHONPATH ${python.interpreter} -c '
      from camoucat.browser_pin import load_pin
      assert load_pin().spec == "${browserVersion}", f"./browser.nix is ${browserVersion}, camoucat pins {load_pin().spec}"
      '
    '';
    passthru = {
      inherit
        camoucore
        camoufox
        fpgen
        playwright
        ;
    };

    meta = {
      description = "Launch-option and fingerprint library for the Camoucat browser";
      homepage = "https://github.com/daijro/camoucat";
      license = lib.licenses.mit;
    };
  };

  # Upstream's shim for code that still says `import camoufox` (it warns);
  # flake output camoufox-python. Nothing in this repository imports it. It
  # also keeps `inputs-bump-pins guard` checkable for the bump that brought
  # the rename: the guard reads main's registry, whose camoufox-python pin
  # names this package in this file. Free to go after that.
  camoufox = buildPythonPackage rec {
    pname = "camoufox";
    version = "0.5.11";
    pyproject = true;
    src = fetchPypi {
      inherit pname version;
      hash = "sha256-4EHp/ZUooDUj7RpR9jkg6avtCrPpJBtzRWfZjenpNEk=";
    };
    build-system = [ poetry-core ];
    dependencies = [ camoucat ];
    pythonImportsCheck = [ "camoufox.sync_api" ];

    meta = {
      description = "The camoucat library under its former name";
      homepage = "https://github.com/daijro/camoucat";
      license = lib.licenses.mit;
    };
  };
in
camoucat
