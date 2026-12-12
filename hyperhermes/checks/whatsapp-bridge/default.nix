# Offline check of ../../modules/core/patches/hermes-whatsapp-packaged-bridge.patch
# and the bridge ../../modules/core/package.nix ships: the patch's pytest
# file plus upstream's resolver tests, then ./bridge-e2e.py (a stale
# mirror in HERMES_HOME is ignored, the packaged bridge starts under
# node and passes the adapter's token proof).
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-whatsapp-bridge-check";
  tests = [
    "tests/gateway/test_whatsapp_bridge_dir_nix_package.py"
    "tests/gateway/test_whatsapp_bridge_dir_resolution.py"
  ];
  extra = ''
    test -L ${hermesPackage}/share/hermes-agent/scripts/whatsapp-bridge
    HERMES_INSTALL_ROOT=${hermesPackage}/share/hermes-agent \
    HERMES_BUNDLED_PLUGINS=${hermesPackage}/share/hermes-agent/plugins \
    PYTHONPATH=${hermesPackage}/share/hermes-agent \
      ${hermesPackage.hermesVenv}/bin/python3 ${./bridge-e2e.py} \
      ${pkgs.nodejs_26}/bin/node $TMPDIR/e2e-home | tee -a $out
  '';
}
