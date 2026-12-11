# Behavior tests for noctalia-anthropic-usage (see default.nix):
#   test-poller.py: the state file the bar widget consumes — accounts from
#   TeamClaude's /teamclaude/status fetched with the client key as
#   x-api-key, weekly + Fable ratios as percents, reset epoch ms passed
#   through, previous values kept stale on any failure (HTTP error, wrong
#   key, missing key file, bad response). Local HTTP stub, no network.
#   test-widget.luau: the bar widget (plugin/usage.luau) under the plain luau
#   CLI with the noctalia host stubbed: one mini-bar per account (widths and
#   the gap fallback at 2 to 26 accounts, physical-pixel snapping, the 80 %
#   colour threshold, Fable tick, blocked cap, unknown stub, stale
#   opacity), tooltip rows, vertical bar, hidden without accounts.
{ pkgs }:
pkgs.runCommand "noctalia-anthropic-usage-test"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.luau
    ];
    # Only the files the test reads; unrelated edits here don't re-run it.
    src = pkgs.lib.fileset.toSource {
      root = ./.;
      fileset = pkgs.lib.fileset.unions [
        ./poller.py
        ./test-poller.py
        ./plugin/usage.luau
        ./test-widget.luau
      ];
    };
  }
  ''
    set -euo pipefail
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    POLLER=$src/poller.py python3 $src/test-poller.py
    # luau has no io: the test's prelude stubs the host, the widget follows.
    cat $src/test-widget.luau $src/plugin/usage.luau > widget-test.luau
    echo 'runTests()' >> widget-test.luau
    luau widget-test.luau
    touch $out
  ''
