# pocket-id 2.19.3, nixpkgs' own recipe of 2026-12-17 (its pocket-id is 3.x
# since then), for ../../modules/clan/oidc on edi. Not moved along with
# nixpkgs because 3.0 needs a planned migration
# (https://pocket-id.org/docs/setup/upgrade-to-v3):
#   - its first start upgrades the database for good (back only by restoring
#     a backup) with a program it downloads from GitHub at run time;
#   - the admin API moved to /api/admin and refuses the logo upload with
#     UI_CONFIG_DISABLED: ../../modules/clan/oidc/pocket-id-reconcile.py and
#     ../../tools/hermes-onboard fail on it, so access that is removed from
#     the declaration would stay granted.
# Delete this package with the migration; until then a fix of 3.x reaches us
# only as a patch here (2.19.3 is the last 2.x as of 2026-12-28).
{
  lib,
  fetchFromGitHub,
  buildGoModule,
  stdenvNoCC,
  nodejs,
  pnpm_11,
  fetchPnpmDeps,
  pnpmConfigHook,
  pnpmBuildHook,
  versionCheckHook,
}:
buildGoModule (finalAttrs: {
  pname = "pocket-id";
  version = "2.19.3";

  src = fetchFromGitHub {
    owner = "pocket-id";
    repo = "pocket-id";
    tag = "v${finalAttrs.version}";
    hash = "sha256-OUMV3F9exAEQEJYndv1aToncDaMQ0ILck7RF3gBM63g=";
  };

  sourceRoot = "${finalAttrs.src.name}/backend";

  # What anyone could do to the server without an account, fixed in 3.x
  # (paths relative to backend/; goes with the migration):
  #   - crash it with page loads that break off (9980e837);
  #   - fill the disk: stored sign-in, pushed and device requests are at most
  #     8 KiB and hold no client credentials, resuming one stores no copy,
  #     own rate limits, expired rows go every 30 min instead of daily
  #     (f05337f0, 217b484b, 46b6af43, 90dfdd6d, fc86950f, a1cc49e2,
  #     39bd163b, 8f7d9144);
  #   - burn CPU and memory: bodies up to 1 MiB, 64 KiB on the OIDC
  #     endpoints (uploads keep their own limits), headers 64 KiB, callback
  #     URLs 2 KiB, client assertions 16 KiB (cf6a11cb, 7a5eafb0, the
  #     callback half of 0ff09bb0, the length check of 066ec361);
  #   - get around the rate limits, or guess a device flow's user code
  #     (ed9db957, 306ce914, f848a9d1, 71034f0f, c9840117, ec62def0, and
  #     057a3bb4's per-user key, for the user code only). The limits per
  #     address also need TRUSTED_PLATFORM in ../../modules/clan/oidc.
  # Still open until 3.x: one address can still hold a few hundred MB (rows
  # live an hour), many together a lot. Not reachable in our setup: bcrypt
  # client secrets (20b7a4b7), federated clients' RSA keys (4b2a4392),
  # metadata document clients (7e55b4f2) and connections that stall
  # (4c180322, b9a55fd7; nginx is in front).
  patches = [ ./backend-limits.patch ];

  vendorHash = "sha256-Cm/YWyByIaLgF/AVVo94kCQFncZlHafNP5aRA58rcDM=";

  env.CGO_ENABLED = 0;
  ldflags = [
    "-X github.com/pocket-id/pocket-id/backend/internal/common.Version=${finalAttrs.version}"
    "-buildid=${finalAttrs.version}"
  ];

  preBuild = ''
    cp -r ${finalAttrs.frontend}/lib/pocket-id-frontend/dist frontend/dist
  '';

  checkFlags = [
    "-tags=unit"
  ];

  # many tests time out on darwin when waiting for 127.0.0.1 with only `__darwinAllowLocalNetworking = true`
  # caused by `quic.DialAddr` of `quic-go`, works after loosening the sandbox
  __darwinAllowLocalNetworking = finalAttrs.finalPackage.doCheck;
  sandboxProfile = lib.optionalString stdenvNoCC.hostPlatform.isDarwin ''
    (allow network* (remote ip "*:*"))
  '';

  preFixup = ''
    mv $out/bin/cmd $out/bin/pocket-id
  '';

  nativeInstallCheckInputs = [ versionCheckHook ];
  doInstallCheck = true;
  versionCheckProgramArg = "version";

  frontend = stdenvNoCC.mkDerivation {
    pname = "pocket-id-frontend";
    inherit (finalAttrs) version src;

    # GHSA-hc9r-cfgp-8fg8 (double-clickjacking, fixed in 3.5.0): 3.5.0's
    # guard (upstream 8802f76e) on 2.19.3's sign-in, approval, login-code,
    # confirm-dialog and save buttons. Still open until 3.x: a login-code
    # link signs in without a click (someone with an account here could sign
    # another person in to it), and "Enable" in the admins' user list.
    patches = [ ./click-guard.patch ];

    nativeBuildInputs = [
      nodejs
      pnpmConfigHook
      pnpmBuildHook
      pnpm_11
    ];
    pnpmDeps = fetchPnpmDeps {
      inherit (finalAttrs) pname version src;
      pnpm = pnpm_11;
      fetcherVersion = 5;
      hash = "sha256-ioO8DfAs5UgqsRdwIHYhqQv67PLOslk03k+LXd1yKXA=";
    };

    env.BUILD_OUTPUT_PATH = "dist";

    pnpmWorkspaces = [ "pocket-id-frontend" ];

    installPhase = ''
      runHook preInstall

      mkdir -p $out/lib/pocket-id-frontend
      cp -r frontend/dist $out/lib/pocket-id-frontend/dist

      runHook postInstall
    '';
  };

  meta = {
    description = "OIDC provider with passkeys support";
    homepage = "https://pocket-id.org";
    changelog = "https://github.com/pocket-id/pocket-id/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.bsd2;
    mainProgram = "pocket-id";
    maintainers = with lib.maintainers; [
      gepbird
      marcusramberg
      AAAAAASomeThingsFailToEvaluate
      ymstnt
      esch
    ];
    platforms = lib.platforms.unix;
    identifiers.cpeParts = lib.meta.cpeFullVersionWithVendor "pocket-id" finalAttrs.version // {
      # Vendor is pocket-id while product is pocket_id, deviating from pname.
      product = "pocket_id";
    };
  };
})
