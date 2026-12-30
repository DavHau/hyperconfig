# The CaptchaKraken engine (grid/checkbox detection + the HTTP planner) as a
# client of a self-hosted model server (VLLM_BASE_URL, e.g. llama-server).
# Never downloads or reports anything: no Hub prompt lookup, no outcome POST,
# no local vLLM autostart, no endpoint but VLLM_BASE_URL (5.x's `fetch`
# install state ~/.captchakraken/selfhost.json and the credentials file's
# base URL are ignored), and the pip/hf/Hub commands removed: `fetch`,
# `update`, `server`, `start`, `demo`, with their modules (updater,
# selfhost, demo) and the bundled pointer model server (`pointer/`, loads
# weights with transformers' from_pretrained; ours is llama-server on vit).
# `attach` (5.4: solves in any browser whose CDP URL it is given) is removed
# too: the agents' browser is reached through camofox-browser only.
# LGPL-3.0-only since 4.x (3.x was source-available).
{
  lib,
  python,
  buildPythonPackage,
  fetchPypi,
  av,
  numpy,
  pillow,
  pydantic,
  python-dotenv,
  requests,
  scipy,
}:
let
  # The mouse paths (LGPL-3.0-or-later).
  cursory = buildPythonPackage rec {
    pname = "cursory";
    version = "2.1.0";
    format = "wheel";
    src = fetchPypi {
      inherit pname version format;
      dist = "py3";
      python = "py3";
      hash = "sha256-7uVmkApvA1bF/gy5cvs7+Rvs5qEY53AOV27FDZdMgR4=";
    };
    dependencies = [ numpy ];
    pythonRelaxDeps = [ "numpy" ];
    pythonImportsCheck = [ "cursory" ];
  };
  # Human mouse paths and keystroke timing on top of cursory (LGPL-3.0-or-later).
  # Pure computation: no I/O beyond its bundled data files. The version
  # camoucore pins exactly (../camoufox/python.nix uses this build).
  myuri = buildPythonPackage rec {
    pname = "myuri";
    version = "5.1.5";
    format = "wheel";
    src = fetchPypi {
      inherit pname version format;
      dist = "py3";
      python = "py3";
      hash = "sha256-yoWEGqmKubyGFwFtwWhR6r82jzB2GL+pePPZNzoGi4Q=";
    };
    dependencies = [ cursory ];
    pythonImportsCheck = [ "myuri" ];
  };
in
buildPythonPackage rec {
  pname = "captchakraken";
  version = "5.5.0";
  format = "wheel";
  src = fetchPypi {
    inherit pname version format;
    dist = "py3";
    python = "py3";
    hash = "sha256-Mpfq81m4wsdbafwPrFFDvzzyy2vkW7C7Mtsh0ZRSu/E=";
  };
  dependencies = [
    av
    cursory
    myuri
    numpy
    pillow
    pydantic
    python-dotenv
    requests
    scipy
  ];
  # Upstream pins every dependency exactly; nixpkgs has its own versions.
  pythonRelaxDeps = true;

  # A wheel has no source tree to patch before install.
  postInstall = ''
    pkg=$out/${python.sitePackages}/captchakraken
    substituteInPlace $pkg/prompts.py --replace-fail \
      'os.getenv(_DISABLE_FETCH_ENV, "0") != "1"' 'False'
    substituteInPlace $pkg/planner.py --replace-fail \
      'os.getenv(_REPORT_OUTCOME_ENV, "1") == "0"' 'True'
    substituteInPlace $pkg/config.py \
      --replace-fail \
        'os.getenv("CAPTCHA_KRAKEN_AUTOSTART", "1") != "0"' 'False' \
      --replace-fail \
        'return _selfhost_cached(str(path), path.stat().st_mtime_ns)' 'return {}' \
      --replace-fail \
        'return _first_present(_read_credentials_file(), _BASE_URL_NAMES)' 'return ""'
    substituteInPlace $pkg/cli.py \
      --replace-fail '    "server": _server,' "" \
      --replace-fail '    "start": _start,' "" \
      --replace-fail '    "demo": _demo,' "" \
      --replace-fail '    "fetch": _fetch,' "" \
      --replace-fail '    "update": _fetch,' "" \
      --replace-fail '    "attach": _attach,' ""
    substituteInPlace $pkg/__init__.py \
      --replace-fail 'from .attach import AttachResult, solve_over_cdp' 'AttachResult = solve_over_cdp = None  # Nix: removed'
    rm -r $pkg/updater.py $pkg/selfhost.py $pkg/demo.py $pkg/attach.py $pkg/pointer
    # vLLM would load the removed pointer plugin from this entry point.
    sed -i '/^\[vllm.general_plugins\]/,$d' $out/${python.sitePackages}/captchakraken-${version}.dist-info/entry_points.txt
  '';
  pythonImportsCheck = [
    "captchakraken"
    "captchakraken.cli"
    "captchakraken.page_solver"
    "captchakraken.solver"
  ];

  passthru = { inherit cursory myuri; };

  meta = {
    description = "Captcha-solving engine for a self-hosted CaptchaKraken model";
    homepage = "https://github.com/CaptchaKraken/CaptchaKraken";
    license = lib.licenses.lgpl3Only;
    mainProgram = "captchakraken";
  };
}
