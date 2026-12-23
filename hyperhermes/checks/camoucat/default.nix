# web_extract's browser retry for real, offline: fetch.py's render()
# (../../modules/browser/web-extract) drives the pinned browser build through
# the camoucat library and Playwright against a page on loopback, under
# strace (./render.py lists what it asserts). Catches a Playwright or a
# browser build that no longer fit each other, and any phone-home: the page
# answers as Cloudflare's challenge does, which upstream's telemetry reports.
{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [
    ps.curl-cffi
    ps.trafilatura
    (ps.callPackage ../../pkgs/camoufox/python.nix { })
  ]);
  camoucat = pkgs.callPackage ../../pkgs/camoufox/browser.nix { };
in
pkgs.runCommand "hyperhermes-camoucat-check" { nativeBuildInputs = [ pkgs.strace ]; } ''
  export HOME=$TMPDIR/home LANG=C.UTF-8 CAMOUCAT_TELEMETRY=1 DO_NOT_TRACK=0
  mkdir -p $HOME
  timeout 300 strace -f -qq -s 80 -e trace=connect,sendto,sendmsg,sendmmsg -o net.strace \
    ${python}/bin/python3 ${./render.py} \
    ${../../modules/browser/web-extract/fetch.py} ${camoucat}/lib/camoucat/camoucat 2>&1 | tee log
  [ "''${PIPESTATUS[0]}" = 0 ]
  grep -oE 'sa_family=AF_INET6?,[^}]*' net.strace | sort | uniq -c | tee inet
  # The trace saw the browser's own connections, and only loopback, no DNS.
  grep -q 'inet_addr("127.0.0.1")' inet
  if grep -v 'inet_addr("127.0.0.1")' inet || grep 'htons(53)' inet; then
    echo "a connection to another host was attempted" >&2
    exit 1
  fi
  cat log inet > $out
''
