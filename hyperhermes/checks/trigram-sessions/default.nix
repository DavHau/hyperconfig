# Offline check of ../../modules/core/patches/hermes-trigram-follows-session.patch
# on the patched hermes package: the trigram index holds exactly the messages
# its view shows, also when a session changes its source or delegate marker
# after messages were stored, and an existing store gets the new triggers
# without a rebuild. Plus the existing tests of the index it must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-trigram-sessions-check";
  tests = [
    "tests/persistence_sqlite/core/test_fts_trigram_session_moves.py"
    "tests/persistence_sqlite/core/test_fts_trigram_subagent_exclusion.py"
    "tests/persistence_sqlite/core/test_fts_trigram_cron_exclusion.py"
    "tests/persistence_sqlite/core/test_fts_update_of_narrowing.py"
    "tests/persistence_sqlite/core/test_fts_index_fail_open.py"
    "tests/persistence_sqlite/core/test_fts_layout_drift.py"
  ];
}
