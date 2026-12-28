# Offline check of ../../modules/core/patches/hermes-bridge-oauth-wire-names.patch
# on the patched hermes package: tool_describe and tool_call resolve the tool
# names an Anthropic OAuth prompt shows. Plus the existing bridge tests.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-bridge-oauth-names-check";
  tests = [
    "tests/tools/test_bridge_oauth_wire_names.py"
    "tests/tools/test_deferral_fixes.py"
    "tests/tools/test_tool_search.py"
    "tests/agent/test_anthropic_mcp_prefix_strip.py"
  ];
}
