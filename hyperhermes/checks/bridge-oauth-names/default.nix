# Offline check of ../../modules/core/patches/hermes-bridge-oauth-wire-names.patch
# and hermes-oauth-skill-wire-name.patch on the patched hermes package: the
# names an Anthropic OAuth prompt shows work. tool_describe and tool_call
# resolve its tool names, skill_view its skill names. Plus the existing bridge
# and adapter tests.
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
    "tests/agent/test_oauth_skill_wire_names.py"
    "tests/agent/test_anthropic_adapter.py"
  ];
}
