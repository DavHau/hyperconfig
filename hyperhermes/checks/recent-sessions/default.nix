# Offline check of ../../modules/core/patches/hermes-dashboard-disk-reads.patch,
# hermes-roster-poll-reads.patch and hermes-dashboard-start-reads.patch on the patched hermes package: a poll of the newest sessions costs the same
# in a store of any size, and under random writes every answer equals the full
# ranking. Plus the existing tests of the session list it must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-recent-sessions-check";
  tests = [
    "tests/persistence_sqlite/conversation/test_recent_page_cost.py"
    "tests/persistence_sqlite/conversation/test_roster_poll_reads.py"
    "tests/persistence_sqlite/conversation/test_gateway_sessions_cost.py"
    "tests/persistence_sqlite/conversation/test_listing_page_first.py"
    "tests/persistence_sqlite/conversation/test_session_list_index_choice.py"
    "tests/persistence_sqlite/conversation/test_show_subagents_listing.py"
    "tests/persistence_sqlite/conversation_store/test_session_listing.py"
    "tests/persistence_sqlite/conversation_store/test_compression_chain_projection.py"
    "tests/persistence_sqlite/conversation_store/test_compression_created_source.py"
    "tests/contracts/conversation/test_sessions_contract.py"
    "tests/tui_gateway/test_change_watcher_journal_reads.py"
    "tests/tui_gateway/test_profiles_list_canonical_session.py"
    "tests/tui_gateway/test_profiles_list_worker_session.py"
    "tests/tui_gateway/test_profiles_list_session_field_cache.py"
  ];
}
