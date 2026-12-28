# Offline check of ../../modules/core/patches/hermes-mcp-lazy-absent-ttl.patch
# on the patched hermes package: the patch's own pytest file plus
# upstream's lazy schema-cache journeys (v1: tests/tools/mcp/) against the
# installed modules. A tools/list
# without ttlMs leaves a cache entry that a `lazy: true` server can start
# from; a sent ttlMs keeps its meaning.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-mcp-lazy-check";
  tests = [
    "tests/tools/test_mcp_schema_cache_absent_ttl.py"
    # hermes-mcp-reconnect-interval.patch
    "tests/tools/test_mcp_reconnect_interval.py"
    "tests/tools/mcp/test_mcp_trust_and_capabilities.py"
  ];
}
