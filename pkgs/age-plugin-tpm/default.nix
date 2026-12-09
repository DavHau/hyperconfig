# age-plugin-tpm 1.0.1 that decrypts what age >= 1.4 encrypts. age 1.4.0
# encrypts to age1tag1 recipients (our clan vars' recipients,
# ../../modules/nixos/infra-space/age-recipients.nix) with the new
# p256tagv2 stanza, which plugin 1.0.1 does not know, so nixpkgs marks it
# broken (https://github.com/Foxboron/age-plugin-tpm/issues/51).
# ./p256tagv2.patch is the open upstream PR
# https://github.com/Foxboron/age-plugin-tpm/pull/52 (head e0a4714c, on the
# v1.0.1 commit c3b8672d): it accepts p256tagv2 beside p256tag (same TPM
# key, tag from age's tag.Recipient.TagV2) and moves go.mod to age 1.4.0,
# hence the new vendorHash. Drop once nixpkgs ships a fixed release.
{ age-plugin-tpm }:
age-plugin-tpm.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [ ./p256tagv2.patch ];
  vendorHash = "sha256-3mowMNt8brgxyxagoDRZpO2CFlyG2FbyPhTXnWBbWmU=";
  meta = old.meta // {
    broken = false;
  };
})
