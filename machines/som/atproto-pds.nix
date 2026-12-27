# Our own atproto PDS at https://pds.davhau.com/ with the accounts that sign
# in to the self-hosted Agaves: roman.davhau.com for Roman's
# (docs/agave-roman.md, "Sign-in") and Dave's, the PDS's admin,
# dave.davhau.com (did:web:dave.davhau.com, served by the PDS at
# https://dave.davhau.com/.well-known/did.json), for signing in to his
# self-hosted Agave (docs/agave.md). The mechanism is
# ../../modules/nixos/atproto-pds; here only the names, the certificate and
# the DNS.
#
# Dave signs in without a password: the PDS's login page has a "Pocket ID"
# button (tranquil's OIDC SSO, client atproto-pds of the clan's pocket-id,
# modules/flake-parts/nixosConfigurations.nix), and only his pocket-id
# user's id (`ssoSubject`) maps to his account; the account has no
# password at all (`passwordless`). Recovery when Pocket ID is down or
# his user was recreated: docs/agave.md, "Sign-in security and recovery".
{ config, ... }:
let
  exposure = config.services.hyperhermes.exposure;
  pds = config.hyper.atprotoPds;
  names = [ pds.hostname ] ++ map (a: a.handle) (builtins.attrValues pds.accounts);
in
{
  imports = [ ../../modules/nixos/atproto-pds ];

  hyper.atprotoPds = {
    enable = true;
    hostname = "pds.davhau.com";
    handleDomain = "davhau.com";
    accounts.dave = {
      handle = "dave.davhau.com";
      email = "info@davhau.com";
      # Dave's user id at id.davhau.com (pocket-id's `sub`)
      ssoSubject = "f667e6fd-cdb5-445f-b224-61cc172e2876";
      passwordless = true;
      admin = true;
    };
    accounts.roman = {
      handle = "roman.davhau.com";
      # nobody's mailbox: this PDS sends no mail
      email = "roman@pds.davhau.com";
      # Roman's user id at id.davhau.com
      ssoSubject = "132d0e94-7191-4eef-8f58-c384a264d3c3";
      passwordless = true;
    };
    sso = {
      enable = true;
      inherit (config.hyper.oidc) issuer;
      clientId = config.hyper.oidc.clients.atproto-pds.clientId;
      clientSecretFile = toString config.hyper.oidc.clients.atproto-pds.secretFile;
      displayName = "Pocket ID";
    };
  };

  # A new client secret reaches tranquil only at a start.
  clan.core.vars.generators."oidc-client-atproto-pds".files.secret.restartUnits = [
    "tranquil-pds.service"
  ];

  # One certificate for the PDS and the handle hosts, by DNS-01 like som's
  # other certificates (exposure's helper: porkbun, readable by nginx).
  security.acme.certs.${pds.hostname} = exposure.acmeCert pds.hostname // {
    extraDomainNames = builtins.tail names;
  };

  # *.davhau.com points at edi; these names come here instead. A: sgp's
  # IPv4, forwarded to som (../../modules/nixos/ipv4-forward.nix), AAAA: som's
  # own public address, as for teamclaude.davhau.com.
  hyper.porkbunRecords.records = builtins.listToAttrs (
    map (name: {
      inherit name;
      value = {
        A = exposure.publicIPv4;
        AAAA.ipv6OnLink = {
          inherit (config.networking.publicIPv6) interface;
          suffix = config.networking.publicIPv6.token;
        };
      };
    }) names
  );
}
