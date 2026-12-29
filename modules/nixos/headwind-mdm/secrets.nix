# The secrets of ./server.nix on a machine of the clan. A server in a container
# gets them as credentials instead (`hyper.headwindMdm.secrets`).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hyper.headwindMdm;
  user = "headwind-mdm";
in
{
  config = lib.mkIf cfg.enable {
    hyper.headwindMdm.secrets = lib.genAttrs [
      "admin-password-hash"
      "db-password"
      "device-password"
      "hash-secret"
      "jwt-secret"
    ] (n: lib.mkDefault config.clan.core.vars.generators.headwind-mdm.files.${n}.path);

    # Server secrets. NEVER regenerate hash-secret once a phone is
    # enrolled: it is built into the signed agent and every request of an
    # installed agent is signed with it (a new one locks the phones out
    # until they get an agent signed with it, which they then cannot
    # download: the download is signed with the old one).
    clan.core.vars.generators.headwind-mdm = {
      files = {
        # Dave's web panel login (after pocket-id): `clan vars get som
        # headwind-mdm/admin-password`
        admin-password.deploy = false;
        admin-password-hash.owner = user;
        hash-secret.owner = user;
        db-password.owner = user;
        jwt-secret.owner = user;
        library-api-key = { }; # root only: the signing unit
        # the agent's on-phone admin panel (Headwind: configuration password)
        device-password.owner = user;
      };
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        set -eu
        rand() { openssl rand -hex "$1" | tr -d '\n'; }
        rand 16 > "$out"/admin-password
        # Headwind's hash: SHA-1(upper(md5(password)) + its fixed salt), hex
        md5=$(printf %s "$(cat "$out"/admin-password)" | md5sum | cut -d' ' -f1 | tr a-f A-F)
        printf %s "$md5""5YdSYHyg2U" | sha1sum | cut -d' ' -f1 | tr a-f A-F | tr -d '\n' > "$out"/admin-password-hash
        rand 20 > "$out"/hash-secret
        rand 24 > "$out"/db-password
        rand 32 > "$out"/jwt-secret
        rand 16 > "$out"/library-api-key
        rand 6 > "$out"/device-password
      '';
    };
  };
}
