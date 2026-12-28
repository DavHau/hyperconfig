# Offline check of ../../modules/core/patches/hermes-prompt-cache-generation-kept.patch
# on the patched hermes package: the prompt cache's context generation costs
# the same for a chat of any length and always equals the count of its
# archived rows, whoever writes. Plus the existing prompt-cache clock tests it
# must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-prompt-cache-generation-check";
  tests = [
    "tests/persistence_sqlite/conversation/test_prompt_cache_generation_cost.py"
    "tests/persistence_sqlite/conversation/test_lineage_latest_page_cost.py"
    "tests/contracts/conversation/test_prompt_cache_clock_contract.py"
    "tests/contracts/workers/test_worker_cache_clock_contract.py"
    "tests/agent/test_prompt_cache_clock_persistence.py"
  ];
}
