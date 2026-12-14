# Offline check of ../../modules/core/patches/hermes-rewind-guard.patch on
# the patched hermes package: the patch's own pytest files against the
# installed modules, with a real SQLite store. A cut at another row than the
# clicked one is refused and archives nothing; a deep cut needs the token its
# refusal handed out (steers and agent-started turns counted); every cut
# records a receipt; the undo brings back exactly one cut's rows as history
# (never model context) and refuses ranges that are not one cut.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-rewind-guard-check";
  tests = [
    "tests/tui_gateway/test_rewind_guard.py"
    "tests/persistence_sqlite/conversation_store/test_rewind_undo.py"
    "tests/tui_gateway/test_tui_gateway_server_deep_truncate.py"
    "tests/tui_gateway/test_tui_gateway_server_rewind_and_profile_paths.py"
  ];
}
