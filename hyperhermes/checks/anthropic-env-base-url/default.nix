# Offline check of ../../modules/core/patches/hermes-anthropic-env-base-url.patch
# on the patched hermes package: a credential that belongs to the gateway in
# ANTHROPIC_BASE_URL (TeamClaude) is never sent to api.anthropic.com, by the
# runtime, the auxiliary client, the catalog, doctor, the usage read or the
# sign-in health probe.
# Runs in upstream's tests/ tree with every patch's test hunks (../patch-tests.nix).
{
  pkgs,
  hermesPackage,
  hermes-agent,
}:
import ../patch-tests.nix { inherit pkgs hermesPackage hermes-agent; } {
  name = "hyperhermes-anthropic-env-base-url-check";
  tests = [
    "tests/agent/test_anthropic_env_base_url_call_sites.py"
    "tests/hermes_cli/test_runtime_provider_anthropic_env_base_url.py"
    "tests/hermes_cli/test_provider_auth_health.py"
    "tests/hermes_cli/test_provider_auth_health_gateway.py"
  ];
}
