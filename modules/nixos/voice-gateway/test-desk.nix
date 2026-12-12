# Behaviour tests for the desk half of the voice unlock (./desk.nix):
#   test-desk-poller.py: ./desk.py against a stub of the gateway's
#   /v1/pending (bearer sent, 0600 file, only digit codes, absolute
#   expiry, refused/unreachable -> no code, code never logged).
#   test-desk-widget.luau: the bar plugin (noctalia-plugin/widget.luau)
#   under the plain luau CLI with the noctalia host stubbed.
{ pkgs }:
pkgs.runCommand "voice-unlock-desk-test"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.luau
    ];
    src = pkgs.lib.fileset.toSource {
      root = ./.;
      fileset = pkgs.lib.fileset.unions [
        ./desk.py
        ./test-desk-poller.py
        ./test-desk-widget.luau
        ./noctalia-plugin/widget.luau
      ];
    };
  }
  ''
    set -euo pipefail
    DESK=$src/desk.py python3 $src/test-desk-poller.py
    cat $src/test-desk-widget.luau $src/noctalia-plugin/widget.luau > t.luau
    echo 'runTests()' >> t.luau
    luau t.luau
    touch $out
  ''
