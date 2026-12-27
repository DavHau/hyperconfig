# What the tests of our PDS share (./test.nix and the sign-in test of our Agaves):
# stubs of clan's options, test secrets, and a stand-in identity provider
# (./test-idp.py) with the module's `sso` settings for it.
{ pkgs }:
let
  inherit (pkgs) lib;
  idpPort = 9898;
  python = pkgs.python3.withPackages (ps: [
    ps.pyjwt
    ps.cryptography
  ]);
  ssoSettings = {
    enable = true;
    issuer = "http://127.0.0.1:${toString idpPort}";
    clientId = "atproto-pds";
    clientSecretFile = "/run/test-vars/sso-client-secret";
    displayName = "Pocket ID";
  };
  ssoPieces = {
    systemd.tmpfiles.rules = [
      "f /run/test-vars/sso-client-secret 0400 root root - test-client-secret+/=x"
      "f /run/test-idp-sub 0644 root root - dave-sub-0001"
    ];
    systemd.services.test-idp = {
      wantedBy = [ "multi-user.target" ];
      before = [ "tranquil-pds.service" ];
      serviceConfig.ExecStart = "${python}/bin/python3 ${./test-idp.py} ${toString idpPort} atproto-pds test-client-secret+/=x /run/test-idp-sub";
    };
  };
  secretsEnv = pkgs.writeText "atproto-pds-secrets-env" ''
    JWT_SECRET=test-jwt-secret-0123456789abcdef0123456789abcdef
    DPOP_SECRET=test-dpop-secret-0123456789abcdef0123456789abcdef
    MASTER_KEY=test-master-key-0123456789abcdef0123456789abcdef
    RIPPLE_CLUSTER_KEY=test-ripple-key-0123456789abcdef0123456789abcdef
  '';
in
{
  clanStub = {
    options.clan.core.vars.generators = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          let
            generator = name;
          in
          {
            freeformType = lib.types.attrsOf lib.types.anything;
            options.files = lib.mkOption {
              default = { };
              type = lib.types.attrsOf (
                lib.types.submodule (
                  { name, ... }:
                  {
                    freeformType = lib.types.attrsOf lib.types.anything;
                    options.path = lib.mkOption {
                      type = lib.types.str;
                      default = "/run/test-vars/${generator}/${name}";
                    };
                  }
                )
              );
            };
          }
        )
      );
    };
    # clan's backup and postgres modules: not under test here.
    options.clan.core.postgresql = lib.mkOption { type = lib.types.anything; };
    options.clan.core.state = lib.mkOption { type = lib.types.anything; };
  };
  inherit python ssoSettings ssoPieces;
  # the module's own secrets (clan var atproto-pds-secrets)
  secrets.systemd.tmpfiles.rules = [
    "d /run/test-vars/atproto-pds-secrets 0700 root root -"
    "L+ /run/test-vars/atproto-pds-secrets/env - - - - ${secretsEnv}"
  ];
}
