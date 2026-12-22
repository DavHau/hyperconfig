# Offline check of ../../modules/core/patches/hermes-claude-opus-5-6.patch on
# the patched hermes package: Opus 5.6 keeps thinking on when asked off (a
# disable 400s), prices like Opus 5.5 and is in the static catalogs. Plus
# upstream's thinking-disable and pricing tests the patch touches.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-claude-opus-5-6-check";
  tests = [
    "tests/agent/test_claude_opus_5_6.py"
    "tests/agent/test_anthropic_thinking_disable.py"
    "tests/agent/test_usage_pricing.py"
  ];
}
