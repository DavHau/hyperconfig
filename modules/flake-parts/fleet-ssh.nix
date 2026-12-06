# packages.fleet-ssh: the `ssh` the flake apps that log in to non-clan
# devices put on PATH (./apps.site-routers-apply.nix, its sibling
# home-assistant-apply). In infra-space ssh_config gives the infra-space
# key only to clan hosts (../nixos/infra-space/guest.nix), so a router or a
# Home Assistant add-on that authorizes it still answers "Permission
# denied" to a plain ssh. This one offers that key when it is readable
# (/run/infra-space/secrets/ssh, the shared var infra-space-ssh), else it
# is plain ssh: Dave's agent/keys on his desktops as before.
{
  perSystem = { pkgs, ... }: {
    packages.fleet-ssh = pkgs.writeShellApplication {
      name = "ssh";
      text = ''
        key=/run/infra-space/secrets/ssh
        if [ -r "$key" ]; then
          exec ${pkgs.openssh}/bin/ssh -i "$key" -o IdentitiesOnly=yes "$@"
        fi
        exec ${pkgs.openssh}/bin/ssh "$@"
      '';
    };
  };
}
