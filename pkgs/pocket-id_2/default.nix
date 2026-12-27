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
