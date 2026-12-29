{ config, lib, pkgs, ... }:
let
  home = "/pool11/enc/data/home";
  # Users whose login password lives in a clan var (nas-user-password-<u>):
  # `user-password-hash` (crypt hash, /etc/shadow via hashedPasswordFile) and
  # `htpasswd` (`<u>:<hash>` for their filebrowser vhost,
  # ./file-browser-roman.nix; roman's is unused since his slot has the login,
  # which takes user-password-hash). The hashes were moved over from literals in
  # this file byte for byte with `clan vars set`, so the passwords did not
  # change. A new password: `clan vars generate nas --generator
  # nas-user-password-<u> --regenerate` (prompts for the plaintext); roman's
  # reaches his slot (ssh, daten.roman) when container@roman restarts.
  passwordUsers = [ "manu" "roman" ];
  passwordFiles = lib.genAttrs passwordUsers (u: {
    hashedPasswordFile =
      config.clan.core.vars.generators."nas-user-password-${u}".files.user-password-hash.path;
  });
  passwordGenerator = user: {
    prompts.user-password = {
      type = "hidden";
      description = "login password of ${user} on nas";
    };
    files.user-password-hash.neededFor = "users";
    files.htpasswd.owner = "nginx";
    runtimeInputs = [ pkgs.coreutils pkgs.mkpasswd ];
    script = ''
      mkpasswd -m sha-512 -s < "$prompts"/user-password | tr -d "\n" > "$out"/user-password-hash
      printf '%s:%s\n' ${lib.escapeShellArg user} "$(cat "$out"/user-password-hash)" > "$out"/htpasswd
    '';
  };
in
{
  imports = [
    ../../modules/nixos/users/stefan.nix
  ];

  clan.core.vars.generators = lib.listToAttrs (map
    (u: lib.nameValuePair "nas-user-password-${u}" (passwordGenerator u))
    passwordUsers);

  security.pam.services.sshd.unixAuth = lib.mkForce true;
  services.openssh.extraConfig = ''
    Match User roman
    PasswordAuthentication yes
    Match all
    PasswordAuthentication no
  '';
  users.mutableUsers = false;
  users.users = lib.mkMerge [ passwordFiles {
    # root
    root = {
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDUPqwy1ToPHzd5bG8TLqp26PkzA8HUeA3p4l34El80V root@nas"
      ];
    };

    # guest
    guest = {
      isNormalUser = true;
      home = "${home}/guest";
    };

    # backup user
    # users
    backup = {
      isNormalUser = true;
      extraGroups = [];
      home = "${home}/backup";
      openssh.authorizedKeys.keys = config.users.users.root.openssh.authorizedKeys.keys;
    };

    # users
    david = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
      home = "${home}/david";
      openssh.authorizedKeys.keys = config.users.users.root.openssh.authorizedKeys.keys;
    };

    manu = {
      isNormalUser = true;
      home = "${home}/manu";
      openssh.authorizedKeys.keys = config.users.users.root.openssh.authorizedKeys.keys;
    };

    roman = {
      isNormalUser = true;
      home = "${home}/roman";
      openssh.authorizedKeys.keys =
        config.users.users.root.openssh.authorizedKeys.keys;
    };

    stefan = {
      home = "${home}/stefan";
      openssh.authorizedKeys.keys =
        config.users.users.root.openssh.authorizedKeys.keys;
    };
  } ];
}
