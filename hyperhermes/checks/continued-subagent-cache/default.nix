# Offline check of ../../modules/core/patches/hermes-continued-subagent-cache-tier.patch
# on the patched hermes package: a subagent whose new turn finds its 5 minute
# prompt cache expired asks for 1 hour from then on; every other session keeps
# its tier. Plus the existing cache tier tests it must not break.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-continued-subagent-cache-check";
  tests = [
    "tests/agent/prompt_cache_lifecycle/test_continued_subagent_tier.py"
    "tests/agent/prompt_cache_lifecycle/test_backtest_rulings.py"
    "tests/agent/subagents/test_delegate_child_cache_ttl.py"
    "tests/agent/test_prompt_cache_ttl_auto.py"
    "tests/agent/test_prompt_cache_ttl_finite.py"
  ];
}
