# The add-on's Python package (./app) and PyThaiNLP, which nixpkgs lacks
# (5.4.1 from PyPI, Apache-2.0; its core needs nothing but the standard
# library: newmm word segmentation over its bundled dictionary). The unit
# tests (./app/tests) run in the build's checkPhase.
{
  lib,
  python3Packages,
  fetchPypi,
}:
let
  ps = python3Packages;
  pythainlp = ps.buildPythonPackage rec {
    pname = "pythainlp";
    version = "5.4.1";
    format = "wheel";
    src = fetchPypi {
      inherit pname version;
      format = "wheel";
      dist = "py3";
      python = "py3";
      hash = "sha256-3DscvBq7lU9nzDQEgG9HJPxmcCEcszN03NaewvD4H0U=";
    };
    # no network corpus downloads at import; data dir set by the unit
    preInstallCheck = ''
      export PYTHAINLP_DATA=$(mktemp -d)
    '';
    pythonImportsCheck = [ "pythainlp.tokenize" ];
    meta.license = lib.licenses.asl20;
  };
in
ps.buildPythonApplication {
  pname = "subtitle-ai";
  version = "1.0.0";
  pyproject = true;
  src = ./app;
  build-system = [ ps.setuptools ];
  dependencies = [
    ps.aiohttp
    pythainlp
  ];
  nativeCheckInputs = [ ps.pytestCheckHook ];
  preCheck = ''
    export PYTHAINLP_DATA=$(mktemp -d)
  '';
  pythonImportsCheck = [ "subtitle_ai.server" ];
  passthru = { inherit pythainlp; };
  meta = {
    description = "Stremio subtitles add-on: Thai subtitles translated on the fly by an LLM";
    mainProgram = "subtitle-ai";
  };
}
