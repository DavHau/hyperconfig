# Offline check of ../../modules/core/patches/hermes-room-link-off.patch on
# the patched hermes package: a profile with approvals off is not lent to
# another machine's group chat, and a gateway without an api_server opens no
# RoomLink listener; a lent turn queued before approvals went off pauses
# instead of stopping the gateway. Plus upstream's room policy tests.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-room-link-off-check";
  tests = [
    "tests/gateway/test_room_link_off.py"
    "tests/gateway/test_hosted_room_execution_policy.py"
    "tests/gateway/test_api_room_policy_settings.py"
  ];
}
