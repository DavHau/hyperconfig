# Offline check of the generic-secret tools' own code (../../modules/vault-request/plugin/secret_tools.py)
# against the real store (../../modules/core/vault_secrets.py), with only the socket between them
# replaced. Handlers are called without the plugin's result hook, so a value in a raw result fails
# here even where the hook would have masked it. Plus: the link page shows the commands warning for
# exactly what it stores with exec. The same tools end to end: ../secret-request.
{ pkgs, hermesPackage }:
pkgs.runCommand "hyperhermes-secret-tools-check" { nativeBuildInputs = [ pkgs.bash ]; } ''
  export HOME=$TMPDIR/home HERMES_HOME=$TMPDIR/home/.hermes PYTHONDONTWRITEBYTECODE=1
  mkdir -p $HERMES_HOME
  ${hermesPackage.hermesVenv}/bin/python3 ${./test.py} \
    ${../../modules/core} ${../../modules/vault-request} 2>&1 | tee $out
  [ "''${PIPESTATUS[0]}" = 0 ]
''
