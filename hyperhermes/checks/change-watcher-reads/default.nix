# Offline check of ../../modules/core/patches/hermes-change-watcher-journal-reads.patch
# on the patched hermes package: a sessions.changed notice reads only the
# rows the change journal names, random changes give the same notices as a
# read of every row, and a lost journal reads them all. Plus the existing
# watcher tests it must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-change-watcher-reads-check";
  tests = [
    "tests/tui_gateway/test_change_watcher_journal_reads.py"
    "tests/tui_gateway/test_change_watcher_large_profile.py"
    "tests/tui_gateway/test_change_watcher_sessions.py"
    "tests/tui_gateway/test_change_watcher_restore.py"
    "tests/tui_gateway/test_change_notice_characterization.py"
  ];
}
