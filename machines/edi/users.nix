# edi's `git` user. Keys come from the registries (admin-ssh-keys.nix,
# users/agent-keys.nix, users/stefan-keys.nix); this list has always
# carried them bare (type + blob, no comment), so `bare` strips comments.
{...}: let
  admin = import ../../modules/admin-ssh-keys.nix;
  stefan = import ../../modules/nixos/users/stefan-keys.nix;
  bare = k: builtins.head (builtins.match "([^ ]+ [^ ]+).*" k);
in {
  users.users.git = {
    isNormalUser = true;
    openssh.authorizedKeys.keys = map bare [
      # DavHau
      admin.dave
      admin.phone
      (import ../../modules/nixos/users/agent-keys.nix)
      # shoutingcatana
      stefan.thinkpad
      stefan.edi-git
      stefan.github
    ];
  };
}
