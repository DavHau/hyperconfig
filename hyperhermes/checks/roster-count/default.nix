# Offline check of ../../modules/core/patches/hermes-roster-count-kept.patch
# and hermes-dashboard-start-reads.patch on the patched hermes package: a poll of the roster reads the same little
# from a chat of any length while messages are added, and its message count
# always equals the full count, whoever writes. Plus the existing tests of the
# count and of the roster it must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-roster-count-check";
  tests = [
    "tests/persistence_sqlite/conversation/test_display_count_cost.py"
    "tests/persistence_sqlite/conversation/test_display_count_kept.py"
    "tests/persistence_sqlite/conversation/test_compacted_tool_paints_once.py"
    "tests/persistence_sqlite/conversation_store/test_compaction_text_carry.py"
    "tests/persistence_sqlite/conversation_store/test_compaction_carry_timestamp.py"
    "tests/persistence_sqlite/conversation_store/test_steer_sidecar_display_identity.py"
    "tests/contracts/conversation/test_stored_reads_contract.py"
    "tests/contracts/conversation/test_message_verbs_contract.py"
    "tests/contracts/conversation/test_compacted_tool_display_contract.py"
    "tests/tui_gateway/test_profiles_list_canonical_session.py"
  ];
}
