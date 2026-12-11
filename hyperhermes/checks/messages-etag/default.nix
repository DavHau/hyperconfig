# Offline check of ../../modules/core/patches/hermes-dashboard-messages-etag.patch
# on the patched hermes package: the patch's own pytest file
# (tests/hermes_cli/test_session_messages_etag.py; the wheel drops tests/,
# so it is taken from the patch) against the installed modules. An
# unchanged history page answers If-None-Match with a bodiless 304; any
# change the page shows (append, tool row, edit, rewrite) changes the tag,
# a write to another session does not.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-messages-etag-check";
  tests = [
    "tests/hermes_cli/test_session_messages_etag.py"
  ];
}
