# Offline check of web_extract's residential fallback and `country`
# (../../modules/browser/web-extract, ../../modules/core/patches/
# hermes-web-extract-country.patch); ./web_extract.py lists what it asserts.
# No VM: the plugin runs in the patched hermes venv, its worker is the real
# fetch.py in the extraction interpreter behind ./shim.py (test seams: no
# DNS, no Camoufox), and ./stub.py stands in for the sites and the proxy.
# ./render_cap.py unit-checks fetch.py's byte cap on the proxied browser
# retry (pipe, GuardProxy, rendered) first.
{ pkgs, hermesPackage }:
let
  extractPython = pkgs.python3.withPackages (ps: [
    ps.curl-cffi
    ps.trafilatura
  ]);
  pluginSrc = ../../modules/browser/web-extract;
in
pkgs.runCommand "hyperhermes-web-extract-check" { } ''
  export HOME=$TMPDIR/home HERMES_HOME=$TMPDIR/home/.hermes
  mkdir -p $HERMES_HOME
  cd $TMPDIR
  port=18931
  cat > worker <<EOF
  #!${pkgs.runtimeShell}
  exec ${extractPython}/bin/python3 ${./shim.py} $port $TMPDIR/stub.log "\$@"
  EOF
  chmod +x worker
  cp -r ${pluginSrc} plugin
  chmod -R u+w plugin
  substituteInPlace plugin/__init__.py --replace-fail '@python@' "$TMPDIR/worker"
  ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=stub -days 3650 \
    -keyout key.pem -out cert.pem 2>/dev/null
  cat key.pem cert.pem > stub.pem
  ${extractPython}/bin/python3 ${./stub.py} $port $TMPDIR/stub.log $TMPDIR/stub.pem &
  for _ in $(seq 100); do
    ${pkgs.curl}/bin/curl -s -o /dev/null -x http://127.0.0.1:$port http://open.example.org/ && break
    sleep 0.1
  done
  : > stub.log
  ${extractPython}/bin/python3 ${./render_cap.py} ${pluginSrc}/fetch.py 2>&1 | tee render-cap.log
  [ "''${PIPESTATUS[0]}" = 0 ]
  ${hermesPackage.hermesVenv}/bin/python3 ${./web_extract.py} $TMPDIR/plugin $TMPDIR/worker $port $TMPDIR/stub.log \
    2>&1 | tee web-extract.log
  [ "''${PIPESTATUS[0]}" = 0 ]
  cat render-cap.log web-extract.log > $out
''
