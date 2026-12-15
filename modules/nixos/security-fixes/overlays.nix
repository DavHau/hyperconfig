# Package overlays for security fixes (../security-fixes.nix
# applies them on every machine): version overrides and upstream patches
# (./<name>.patch) for a CVE, nothing else. A list of overlays:
#
#   [
#     (final: prev: {
#       foo = prev.foo.overrideAttrs (o: {
#         patches = (o.patches or [ ]) ++ [ ./CVE-2026-12345.patch ];
#       });
#     })
#   ]
[
  # php84 8.4.28 (bam's Nextcloud / phpfpm): CVE-2026-115560,
  # CVE-2026-126714, CVE-2026-129289, CVE-2026-129496, CVE-2026-129291,
  # CVE-2026-129481, CVE-2026-127960, CVE-2026-128064, CVE-2026-128090.
  # Same version/hash as upstream nixpkgs; php84's buildEnv is
  # makeOverridable and passes version/hash on to generic.nix, keeping the
  # default extension set. Drop once nixpkgs php84 >= 8.4.28.
  (final: prev: {
    php84 =
      if prev.lib.versionAtLeast prev.php84.version "8.4.28" then
        prev.php84
      else
        prev.php84.override {
          version = "8.4.28";
          hash = "sha256-sjqhvlt0YprWJP0BNlwOTfbYh4RzmD8zc0lDPvNJwfc=";
        };
  })

  # firefox-unwrapped 162.0.1 (amy, joy, som, vit desktops): CVE-2026-151049
  # (invalid pointer in Layout: Generated Content, fixed in 162.0.1).
  # Same version/hash as upstream nixpkgs master (6c355ced0f, a pure
  # version/hash bump of 162.0). passthru.version must follow (it shadows
  # the derivation's version). Drop once nixpkgs firefox-unwrapped >= 162.0.1.
  (final: prev: {
    firefox-unwrapped =
      if prev.lib.versionAtLeast prev.firefox-unwrapped.version "162.0.1" then
        prev.firefox-unwrapped
      else
        prev.firefox-unwrapped.overrideAttrs (o: {
          version = "162.0.1";
          src = prev.fetchurl {
            url = "mirror://mozilla/firefox/releases/162.0.1/source/firefox-162.0.1.source.tar.xz";
            sha512 = "1346b00738c3e6ec2fc21203b1b82df9855b1642923cc05ac840d3af3d5301aba6ea44e1f85fd3bb21d6bfebe723a84415e748b93a993b4302820ec2b4ab5f1a";
          };
          passthru = o.passthru // {
            version = "162.0.1";
          };
        });
  })

  # openssl_4_1 4.1.1 (nginxStable/nginxMainline link it: bam, edi, som):
  # CVE-2026-123780, CVE-2026-120665, CVE-2026-120667, CVE-2026-35190.
  # Same version/URL/hash as upstream nixpkgs, whose openssl_4_1 block
  # differs only in version and hash; patches and configure untouched.
  # Drop once nixpkgs openssl_4_1 >= 4.1.1.
  (final: prev: {
    openssl_4_1 =
      if prev.lib.versionAtLeast prev.openssl_4_1.version "4.1.1" then
        prev.openssl_4_1
      else
        prev.openssl_4_1.overrideAttrs {
          version = "4.1.1";
          src = prev.fetchurl {
            url = "https://github.com/openssl/openssl/releases/download/openssl-4.1.1/openssl-4.1.1.tar.gz";
            hash = "sha256-y2oQgO3S9x/Qz3hdV99Hn+Z5mKoWYVH0B8tQ5Q24/GI=";
          };
        };
  })
]
