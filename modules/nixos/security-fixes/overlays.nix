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
  # php84 8.4.29 (bam's Nextcloud / phpfpm, released 2026-12-17):
  # CVE-2024-8928 (core: temp files of aborted requests fill the disk),
  # CVE-2026-128988, CVE-2026-150185, CVE-2026-150387, CVE-2026-150630,
  # CVE-2026-150690, CVE-2026-150691, CVE-2026-150728, CVE-2026-150739,
  # CVE-2026-151055, CVE-2026-151056, CVE-2026-151070, CVE-2026-151083,
  # CVE-2026-151112, CVE-2026-151113. Tarball checked against the
  # php-src php-8.4.29 tag. php84's buildEnv is makeOverridable and passes
  # version/hash on to generic.nix, keeping the default extension set.
  # Drop once nixpkgs php84 >= 8.4.29.
  (final: prev: {
    php84 =
      if prev.lib.versionAtLeast prev.php84.version "8.4.29" then
        prev.php84
      else
        prev.php84.override {
          version = "8.4.29";
          hash = "sha256-eJUQUG+RV7Z8hIyfFnTXL8/LNK7egOGGYNM2aeTa+fc=";
        };
  })

  # firefox-unwrapped 161.0 (som, vit; sandbox escapes):
  # CVE-2026-135501, CVE-2026-135506, CVE-2026-135508, CVE-2026-135509,
  # CVE-2026-135510, CVE-2026-135513, CVE-2026-135519, CVE-2026-135520,
  # CVE-2026-135521, CVE-2026-135525, CVE-2026-135529, CVE-2026-135530,
  # CVE-2026-135547, CVE-2026-135571, CVE-2026-135578, CVE-2026-135582,
  # CVE-2026-135596, CVE-2026-135597. Same version/hash as upstream
  # nixpkgs; buildMozillaMach's version-gated patches and inputs are the
  # same for 160 and 161. passthru.version must follow (it shadows the
  # derivation's version). Drop once nixpkgs firefox-unwrapped >= 161.0.
  (final: prev: {
    firefox-unwrapped =
      if prev.lib.versionAtLeast prev.firefox-unwrapped.version "161.0" then
        prev.firefox-unwrapped
      else
        prev.firefox-unwrapped.overrideAttrs (o: {
          version = "161.0";
          src = prev.fetchurl {
            url = "mirror://mozilla/firefox/releases/161.0/source/firefox-161.0.source.tar.xz";
            sha512 = "d456b1cb9d514f5be90ec9b4104dc5545dfc3a4a8626e2d862fdc60b6e8c769abfb37045ffc7abd1f8afcdef4eecba67f7ab367d8496fbae374626abd756631d";
          };
          passthru = o.passthru // {
            version = "161.0";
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

  # grafana 13.4.1 (edi, public at stats.davhau.com): CVE-2026-130389 (a
  # crafted Explore link runs JavaScript in a signed-in user's session),
  # CVE-2026-142621 (SQL expressions memory corruption, Viewer role),
  # CVE-2026-130388, CVE-2026-119063, CVE-2026-110329, CVE-2026-130404,
  # CVE-2026-111006. Same version/hashes as upstream
  # nixpkgs, whose package.nix differs from 13.4.0 only in those.
  # Drop once nixpkgs grafana >= 13.4.1.
  (final: prev: {
    grafana =
      if prev.lib.versionAtLeast prev.grafana.version "13.4.1" then
        prev.grafana
      else
        prev.grafana.overrideAttrs (
          finalAttrs: _: {
            version = "13.4.1";
            src = prev.fetchFromGitHub {
              owner = "grafana";
              repo = "grafana";
              rev = "v${finalAttrs.version}";
              hash = "sha256-bwd9UwflirlsMDSHE7EauL3AVqGA88TrW4xxOZC8FKE=";
            };
            pnpmDeps = prev.buildPackages.fetchPnpmDeps {
              inherit (finalAttrs) pname version src;
              pnpm = prev.pnpm_12;
              fetcherVersion = 4;
              hash = "sha256-0fj/ZJSZiwkwnWzEmYb963seqyyBbSERd/N2c0foJIk=";
            };
            vendorHash = "sha256-uRUvRxNArdcOJnhR+bVwetCZsy0RFY7qnGjW0iZi6JU=";
          }
        );
  })
]
