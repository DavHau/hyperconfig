# clan-unlock <machine> on Dave's desktops: the package
# (../../../tools/clan-unlock, also in the devshell) on the system PATH.
{ pkgs, inputs, ... }:
{
  environment.systemPackages = [ inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.clan-unlock ];
}
