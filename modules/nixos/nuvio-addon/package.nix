# The add-on's Python package (./app). The unit tests (./app/tests) run in
# the build's checkPhase.
{ python3Packages }:
let
  ps = python3Packages;
in
ps.buildPythonApplication {
  pname = "nuvio-addon";
  version = "1.0.0";
  pyproject = true;
  src = ./app;
  build-system = [ ps.setuptools ];
  dependencies = [
    ps.aiohttp
    ps.cryptography
    ps.segno
  ];
  nativeCheckInputs = [
    ps.pytestCheckHook
  ];
  pythonImportsCheck = [ "nuvio_addon.server" ];
  meta = {
    description = "One Stremio/Nuvio add-on per person behind a short link";
    mainProgram = "nuvio-addon";
  };
}
