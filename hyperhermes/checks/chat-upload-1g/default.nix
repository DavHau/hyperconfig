# Offline check of ../../modules/core/patches/hermes-chat-upload-1g.patch on
# the patched hermes package: the patch's own pytest file
# (tests/hermes_cli/test_chat_upload_1g.py; the wheel drops tests/, so it
# is taken from the patch; self-contained, no upstream conftest)
# against the installed modules. 1 GiB cap, 16 MiB data-URL read-back,
# the upload route on the standalone dashboard, the TUI gateway's
# file.attach redeeming a staged receipt of its own profile only, and the
# capped streamed copy.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-chat-upload-1g-check";
  tests = [
    "tests/hermes_cli/test_chat_upload_1g.py"
  ];
}
