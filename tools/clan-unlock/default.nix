# clan-unlock <machine>: feed a machine waiting for its disk passphrase,
# over ssh into its initrd. Where it is, which passphrase it wants and the
# host keys to pin are evaluated from the flake at run time
# (./clan-unlock.sh, from the machine's hyper.unlockTarget:
# ../../modules/nixos/unlock-target.nix), so this package depends on no
# machine's config. Built by ../../modules/flake-parts/clan-unlock.nix,
# shipped in the devshell and on Dave's desktops
# (../../modules/nixos/clan-unlock).
{
  writeShellApplication,
  git,
  jq,
  nix,
  openssh,
  clan-system,
}:
writeShellApplication {
  name = "clan-unlock";
  # the system's clan, else clan-cli (../../modules/flake-parts/clan-system.nix)
  runtimeInputs = [
    clan-system
    git
    jq
    nix
    openssh
  ];
  text = builtins.readFile ./clan-unlock.sh;
}
